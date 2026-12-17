#!/usr/bin/env bash
# 验证实际 sboxctl + sing-box，全部流量留在两个独立 netns 内。
# 示例：sudo bash tests/e2e/third_party/dns-dirty.sh ./sboxctl /etc/sboxctl/geofiles all
set -Eeuo pipefail
if [[ ${1:-} != --inside ]]; then
    if [[ ${3:-all} == all ]]; then
        for run in policy healthy tun mixed burst storm1 storm30000 storm50003 failcf selffail fake empty repeat stale hanging inactive stop lost bothdown; do
            bash "$0" "$1" "$2" "$run"
        done
        exit 0
    fi
    exec unshare --net --mount --propagation private --pid --fork --kill-child --mount-proc \
        bash "$(realpath "$0")" --inside "$(readlink /proc/self/ns/net)" \
        "$(realpath "${1:?directory with both binaries}")" "$(realpath "${2:?cached geofiles}")" "${3:-all}"
fi
[[ $$ == 1 && $(id -u) == 0 && $(readlink /proc/self/ns/net) != "$2" ]]
bin=$3
geo=$4
scenario=$5
[[ -x $bin/sboxctl && -x $bin/sing-box ]]
if [[ $scenario == storm* && ! $scenario =~ ^storm[0-9]+$ ]]; then exit 2; fi
mount -t tmpfs tmpfs /run
work=$(mktemp -d /run/dns-netns.XXXXXX)
cd "$work"
mkdir state log geo core
cp "$geo"/*.srs geo/
# 强制让两个域名都命中同一 FakeIP 规则，普通域名作为缓存对照。
echo '{"version":3,"rules":[{"domain":["www.cloudflare.com","www.google.com"]}]}' > google.json
"$bin/sing-box" rule-set compile google.json -o geo/geosite-google.srs
touch events.log
mount --bind state /etc/sboxctl
mount --bind log /var/log/sboxctl
mount --bind core /etc/sing-box
printf '127.0.0.1 localhost\n' > hosts
mount --bind hosts /etc/hosts
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
export NO_PROXY='*'
# 所有服务均使用临时文件，PID 1 退出后内核回收整个命名空间。
# 失败时显示夹具产生的本地日志。示例：诊断 502 -> 打印网关错误。
diagnose() {
    echo "FAIL $scenario at line $1" >&2
    tail -n 14 events.log doh.log log/sboxctl.log log/sing-box.log daemon.log gateway.log dns.log tls.log error.log access.log >&2 || true
    ss -unap | grep ':53 ' >&2 || true
}
trap 'diagnose "$LINENO"' ERR
ip link set lo up
unshare --net sleep infinity &
gateway=$!
for _ in {1..50}; do
    [[ $(readlink "/proc/$gateway/ns/net") != "$(readlink /proc/self/ns/net)" ]] && break
    sleep .02
done
[[ $(readlink "/proc/$gateway/ns/net") != "$(readlink /proc/self/ns/net)" ]]
gw=(nsenter --target "$gateway" --net)
ip link add wan0 type veth peer name lan0 netns "$gateway"
ip addr add 192.168.32.154/24 dev wan0
ip link set wan0 up
ip route add default via 192.168.32.1 dev wan0
"${gw[@]}" ip link set lo up
"${gw[@]}" ip addr add 192.168.32.1/24 dev lan0
"${gw[@]}" ip link set lan0 up
"${gw[@]}" ip route add default dev lan0
"${gw[@]}" ip addr add 119.29.29.29/32 dev lo
"${gw[@]}" nft add table inet fixture
"${gw[@]}" nft 'add chain inet fixture input { type filter hook input priority 0; policy accept; }'
"${gw[@]}" dnsmasq --no-daemon --conf-file=/dev/null --no-resolv --no-hosts --bind-interfaces \
    --local=/#/ --address=/probe.netns.test/203.0.113.80 --address=/qq.com/203.0.113.80 \
    --address=/cloudflare-dns.com/203.0.113.81 --address=/nodes.test/192.168.32.1 \
    --listen-address=119.29.29.29 --log-queries >dns.log 2>&1 &

# 本地生成每个查询独立的 DNS 结果，避免测试依赖公网。
cat > doh.py <<'PY_DNS'
import asyncio,struct,ipaddress,time
from pathlib import Path

# 处理本地 DoH 请求。示例：第一次 CF 返回 .81，下一次返回 .82。
async def respond(reader,writer):
    try:
        raw=await reader.readuntil(b'\r\n\r\n')
        h=dict(line.split(': ',1) for line in raw.decode().split('\r\n')[1:] if ': ' in line)
        data=await reader.readexactly(int(h['Content-Length']))
        labels=[]
        i=12
        while data[i]:
            labels.append(data[i+1:i+1+data[i]].decode())
            i+=1+data[i]
        key='.'.join(labels).lower()
        cf=key=='www.cloudflare.com'
        seq=1+sum('begin '+key+' ' in line for line in Path('events.log').read_text().splitlines()) if cf else 1
        print('begin',key,seq,h['X-Port'],time.monotonic(),flush=True)
        if cf:
            while Path('hold'+str(seq)).exists():
                await asyncio.sleep(.01)
        fail=(cf and Path('failcf').exists()) or key.startswith('fault')
        ip='203.0.113.'+str(80+seq%120) if cf else '203.0.113.80'
        resp=data[:2]+bytes.fromhex('81800001000100000000')+data[12:i+5]+bytes.fromhex('c00c00010001000002580004')+ipaddress.ip_address(ip).packed
        if cf and Path('fake').exists():resp=resp[:-4]+ipaddress.ip_address('198.18.1.5').packed
        if cf and Path('empty').exists():resp=data[:2]+bytes.fromhex('81800001000000000000')+data[12:i+5]
        if fail:resp=b''
        status=b'503 Service Unavailable' if fail else b'200 OK'
        print('end',key,seq,h['X-Port'],time.monotonic(),status[:3].decode(),flush=True)
        writer.write(b'HTTP/1.1 '+status+b'\r\nContent-Type: application/dns-message\r\nConnection: close\r\nContent-Length: '+str(len(resp)).encode()+b'\r\n\r\n'+resp)
        await writer.drain()
    finally:
        writer.close()

# 只监听隔离网关回环地址。示例：Nginx TLS -> 本地 DNS。
async def serve():
    server=await asyncio.start_server(respond,'127.0.0.1',18080)
    async with server:
        await server.serve_forever()
asyncio.run(serve())
PY_DNS
"${gw[@]}" python3 -u doh.py >>events.log 2>doh.log &
# 两个入口分别模拟主、备的 HTTP 服务。
openssl req -newkey rsa:2048 -nodes -keyout key -x509 -days 1 -out cert -subj '/CN=www.google.com' \
    -addext 'subjectAltName=DNS:www.google.com,DNS:app.example.net,DNS:alt.example.net,DNS:cloudflare-dns.com' 2>/dev/null
export SSL_CERT_FILE=$work/cert
mkdir public
chmod 711 "$work"
cat > nginx.conf <<EOF
daemon off;
pid $work/nginx.pid;
error_log $work/error.log;
events {}
http {
    http2 on;
    access_log $work/access.log;
    root $work/public;
    ssl_certificate $work/cert;
    ssl_certificate_key $work/key;
    server {
        listen 8441 ssl;
        listen 8442 ssl;
        server_name cloudflare-dns.com;
        location /dns-query {
            proxy_set_header X-Port \$server_port;
            proxy_pass http://127.0.0.1:18080;
        }

    }
    server { listen 8441 ssl; server_name www.google.com app.example.net alt.example.net; add_header X-Node primary always; return 204; }
    server { listen 8442 ssl; server_name www.google.com app.example.net alt.example.net; add_header X-Node backup always; return 204; }
}
EOF
"${gw[@]}" nginx -p "$work" -c "$work/nginx.conf" >tls.log 2>&1 &
cat > gateway.json <<'EOF'
{
  "inbounds":[
    {"type":"hysteria2","tag":"a","listen":"192.168.32.1","listen_port":1081,"users":[{"password":"fixture"}],"tls":{"enabled":true,"certificate_path":"cert","key_path":"key"}},
    {"type":"socks","tag":"b","listen":"192.168.32.1","listen_port":1082}
  ],
  "outbounds":[{"type":"direct","tag":"direct"}],
  "route":{"rules":[
    {"inbound":"a","port":443,"override_address":"127.0.0.1","override_port":8441,"outbound":"direct"},
    {"inbound":"b","port":443,"override_address":"127.0.0.1","override_port":8442,"outbound":"direct"}
  ]}
}
EOF
cp "$bin/sing-box" ./gw-socks
"${gw[@]}" ./gw-socks run --disable-color -c gateway.json >gateway.log 2>&1 &
for _ in {1..60}; do
    if "${gw[@]}" ss -lun | grep -q ':1081 ' && "${gw[@]}" ss -ltn | grep -q ':8442 '; then break; fi
    sleep .1
done
"${gw[@]}" ss -lun | grep -q ':1081 '
cat > config.yaml <<'EOF'
inbound: {mode: both}
backend:
  static:
    - {protocol: hy2, key: primary, server: a.nodes.test, port: 1081, password: fixture, sni: www.google.com, insecure: false}
    - {protocol: socks, key: backup, server: b.nodes.test, port: 1082}
  groups:
    - {key: main, mode: primary_backup, primary: static.primary, members: [static.primary, static.backup]}
    - {key: alt, mode: primary_backup, primary: static.primary, members: [static.primary, static.backup]}
policy:
  default: group-main
  dynamic_outbound:
    - {match: "domain:alt.example.net", outbound: group-alt}
web: {enabled: true, listen: 127.0.0.1, port: 9000, auth: {username: fixture, password: fixture}}
geofiles: {hosts_override: false, ads_block: false}
EOF
case $scenario in
    mixed) sed -i 's/inbound: {mode: both}/inbound: {mode: mixed, mixed: {port: 1080, users: [{username: example, password: fixture}]}}/' config.yaml ;;
    tun) sed -i 's/mode: both/mode: tun/' config.yaml ;;
esac
printf 'domain:probe.netns.test\n' > direct.list
printf 'domain:app.example.net\n' > proxy.list
api=http://127.0.0.1:9090
# 读隔离进程的 Clash API。示例：clash /version -> 版本 JSON。
clash() {
    curl --noproxy '*' -fsS --max-time 4 "$api$1"
}
# 检查真实请求经过哪个代理。示例：traffic app -> primary。
traffic() {
    curl --noproxy '' --socks5-hostname 127.0.0.1:1080 -fsSI --max-time 15 \
        --cacert "$work/cert" "https://$1.example.net/" | tr -d '\r' | awk 'tolower($1)=="x-node:"{print $2}'
}
# 进程自始至终不得替换。示例：child=73 -> 当前仍为 73。
same_child() {
    [[ $(pgrep -P "$controller" -x sing-box) == "$child" ]]
    if grep -q '重启流程开始' log/sboxctl.log; then return 1; fi
}
cp "$bin/sboxctl" ./sboxctl
cp "$bin/sing-box" core/sing-box
export scenario work
# 压测复播只替换日志流，选路 API、数据面和 DNS 全部走实际内核。
if [[ $scenario == storm* ]];then
cat > replay.py <<'PY_LOG'
import asyncio
import json
import os
from pathlib import Path

# 将大批错误夹在两条真实 DNS 查询之间。示例：storm30000 -> 一轮加一次补查。
async def handle(reader,writer):
    req=await reader.readuntil(b'\r\n\r\n')
    if not req.startswith(b'GET /logs?'):
        src,dst=await asyncio.open_connection('127.0.0.1',19090)
        dst.write(req.replace(b'\r\n\r\n',b'\r\nConnection: close\r\n\r\n'))
        while part:=await src.read(32768):
            writer.write(part)
            await writer.drain()
        dst.close()
        writer.close()
        return
    if Path('loaded').exists():
        writer.write(b'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n')
        await writer.drain()
        await reader.read()
        return
    count=int(os.environ['scenario'][5:])
    packet=(json.dumps(dict(type="error",payload="[1123 10s] dns: exchange failed for original.example.net. IN A: context deadline exceeded"))+'\n').encode()
    # 故意少发送最后一个字节。面板的 unexpected EOF 证明所有完整事件均已消费。
    writer.write(('HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: '+str((count+1)*len(packet)+1)+'\r\n\r\n').encode())
    await writer.drain()
    while not Path('trigger').exists():await asyncio.sleep(.01)
    writer.write(packet)
    await writer.drain()
    while 'begin www.cloudflare.com ' not in Path('events.log').read_text():await asyncio.sleep(.01)
    writer.write(packet*count)
    await writer.drain()
    Path('loaded').touch()
    writer.close()
    await writer.wait_closed()

# 限定到夹具内的回环地址。示例：9090 -> 内核 19090。
async def serve():
    server=await asyncio.start_server(handle,'127.0.0.1',9090)
    async with server:await server.serve_forever()
asyncio.run(serve())
PY_LOG
    python3 -u replay.py >replay.log 2>&1 &
fi

cat > sing-box <<'WRAP'
#!/bin/bash
set -eu
[[ $1 == run && $2 == -c && $3 == "$work/config.json" && $work == /run/dns-netns.* ]]
if [[ $scenario == storm* ]];then
    jq '.experimental.clash_api.external_controller="127.0.0.1:19090"' "$3" > "$work/isolated.json"
    exec "$work/core/sing-box" run -c "$work/isolated.json" -D "$work"
fi
if [[ $scenario == rule ]];then
    jq '.dns.rules=[{"domain":["www.cloudflare.com"],"server":"remote-dns","disable_cache":true}]+.dns.rules' "$3" > "$work/isolated.json"
    exec "$work/core/sing-box" run -c "$work/isolated.json" -D "$work"
fi
exec "$work/core/sing-box" "$@"
WRAP
chmod 700 sing-box
"$work/sboxctl" -config "$work/config.yaml" -force-direct "$work/direct.list" \
    -force-proxy "$work/proxy.list" -geo-dir "$work/geo" -sing-box-config "$work/config.json" \
    daemon > daemon.log 2>&1 &
controller=$!
for _ in {1..80}; do
    if { [[ $scenario == mixed ]] || ip link show sbox0 &>/dev/null; } && clash /version &>/dev/null; then break; fi
    sleep .1
done

child=$(pgrep -P "$controller" -x sing-box)
# 在实际 TUN 中查询。示例：CF -> 导向远程 DoH。
ask() {
    dig +noedns +time=4 +tries=1 +short @172.19.0.2 "$1" A
}
# 统计到达网关的查询。示例：同一 CF 域名命中两次 -> 2。
count_cf() {
    awk '$1=="begin" && $2=="www.cloudflare.com"{n++}END{print n+0}' events.log
}
# 仅返回有效应答。示例：两次查询 -> 两个不同地址。
policy_check() {
    local google cf1 cf2 other1 other2
    google=$(ask www.google.com)
    cf1=$(ask www.cloudflare.com)
    cf2=$(ask www.cloudflare.com)
    other1=$(ask other.example.net)
    other2=$(ask other.example.net)
    echo "google=$google cf=$cf1,$cf2 other=$other1,$other2"
    cat events.log
    [[ $google == 198.1[89].* ]]
    if [[ $scenario == control ]]; then
        [[ $cf1 == 198.1[89].* && $cf1 == "$cf2" && $(count_cf) == 0 ]]
    else
        [[ $cf1 == 203.0.113.81 && $cf2 == 203.0.113.82 && $(count_cf) == 2 ]]
    fi
    [[ $other1 == 203.0.113.80 && $other1 == "$other2" && $(grep -c '^begin other.example.net ' events.log) == 1 ]]
}

# 等待日志条件，不使用额外的生产探测。示例：日志就绪 -> 开始制造故障。
until_log() {
    local f=$1 re=$2 n=${3:-1}
    for _ in {1..335};do
        if [[ $(grep -cE "$re" "$f" || :) -ge $n ]];then return;fi
        sleep .04
    done
    echo "timeout $f $re $n" >&2;return 1
}
# 发出一条可观测失败的业务查询，允许调用方不等待丢失的响应。示例：fault1 -> 503。
fault() {
    dig +noedns +time=1 +tries=1 +short @172.19.0.2 "fault$1.example.net" A >/dev/null 2>&1 || :
}
# 按路由状态和真正的 TLS 响应头核对选路。示例：backup -> 两组同时经备用。
assert_path() {
    clash /proxies |jq -e --arg v "static-$1" '.proxies|."group-main".now==$v and ."group-alt".now==$v' >/dev/null
    [[ $(traffic app) == "$1" && $(traffic alt) == "$1" ]]
}
until_log log/sboxctl.log 'Clash 日志触发探测已连接'
case $scenario in
    control|rule|policy) policy_check ;;
    storm*)
        touch hold1 trigger
        until_log events.log '^begin www.cloudflare.com '
        until_log log/sboxctl.log 'unexpected EOF'
        [[ -f loaded && $(count_cf) == 1 ]]
        mv hold1 done1
        until_log log/sboxctl.log 'DNS 二次验证通过' 2
        until_log log/sboxctl.log 'Clash 日志触发探测已连接' 2
        [[ $(count_cf) == 2 ]]
        [[ $(grep -c '动态组快速复核' log/sboxctl.log || :) == 0 ]]
        [[ $(grep -c 'DNS 二次验证超时' log/sboxctl.log || :) == 0 ]]
        grep 'www.cloudflare.com' events.log
        echo "consumed ${scenario#storm} more events, resumed logging"
        ;;

    repeat)
        # 连续两次故障都已完成上次复核，不应该吃掉第二次真实验证失败。
        until_log log/sboxctl.log 'group=main member=static.primary round=1 ok=true'
        touch failcf
        fault a &
        until_log log/sboxctl.log 'group=main member=static.primary round=0 ok=true'
        fault b &
        until_log log/sboxctl.log 'DNS 二次验证失败' 2
        sleep .5
        grep -E 'DNS |动态组快速复核' log/sboxctl.log
        [[ $(grep -c 'group=main member=static.primary round=0 ok=true' log/sboxctl.log) == 2 && $(count_cf) == 2 ]]
        assert_path primary
        ;;
    fake|empty)
        touch "$scenario"
        fault first &
        until_log log/sboxctl.log 'DNS 复核触发出口检测'
        until_log log/sboxctl.log 'group=main member=static.primary round=0 ok=true'
        sleep .3
        [[ $(count_cf) == 1 ]]
        grep -E 'DNS |动态组快速复核' log/sboxctl.log
        assert_path primary
        ;;
    inactive)
        curl -qsSf --noproxy '*' -X PUT -d '{"name":"static-backup"}' "$api/proxies/current"
        fault direct &
        until_log log/sing-box.log 'exchange failed for faultdirect'
        sleep .4
        [[ $(count_cf) == 0 ]]
        [[ $(grep -c '动态组快速复核' log/sboxctl.log || :) == 0 ]]
        [[ $(clash /proxies/current | jq -r '.now') == static-backup ]]
        ;;
    stop)
        touch hold1
        fault first &
        until_log events.log '^begin www.cloudflare.com '
        fault next &
        until_log log/sing-box.log 'exchange failed for faultnext'
        kill -TERM "$controller"
        for _ in {1..50};do
            if ! kill -0 "$controller" 2>/dev/null;then break;fi
            sleep .05
        done
        [[ $(count_cf) == 1 ]]
        if kill -0 "$controller" 2>/dev/null || kill -0 "$child" 2>/dev/null;then exit 1;fi
        if grep -q 'WARNING: DATA RACE' daemon.log; then exit 1; fi
        echo "PASS stop"
        exit 0
        ;;
    lost|bothdown)
        until_log log/sboxctl.log 'group=main member=static.primary round=1 ok=true'
        until_log log/sboxctl.log 'group=alt member=static.backup round=1 ok=true'
        assert_path primary
        [[ $(ask warm.example.net) == 203.0.113.80 ]]
        "${gw[@]}" nft add rule inet fixture input udp dport 1081 counter drop
        if [[ $scenario == bothdown ]];then
            "${gw[@]}" nft add rule inet fixture input tcp dport 1082 counter drop
        fi
        t0=$EPOCHREALTIME
        fault first &
        until_log log/sing-box.log 'dns: exchange failed for faultfirst'
        t1=$EPOCHREALTIME
        until_log log/sboxctl.log 'DNS 复核触发出口检测'
        until_log log/sboxctl.log '动态组探测 group=main member=static.primary round=0 err='
        if [[ $scenario == lost ]]; then
            until_log log/sboxctl.log '动态组切换 group=main .* member=static.backup'
            until_log log/sboxctl.log '动态组切换 group=alt .* member=static.backup'
            t2=$EPOCHREALTIME
            assert_path backup
            [[ $(ask backed.example.net) == 203.0.113.80 ]]
            grep -q '^begin backed.example.net 1 8442' events.log
        else
            until_log log/sboxctl.log '动态组探测 group=main member=static.backup round=0 err='
            t2=$EPOCHREALTIME
            clash /proxies |jq -e '.proxies."group-main".now=="static-primary" and .proxies."group-alt".now=="static-primary"'
            [[ $(grep -c '动态组切换 group=' log/sboxctl.log||:) == 0 ]]
        fi
        "${gw[@]}" nft -n list chain inet fixture input|grep -E 'counter packets [1-9]'
        "${gw[@]}" nft flush chain inet fixture input
        t3=$EPOCHREALTIME
        if [[ $scenario == lost ]];then
            until_log log/sboxctl.log '动态组切换 group=main .* member=static.primary'
            until_log log/sboxctl.log '动态组切换 group=alt .* member=static.primary'
        fi
        assert_path primary
        [[ $(ask restored.example.net) == 203.0.113.80 ]]
        awk -v start="$t0" -v err="$t1" -v act="$t2" -v up="$t3" -v done="$EPOCHREALTIME" 'BEGIN{print "first DNS failure",err-start,"review decision",act-err,"restore",done-up}'
        grep -E 'DNS 复核|DNS 二次|动态组切换' log/sboxctl.log
        ;;
    hanging|stale)
        touch hold1
        fault first &
        until_log events.log '^begin www.cloudflare.com '
        if [[ $scenario == stale ]];then
            curl -qsSf --noproxy '*' -X PUT -d '{"name":"static-backup"}' "$api/proxies/group-main"
            touch failcf
            mv hold1 done1
            sleep .6
            grep -E 'DNS 复核|DNS 二次|动态组切换|快速复核' log/sboxctl.log || :
            [[ $(grep -c '动态组快速复核' log/sboxctl.log || :) == 0 ]]
        else
            for i in {1..6};do fault "$i" & done
            until_log log/sing-box.log 'dns: exchange failed for fault' 7
            until_log log/sboxctl.log 'DNS 二次验证超时'
            sleep .35
            [[ $(count_cf) == 1 ]]
            mv hold1 done1
            until_log events.log '^begin www.cloudflare.com ' 2
            sleep 1
            grep -E 'DNS 复核|DNS 二次|动态组切换|快速复核' log/sboxctl.log || :
            grep www.cloudflare.com events.log
            [[ $(count_cf) == 2 ]]
        fi
        ;;
    healthy|tun|failcf|selffail|burst|mixed)
        if [[ $scenario == failcf || $scenario == selffail ]];then touch failcf;fi
        if [[ $scenario == burst ]];then touch hold1 hold2;fi
        if [[ $scenario == selffail ]];then
            ask www.cloudflare.com >/dev/null 2>&1 &
        elif [[ $scenario == mixed ]];then
            python3 - <<'REQ'
import socket,struct
s=socket.create_connection(('127.0.0.1',1080),2)
s.sendall(bytes.fromhex('050102'))
assert s.recv(2)==bytes.fromhex('0502')
s.sendall(bytes([1,7])+b'example'+bytes([7])+b'fixture')
assert s.recv(2)==bytes.fromhex('0100')
s.sendall(bytes.fromhex('05010001ac1300020035'))
assert s.recv(10)[:2]==bytes.fromhex('0500')
q=bytes.fromhex('111101000001000000000000')+bytes([6])+b'fault1'+bytes([7])+b'example'+bytes([3])+b'net'+bytes.fromhex('0000010001')
s.sendall(struct.pack('>H',len(q))+q)
try: s.recv(128)
except OSError: pass
REQ
        else
            fault first &
        fi
        until_log events.log '^begin www.cloudflare.com '
        if [[ $scenario == burst ]];then
            for i in {1..30};do fault "$i" & done
            until_log log/sing-box.log 'dns: exchange failed for fault' 31
            sleep .15
            [[ $(count_cf) == 1 ]]
            mv hold1 done1
            until_log events.log '^begin www.cloudflare.com ' 2
            for i in {31..43};do fault "$i" & done
            until_log log/sing-box.log 'dns: exchange failed for fault' 44
            sleep .15
            [[ $(count_cf) == 2 ]]
            mv hold2 done2
            until_log log/sboxctl.log 'DNS 二次验证通过' 3
            sleep .3
            [[ $(count_cf) == 3 ]]
            awk '$2=="www.cloudflare.com" {print; if ($1=="begin")active++; else active--; if(active>1 || active<0)bad=1}END{exit (bad || active!=0)}' events.log
        elif [[ $scenario == failcf || $scenario == selffail ]];then
            until_log log/sboxctl.log 'DNS 复核触发出口检测'
            until_log log/sboxctl.log '动态组探测 group=main member=static.primary round=0 ok=true'
            sleep .6
            [[ $(count_cf) == 1 && $(grep -c 'DNS 复核触发出口检测' log/sboxctl.log) == 1 ]]
            if [[ $scenario == selffail ]];then
                [[ $(grep -c 'DNS 二次验证' log/sboxctl.log || :) == 0 ]]
            fi
            assert_path primary
        else
            until_log log/sboxctl.log 'DNS 二次验证通过'
            sleep .25
            [[ $(count_cf) == 1 && $(grep -c '动态组快速复核' log/sboxctl.log||:) == 0 ]]
        fi
        [[ $(grep -c '动态组切换 group=' log/sboxctl.log || :) == 0 ]]
        grep -E 'DNS 二次|DNS 复核|快速复核' log/sboxctl.log || :
        ;;
    *) exit 2 ;;
esac
same_child
if grep -q 'WARNING: DATA RACE' daemon.log; then exit 1; fi
echo "PASS $scenario"
