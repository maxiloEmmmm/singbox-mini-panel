#!/usr/bin/env bash
# 在临时网络中验证订阅专属出口与 TUN 直连。示例：sudo bash tests/e2e/third_party/subscription-outbound.sh ./sboxctl /etc/sboxctl/geofiles
set -euo pipefail
if [[ ${1:-} != --isolated ]]; then
    exec unshare --net --mount --propagation private --pid --fork --kill-child --mount-proc \
        bash "$(realpath "$0")" --isolated "$(readlink /proc/self/ns/net)" "$(realpath "$1")" "$(realpath "$2")" "${3:-both}"
fi
[[ $$ == 1 && $(id -u) == 0 && $(readlink /proc/self/ns/net) != "$2" ]]
bin=$3
geo=$4
mode=$5
browser=$(realpath "$(dirname "$0")/../subscription-outbound.mjs")
mount -t tmpfs tmpfs /run
work=$(mktemp -d /run/update.XXXXXX)
cd "$work"
mkdir state core log geo
cp "$geo/"*.srs geo/
mount --bind state /etc/sboxctl
mount --bind log /var/log/sboxctl
mount --bind core /etc/sing-box
printf '127.0.0.1 localhost\n' > hosts
mount --bind hosts /etc/hosts
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
export NO_PROXY='*' SSL_CERT_FILE="$work/cert" TMPDIR="$work"
# 只打印夹具日志。示例：启动失败 -> 查看具体报错。
diagnose() {
    echo "FAIL $mode line $1" >&2
    tail -n 8 events.log log/sboxctl.log log/sing-box.stderr.log daemon.log gateway.log dns.log tls.log >&2 || true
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
"${gw[@]}" ip addr add 223.5.5.5/32 dev lo
"${gw[@]}" ip addr add 203.0.113.80/32 dev lo
"${gw[@]}" dnsmasq --no-daemon --conf-file=/dev/null --no-resolv --no-hosts --bind-interfaces \
    --local=/#/ --address=/netns.test/203.0.113.80 --listen-address=223.5.5.5 --log-queries >dns.log 2>&1 &

# 各出口使用不同源地址，订阅源按真实 TCP 对端记账。
cat > gateway.json <<'JSON'
{
 "dns":{"servers":[{"type":"hosts","tag":"local","predefined":{"feed.netns.test":"127.0.0.10","next.netns.test":"127.0.0.10","www.google.com":"127.0.0.10"}}]},
 "inbounds":[
  {"type":"socks","tag":"left","listen":"192.168.32.1","listen_port":1081},
  {"type":"socks","tag":"right","listen":"192.168.32.1","listen_port":1082},
  {"type":"http","tag":"global","listen":"192.168.32.1","listen_port":1083}],
 "outbounds":[
  {"type":"direct","tag":"A","inet4_bind_address":"127.0.0.2"},
  {"type":"direct","tag":"B","inet4_bind_address":"127.0.0.3"},
  {"type":"direct","tag":"C","inet4_bind_address":"127.0.0.4"}],
 "route":{"default_domain_resolver":"local","rules":[
  {"inbound":"left","action":"route","outbound":"A"},
  {"inbound":"right","action":"route","outbound":"B"},
  {"inbound":"global","action":"route","outbound":"C"}]}}
JSON
cp "$bin/sing-box" gw-socks
"${gw[@]}" ./gw-socks run -c gateway.json > gateway.log 2>&1 &
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout key -out cert -subj /CN=feed.netns.test \
    -addext 'subjectAltName=DNS:feed.netns.test,DNS:next.netns.test,DNS:www.google.com' 2>/dev/null
cat > source.py <<'PY'
import asyncio, ssl
from pathlib import Path

# TLS 源站记录重定向两跳，按标记返回错误。示例：bad-127.0.0.3 -> 仅 B 返回 503。
async def respond(reader, writer):
    peer = writer.get_extra_info('peername')[0]
    request = await reader.readuntil(b'\r\n\r\n')
    path = request.split()[1].decode()
    status, head, body = '204 No Content', '', ''
    if path == '/stream':
        Path('stream-peer').write_text(peer)
        writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\none')
        await writer.drain()
        while not Path('finish').exists():
            await asyncio.sleep(.05)
        writer.write(b'two')
        await writer.drain()
        writer.close()
        return
    if writer.get_extra_info('sockname')[1] == 9443:
        with open('events.log', 'a') as log:
            print(peer, path, 'LEAK' if b'proxy-authorization:' in request.lower() else 'ok', file=log)
        if path.startswith('/start'):
            status, head = '302 Found', 'Location: https://next.netns.test:9443/list\r\n'
        else:
            while Path('cancel').exists():
                await asyncio.sleep(.02)
            if Path('hold').exists():
                await asyncio.sleep(.25)
            status, body = '200 OK', 'socks://192.168.32.1:1082#pick'
            if Path('bad-' + peer).exists():
                status, body = '503 Unavailable', ''
            elif Path('invalid-' + peer).exists():
                body = 'not a subscription'
            elif Path('empty-' + peer).exists():
                body = ''
    writer.write(f'HTTP/1.1 {status}\r\n{head}Content-Length: {len(body)}\r\nConnection: close\r\n\r\n{body}'.encode())
    await writer.drain()
    writer.close()

# 同时提供健康探测和订阅地址。示例：443 -> 204。
async def serve():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain('cert', 'key')
    servers = [await asyncio.start_server(respond, '0.0.0.0', port, ssl=ctx) for port in [9443,443]]
    Path('ready').touch()
    await asyncio.gather(*(server.serve_forever() for server in servers))

asyncio.run(serve())
PY
"${gw[@]}" python3 source.py >tls.log 2>&1 &
for _ in {1..100}; do [[ -e ready ]] && break; sleep .03; done
[[ -e ready ]]
mkdir -p state/subscriptions
echo '[{"protocol":"socks","socks":{"key":"offline","name":"offline","server":"192.168.32.1","port":1082}}]' >state/subscriptions/local.json
cat >config.yaml <<EOF
inbound: {mode: $mode}
backend:
  static:
    - {protocol: socks, key: left, server: 192.168.32.1, port: 1081}
    - {protocol: socks, key: right, server: 192.168.32.1, port: 1082}
  imports: [{key: local, name: local, source: clash}]
  groups:
    - {key: home, mode: primary_backup, primary: static.right, members: [static.right, static.left]}
  subscription:
    - {key: main, name: main, enabled: true, url: 'https://feed.netns.test:9443/start'}
    - {key: alt, name: alt, enabled: true, url: 'https://feed.netns.test:9443/start'}
policy: {default: static-left}
update: {dns: '223.5.5.5:53', subscription_use_proxy: false}
web: {enabled: true, listen: 127.0.0.1, port: 9000, auth: {username: fixture, password: fixture-secret}}
geofiles: {hosts_override: false, ads_block: false}
log: {dir: /var/log/sboxctl}
EOF
touch force-direct
printf 'domain:feed.netns.test\n' >force-proxy
"$bin/sboxctl" -config "$work/config.yaml" -geo-dir "$work/geo" \
    -force-direct "$work/force-direct" -force-proxy "$work/force-proxy" \
    -sing-box-config "$work/config.json" daemon >daemon.log 2>&1 &
panel=$!
for _ in {1..100}; do
    if curl -fsS --max-time 1 http://127.0.0.1:9000/api/health >/dev/null 2>&1 &&
        curl -fsS --max-time 1 http://127.0.0.1:9090/version >/dev/null 2>&1; then break; fi
    sleep .1
done
child=$(pgrep -P "$panel" -x sing-box)
# 与订阅相同域名的常规流量维持在 current。TUN 模式没有 mixed 入口。
if [[ $mode != tun ]]; then
    curl -fsS --max-time 40 --noproxy '' --socks5-hostname 127.0.0.1:1080 --cacert cert \
        https://feed.netns.test:9443/stream >stream.out &
    flow=$!
    for _ in {1..100}; do [[ -s stream-peer ]] && break; sleep .03; done
    [[ $(cat stream-peer) == 127.0.0.2 ]]
fi
# 单独 render 不能让仍在运行的内核与面板失去联系。
"$bin/sboxctl" -config "$work/config.yaml" -geo-dir "$work/geo" \
    -force-direct "$work/force-direct" -force-proxy "$work/force-proxy" \
    -sing-box-config "$work/config.json" render
node "$browser" "$child" "$mode"
if [[ $mode != tun ]]; then
    touch finish
    wait "$flow"
    [[ $(cat stream.out) == onetwo ]]
fi
# 使用同一内核的入口检查自动更新。副本只用于渲染，不能覆盖在用配置。
cat >auto.yaml <<'EOF'
inbound: {mode: tun}
backend:
  static:
    - {protocol: socks, key: left, server: 192.168.32.1, port: 1081}
    - {protocol: socks, key: right, server: 192.168.32.1, port: 1082}
  subscription:
    - {key: chosen, name: chosen, enabled: true, update_outbound: static-right, url: 'https://feed.netns.test:9443/start'}
    - {key: inherited, name: inherited, enabled: true, url: 'https://feed.netns.test:9443/start'}
    - {key: missing, name: missing, enabled: true, update_outbound: static-gone, url: 'https://feed.netns.test:9443/start'}
    - {key: fromsub, name: fromsub, enabled: true, update_outbound: sub-main-pick, url: 'https://feed.netns.test:9443/start'}
policy: {default: static-left}
update: {dns: '223.5.5.5:53', proxy: 'http://192.168.32.1:1083', subscription_use_proxy: true}
log: {dir: /var/log/sboxctl}
EOF
# 只走缺失缓存路径。示例：指定静态节点 -> .3，未指定 -> 全局 .4。
auto_update() {
    cp config.json auto.json
    : >events.log
    "$bin/sboxctl" -config "$work/auto.yaml" -geo-dir "$work/geo" -force-direct "$work/force-direct" \
        -force-proxy "$work/force-proxy" -sing-box-config "$work/auto.json" render
    [[ $(awk '$2=="/list" && $3=="ok" { print $1 }' events.log | paste -sd, -) == "$1" ]]
    [[ $(wc -l <events.log) == 8 ]]
    [[ $(pgrep -P "$panel" -x sing-box) == "$child" ]]
}
auto_update '127.0.0.3,127.0.0.4,127.0.0.2,127.0.0.3'
rm state/subscriptions/{chosen,inherited,missing,fromsub}.json
sed -i 's/subscription_use_proxy: true/subscription_use_proxy: false/' auto.yaml
auto_update '192.168.32.154,192.168.32.154,192.168.32.154,192.168.32.154'
echo "PASS automatic $mode"
kill -TERM "$panel"
wait "$panel"
