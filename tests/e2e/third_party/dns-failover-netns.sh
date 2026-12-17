#!/usr/bin/env bash
# 验证实际 sboxctl + sing-box，全部流量留在两个独立 netns 内。
# 示例：sudo bash tests/e2e/third_party/dns-failover-netns.sh ./sboxctl /etc/sboxctl/geofiles link
set -Eeuo pipefail
if [[ ${1:-} != --inside ]]; then
    if [[ ${3:-all} == all ]]; then
        for run in healthy link renew brief remote silent shared both-down node split multi recover; do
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
mount -t tmpfs tmpfs /run
work=$(mktemp -d /run/dns-netns.XXXXXX)
cd "$work"
mkdir state log geo core
cp "$geo"/*.srs geo/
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
    tail -n 9 log/sboxctl.log log/sing-box.log daemon.log gateway.log dns.log tls.log error.log access.log >&2 || true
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

# 两个 SOCKS 代理把同一 URL 转给不同 TLS 端口，响应头证明真实流量走向。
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
    access_log $work/access.log;
    root $work/public;
    ssl_certificate $work/cert;
    ssl_certificate_key $work/key;
    server {
        listen 8441 ssl;
        listen 8442 ssl;
        server_name cloudflare-dns.com;
        location /dns-query { error_page 418 =200 /answer.dns; return 418; }
        location = /answer.dns { default_type application/dns-message; }
    }
    server { listen 8441 ssl; server_name www.google.com app.example.net alt.example.net; add_header X-Node primary always; return 204; }
    server { listen 8442 ssl; server_name www.google.com app.example.net alt.example.net; add_header X-Node backup always; return 204; }
}
EOF
"${gw[@]}" nginx -p "$work" -c "$work/nginx.conf" >tls.log 2>&1 &
cat > gateway.json <<'EOF'
{
  "inbounds":[
    {"type":"socks","tag":"a","listen":"192.168.32.1","listen_port":1081},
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
    if "${gw[@]}" ss -ltn | grep -q ':1081 ' && "${gw[@]}" ss -ltn | grep -q ':8442 '; then break; fi
    sleep .1
done
"${gw[@]}" ss -ltn | grep -q ':1081 '
cat > config.yaml <<'EOF'
inbound: {mode: both}
backend:
  static:
    - {protocol: socks, key: primary, server: a.nodes.test, port: 1081}
    - {protocol: socks, key: backup, server: b.nodes.test, port: 1082}
  groups:
    - {key: main, mode: primary_backup, primary: static.primary, members: [static.primary, static.backup]}
policy:
  default: group-main
web: {enabled: false}
geofiles: {hosts_override: false, ads_block: false}
EOF
if [[ $scenario == split || $scenario == multi ]]; then
    sed -i '/^policy:/i\    - {key: alt, mode: primary_backup, primary: static.primary, members: [static.primary, static.backup]}' config.yaml
    sed -i '/^  default: group-main/a\  dynamic_outbound:\n    - {match: "domain:alt.example.net", outbound: group-alt}' config.yaml
    if [[ $scenario == split ]]; then sed -i 's/default: group-main/default: static-backup/' config.yaml; fi
fi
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
# 未缓存的 A 查询进入 TUN，示例：lookup before -> 203.0.113.80。
lookup() {
    dig +tries=1 "+time=${2:-2}" +short @172.19.0.2 "$1.probe.netns.test" A | grep -Fx 203.0.113.80
}
# 进程自始至终不得替换。示例：child=73 -> 当前仍为 73。
same_child() {
    [[ $(pgrep -P "$controller" -x sing-box) == "$child" ]]
    if grep -q '重启流程开始' log/sboxctl.log; then return 1; fi
}
"$bin/sboxctl" -config "$work/config.yaml" -force-direct "$work/direct.list" \
    -force-proxy "$work/proxy.list" -geo-dir "$work/geo" -sing-box-config "$work/config.json" \
    daemon > daemon.log 2>&1 &
controller=$!
for _ in {1..80}; do
    if ip link show sbox0 &>/dev/null && clash /version &>/dev/null; then break; fi
    sleep .1
done
child=$(pgrep -P "$controller" -x sing-box)
group=group-main
app=app
if [[ $scenario == split ]]; then
    group=group-alt
    app=alt
    [[ $(traffic app) == backup ]]
fi
clash "/proxies/$group" | jq -e '.now=="static-primary"'
lookup before
if [[ $scenario == silent ]]; then
    # 第一次业务连接会打开第二条 DNS 连接，先单独记下 direct-dns 的源端口。
    sport=$(ss -uanp | awk '/119[.]29[.]29[.]29:53/ && /sing-box/{split($4,a,":");print a[2]}')
    [[ $sport =~ ^[0-9]+$ ]]
fi
[[ $(traffic "$app") == primary ]]
echo "baseline ok, pid=$child"

# 模拟网卡失去 DHCP 地址。示例：恢复同一地址 -> 两条实际 DNS 链路均恢复。
link_case() {
    "${gw[@]}" ip link set lan0 down
    sleep 1
    ip addr del 192.168.32.154/24 dev wan0
    local name
    for name in during lost; do
        (lookup "$name" 1 >/dev/null || true) &
        (dig +tries=1 +time=1 +short @172.19.0.2 "$name.example.net" A >/dev/null || true) &
        sleep .25
    done
    if [[ $scenario != brief ]]; then sleep 3; fi
    "${gw[@]}" ip link set lan0 up
    ip addr add "$1/24" dev wan0
    ip route replace default via 192.168.32.1 dev wan0
    sleep 2
    grep -q 'dns: exchange failed for during.probe.netns.test' log/sing-box.log
    lookup after
    [[ $(traffic app) == primary ]]
    if ss -unap | grep -E '172[.]19[.]0[.]1(%wan0)?:[0-9]+ +119[.]29[.]29[.]29:53 .*sing-box'; then return 1; fi
    grep -Fq "query[A] after.probe.netns.test from $1" dns.log
    same_child
    echo "link recovered on $1"
}
# 保持 WAN 和本地 DNS 正常，仅让代理后的 DoH 不可用。示例：DoH 错误 -> PID 不变。
remote_case() {
    sleep 4
    dig +time=1 +tries=1 @119.29.29.29 remote-fault.example.net A >/dev/null || true
    sleep 12
    grep -q 'dns: exchange failed for remote-fault.example.net' log/sing-box.log
    lookup direct
    same_child
    [[ $(traffic app) == primary ]]
    # 让同一 DoH 服务恢复，提供 remote-fault.example.net 的零 TTL A 记录。
    printf '\x00\x00\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00\x0cremote-fault\x07example\x03net\x00\x00\x01\x00\x01\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x00\x00\x04\xcb\x00\x71\x50' > public/answer.dns
    chmod 644 public/answer.dns
    dig +short +tries=1 +time=3 @119.29.29.29 remote-fault.example.net A | grep -Fx 203.0.113.80
    grep -q 'POST /dns-query .* 200 ' access.log
    echo "remote DNS failure isolated and recovered"
}
# 等本轮两个出口都通过，保证故障注入位于周期巡检的间歇内。示例：ready -> 两路已成功。
ready() {
    for _ in {1..140}; do
        if grep -q 'member=static.backup round=1 ok=true' log/sboxctl.log &&
            grep -q 'member=static.primary round=1 ok=true' log/sboxctl.log; then return 0; fi
        sleep .1
    done
    return 1
}
# 已有成功历史，主备同时中断时也不能用旧成绩盲切。示例：两路不可达 -> primary 不变。
both_down_case() {
    ready
    "${gw[@]}" nft add rule inet fixture input tcp dport 1081 drop
    "${gw[@]}" nft add rule inet fixture input tcp dport 1082 counter drop
    if traffic app > /dev/null 2>&1; then return 1; fi
    sleep 10
    # 没有尝试验证备选也会保持原出口，通过网关计数排除这种假阳性。
    "${gw[@]}" nft -n list chain inet fixture input | grep -E '1082 counter packets [1-9]'
    clash /proxies/group-main | jq -e '.now=="static-primary"'
    "${gw[@]}" nft flush chain inet fixture input
    [[ $(traffic app) == primary ]]
    same_child
    echo "no blind switch"
}
# 网关丢弃主节点连接。示例：业务超时 -> 新请求经过 backup。
node_case() {
    ready
    if [[ $scenario == multi ]]; then [[ $(traffic alt) == primary ]]; fi
    "${gw[@]}" nft add rule inet fixture input tcp dport 1081 drop
    if traffic "$app" > /dev/null 2>&1; then echo "primary unexpectedly passed"; return 1; fi
    grep -E 'ERROR .*static-primary.*(timeout|deadline exceeded)' log/sing-box.log | tail -1
    local i began=$EPOCHREALTIME
    for i in {1..100}; do
        if clash "/proxies/$group" | jq -e '.now=="static-backup"' >/dev/null; then break; fi
        sleep .1
    done
    clash "/proxies/$group" | jq -e '.now=="static-backup"'
    [[ $(traffic "$app") == backup ]]
    if [[ $scenario == split ]]; then
        clash /proxies/current | jq -e '.now=="static-backup"'
    fi
    same_child
    awk -v begin="$began" -v end="$EPOCHREALTIME" 'BEGIN{printf "observed fault to backup %.3fs\n",end-begin}'
    if [[ $scenario == multi ]]; then
        for _ in {1..50}; do
            if clash /proxies/group-alt | jq -e '.now=="static-backup"' >/dev/null; then break; fi
            sleep .1
        done
        clash /proxies/group-alt | jq -e '.now=="static-backup"'
        [[ $(traffic alt) == backup ]]
    fi
    echo "failover ok"
    if [[ $scenario == recover ]]; then
        "${gw[@]}" nft flush chain inet fixture input
        for _ in {1..100}; do
            if grep -q '动态组切换 group=main .*member=static.primary' log/sboxctl.log; then break; fi
            sleep 1
        done
        clash /proxies/group-main | jq -e '.now=="static-primary"'
        [[ $(traffic app) == primary ]]
        echo "periodic primary recovery ok"
    fi
}
# 仅丢掉旧 DNS 源端口发出的流量，无 link 事件。示例：旧 UDP 无应答 -> 新查询恢复。
silent_case() {
    "${gw[@]}" nft add rule inet fixture input udp sport "$sport" udp dport 53 drop
    (lookup silent 12 >/dev/null || true) &
    sleep 5
    # 第二个请求仍在等待，验证替换连接不打断它。
    (lookup pending 12 >/dev/null || true) &
    for _ in {1..90}; do
        if grep -q 'dns: exchange failed for silent.probe.netns.test.*deadline exceeded' log/sing-box.log; then break; fi
        sleep .1
    done
    grep -q 'dns: exchange failed for silent.probe.netns.test.*deadline exceeded' log/sing-box.log
    lookup recovered
    ss -uanp "sport = :$sport" | grep -q 'sing-box'
    sleep 6
    grep -q 'dns: exchange failed for pending.probe.netns.test.*deadline exceeded' log/sing-box.log
    if ss -uanp "sport = :$sport" | grep -q 'sing-box'; then return 1; fi
    lookup again
    same_child
    echo "silent UDP recovery ok"
}
# 主备共享的解析不可用时，不能把节点直接判死。示例：53 端口丢包 -> primary 不变。
shared_case() {
    "${gw[@]}" nft add rule inet fixture input udp dport 53 drop
    local status
    status=$(curl --noproxy '*' --max-time 4 -sS -w '%{http_code}' -o error.json \
        "$api/proxies/static-primary/delay?timeout=2000&url=https://www.google.com/generate_204")
    [[ $status == 504 || $status == 503 ]]
    sleep 12
    clash /proxies/group-main | jq -e '.now=="static-primary"'
    jq -e '.stage=="dns"' error.json
    grep -q 'group=main .*static.backup' log/sboxctl.log
    if grep -q 'group=main .*ok=false' log/sboxctl.log; then return 1; fi
    "${gw[@]}" nft flush chain inet fixture input
    [[ $(traffic app) == primary ]]
    same_child
    echo "shared DNS failure isolated"
}
case "$scenario" in
    node|split|multi|recover) node_case ;;
    silent) silent_case ;;
    healthy) ready; [[ $(traffic app) == primary ]] ;;
    link) link_case 192.168.32.154 ;;
    brief) link_case 192.168.32.154 ;;
    renew) link_case 192.168.32.155 ;;
    remote) remote_case ;;
    shared) shared_case ;;
    both-down) both_down_case ;;
    *) exit 2 ;;
esac
same_child
kill -TERM "$controller"
wait "$controller"
echo "PASS $scenario"
