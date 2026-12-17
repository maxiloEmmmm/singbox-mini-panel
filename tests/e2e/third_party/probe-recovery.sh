#!/usr/bin/env bash
# 验证实际 sboxctl + sing-box，全部流量留在两个独立 netns 内。
# 示例：sudo bash tests/e2e/third_party/probe-recovery.sh ./sboxctl /etc/sboxctl/geofiles auto
set -Eeuo pipefail
if [[ ${1:-} != --inside ]]; then
    if [[ ${3:-all} == all ]]; then
        for run in auto click ui; do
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
    http2 on;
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
policy:
  default: group-main
web: {enabled: true, listen: 127.0.0.1, port: 9000, auth: {username: fixture, password: fixture}}
geofiles: {hosts_override: false, ads_block: false}
EOF
if [[ $scenario != unused ]]; then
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
if [[ $scenario == cold ]]; then
    "${gw[@]}" nft add rule inet fixture input udp dport 1081 counter drop
fi
"${bin}/sboxctl" -config "$work/config.yaml" -force-direct "$work/direct.list" \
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

    printf '\x00\x00\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00\x0cremote-fault\x07example\x03net\x00\x00\x01\x00\x01\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x00\x00\x04\xcb\x00\x71\x50' > public/answer.dns
    chmod 644 public/answer.dns

# 向被劫持的解析地址查询。示例：remote 3 -> 203.0.113.80。
remote() {
   dig +short +tries=1 "+time=$1" @119.29.29.29 remote-fault.example.net A |grep -Fx 203.0.113.80
}
[[ $(traffic app) == primary ]]
web=http://127.0.0.1:9000/api
ticket=$(curl --noproxy '*' -sfS "$web/login" -d '{"username":"fixture","password":"fixture"}'|jq -er .token)
# 面板实际请求。示例：node/probe -> 探测延迟。
panel() {
   curl --noproxy '*' -sS --max-time 7 -H "Authorization: Bearer $ticket" "$web/$1" "${@:2}"
}
# 一次真实手动测速。示例：manual -> 5 ms。
manual() {
   panel node/probe -d '{"tag":"static-primary","url":""}' |jq -c .
}
# 验证两个组实际选中的出口。示例：primary -> 两个组都走主。
check_groups() {
    clash /proxies |jq -e --arg v "static-$1" '.proxies|."group-main".now==$v and ."group-alt".now==$v' >/dev/null
}
# 等待组切换，按实际代理转发验证。示例：backup -> 主备接管正常。
await_groups() {
    local i
    for ((i=0;i<$2;i++));do
        if check_groups "$1"; then break;fi
        sleep .1
    done
    check_groups "$1"
    [[ $(traffic app) == "$1" && $(traffic alt) == "$1" ]]
}
check_groups primary
remote 4
if [[ $scenario == ui ]]; then
  export PANEL_TICKET=$ticket
  export GW_PID=$gateway
  node "$(dirname "$0")/../group-health.mjs"
  same_child
  echo "PASS $scenario"
  exit 0
fi
"${gw[@]}" nft add rule inet fixture input udp dport 1081 counter drop
if [[ $scenario == click ]];then
  # 自动和手动同时等待同一主节点，两组只应发出一次测试。
  for _ in {1..120};do
    if grep -q 'static-primary.*www.google.com:443' log/sing-box.log;then break;fi
    sleep .05
  done
  manual > click1 &
  first=$!
  manual > click2 &
  second=$!
  wait "$first" "$second"
  jq -e '.error != null' click1 click2
  [[ $(grep -c 'static-primary.*www.google.com:443' log/sing-box.log) == 1 ]]
fi
await_groups backup 125
remote 4
echo "backup confirmed $EPOCHREALTIME"
"${gw[@]}" nft flush chain inet fixture input
t0=$EPOCHREALTIME
if [[ $scenario == click ]];then
    panel node/probe -d '{"tag":"static-primary","url":"https://app.example.net/"}'|jq -e '.delay_ms>0'
    check_groups backup
    result=$(manual)
    echo "$result"
    delay=$(echo "$result"|jq -er '.delay_ms')
    # 手动响应完成时，组状态和实际出口都已更新。
    check_groups primary
    panel state | jq -e --argjson d "$delay" '.dynamic_groups|length==2 and all(.[]; .current_member=="static.primary" and .best_member=="static.primary" and .results["static.primary"][-1].delay_ms==$d)'
fi
await_groups primary 65
remote 4
awk -v begin="$t0" -v end="$EPOCHREALTIME" 'BEGIN{print "recovered in",end-begin;exit (end-begin>7)}'
grep '动态组切换 group=' log/sboxctl.log
same_child
echo "PASS $scenario"
