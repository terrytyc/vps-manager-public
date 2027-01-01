#!/usr/bin/env bash
# 仅使用合成证书域名、临时配置和模拟服务。预检、应用、重试及握手端口选择走实际代码。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL restore-tls line $LINENO" >&2' ERR
source operations/backup.sh
source operations/patrol.sh
source operations/restore_apply.sh
source <(sed -e '/^@@file tools\/cb_svc_agh.py$/ {r tools/cb_svc_agh.py' -e 'd;}' operations/restore_checks.sh)
source <(sed -n '/^agh_wait_configured() {/,/^}/p' components/adguardhome.sh)
source components/releases.sh
source system/certificates.sh
source system/delivery.sh
source system/listeners.sh

WORK=$box STATE_DIR=$box/state CONF=$box/config CERT_DIR=$box/cert ACME=$box/acme/acme.sh
UNIT=$box/xray.service XRAY=$box/xray SITE=$box/site ROTATE=$box/rotate/xray
AGH_CONF=$box/agh.yaml AGH_UNIT=$box/agh.service AGH_BIN=$box/AdGuardHome BARK_SERVICE=bark-server
target=$box/target tmp=$box/retry events=$box/events pending=$box/retry/pending fault=''
mkdir -p "$STATE_DIR" "$CONF" "$CERT_DIR/.acme" "$target$STATE_DIR" "$target$CONF" "$target$CERT_DIR" "$tmp/validate"
echo site.example >"$CERT_DIR/.acme/active"
echo 'server_name site.example;' >"$SITE"
echo site.example >"$CERT_DIR/fullchain.crt"
printf 'site.example\ndns.example\n' >"$target$CERT_DIR/fullchain.crt"
echo changed >"$target$CONF/inbound.json"
printf '#!/bin/sh\nexit 0\n' >"$AGH_BIN"
chmod 700 "$AGH_BIN"
echo unit >"$AGH_UNIT"
# JSON 是 YAML 的子集。离线机没有 PyYAML 时，仅用本地 JSON 解析器读取本测试的夹具。
yesno() { :; }
run_checked() { [[ $1 == 下载预览工具 ]]; }
dpkg-deb() {
    mkdir -p pkg/usr/lib/python3/dist-packages
    printf '%s\n' 'from json import loads as safe_load, dumps' 'def safe_dump(v,**kw): return dumps(v)' >pkg/usr/lib/python3/dist-packages/yaml.py
}
die() { echo "$*" >&2; exit 1; }
log() { :; }
ui_row() { printf '%s\n' "$*" >>"$box/preview"; }
systemctl() {
    echo "$*" >>"$events"
    if [[ ${paused:-} && $* == 'is-active --quiet AdGuardHome' ]]; then return 1; fi
    if [[ $* == 'show -p MainPID --value xray' ]]; then echo 101; return; fi
    if [[ $* == 'show -p InvocationID --value xray' ]]; then printf 'a%.0s' {1..32}; return; fi
    case $1 in is-active|reload|restart|start) : ;; *) exit 92 ;; esac
}
ss() {
    local port=${3##*:}
    echo "listener $port" >>"$events"
    if [[ $port == "${missing:-}" ]]; then return 0; fi
    if [[ $port == "${other_pid:-}" ]]; then echo 'users:(("xray",pid=102,fd=3))'
    else echo 'users:(("xray",pid=101,fd=3))'; fi
}
is_light() { return 1; }
read_state() {
    DOMAIN=$(jq -er .DOMAIN "$1")
    P_VIS=11000 P_REAL=0 P_TLS=$(jq -er .P_TLS "$1")
}
validate_domain() { [[ $DOMAIN == site.example ]]; }
validate_settings() { :; }
cb_check_site() { :; }
cb_svc_acme() { cert_ready "$1" "$DOMAIN"; }
cb_svc_nginx() { :; }
cb_svc_xray() { :; }
ufw_h3_changed() { return 1; }
verify_cert_pair() { echo "$3" >>"$box/cert-checks"; grep -Fxq "$3" "$1"; }
ensure_xray_cert_access() { :; }
nginx_check() { :; }
nginx_cert_users() { printf '@nginx\n@port=8443 site.example\n'; }
agh_render_unit() { echo unit; }
agh_guard_unit() { :; }
agh_runtime_check() { :; }
agh_fix_permissions() { :; }
agh_check_as_user() { :; }
agh_ensure_cert_access() { echo grant >>"$events"; }
agh_release_cert_access() { echo release >>"$events"; }
agh_admin_data() { echo probe.example; }
agh_wait() { echo "probe $DOMAIN" >>"$events"; }
agh_cert_users() { printf '@agh\n%s\n@port=1029 %s\n' "$host" "$host"; }
cert_stamps() { echo "stamp $*" >>"$events"; }
openssl() { echo fixture-fingerprint; }
timeout() { echo "$*" >>"$events"; [[ $* != *":$fault "* ]]; }
sleep() { :; }
fixture() {
    host=$1
    jq -n --arg name "$host" --arg dir "$CERT_DIR" --argjson on "${2:-true}" \
        '{tls:{enabled:$on,server_name:$name,port_https:1029,certificate_path:($dir+"/fullchain.crt"),private_key_path:($dir+"/private.key")}}' >"$AGH_CONF"
    cp "$AGH_CONF" "$target$AGH_CONF"
}
ports() {
    printf '{"DOMAIN":"site.example","P_TLS":"%s"}\n' "$1" >"$STATE_DIR/settings.json"
    cp "$STATE_DIR/settings.json" "$target$STATE_DIR/settings.json"
}
fixture ''
ports 0
cb_preflight "$target" xray acme
[[ $(<"$box/cert-checks") == site.example ]]
grep -q 'xray 运行中 → 重启' "$box/preview"
grep -q 'nginx 运行中 → 重载' "$box/preview"
[[ ${CB_SVC[agh_tls]} == 1 && ${CB_SVC[agh_host]} == site.example && ${CB_SVC[AdGuardHome]} == restart ]]
: >"$events"
cb_activate xray acme
grep -qx 'restart xray' "$events"
grep -qx 'restart AdGuardHome' "$events"
grep -qx grant "$events"
grep -qx 'probe site.example' "$events"
grep -q ':8443 -servername site.example' "$events"
grep -q ':1029 -servername site.example' "$events"
grep -qx 'stamp sync nginx xray agh' "$events"
if grep -q ':0 ' "$events"; then exit 1; fi
for port in 8443 1029; do
    if fault=$port cb_activate xray acme; then exit 1; fi
done
echo 'PASS 独立 TLS 关闭时组合恢复跳过端口 0，保留 Nginx 和空域名 AGH 的证书核验'

(
    # 服务 active 不代表所有必需入口已由新进程接管。重试同一实例也不能跳过复查。
    cb_preflight "$target" xray
    echo '{}' >"$pending"
    for port in 443 18081 18082 11000; do
        if missing=$port cb_activate xray; then exit 1; fi
        jq -e '.completed.xray==null' "$pending" >/dev/null
    done
    if other_pid=443 cb_activate xray; then exit 1; fi
    jq -e '.completed.xray==null' "$pending" >/dev/null
    : >"$events"
    cb_activate xray
    jq -e '.completed.xray==("a"*32)' "$pending" >/dev/null
    if grep -Eq '^listener (0|80|8443|8444)$|^is-active --quiet nginx$' "$events"; then exit 1; fi
    CB_SVC[xray]=verify
    : >"$events"
    if missing=443 cb_activate xray; then exit 1; fi
    if grep -qx 'restart xray' "$events"; then exit 1; fi
)
echo 'PASS 完整模式恢复 Xray 核对当前进程的全部必需监听，缺失或归属错误不记进度，重试仍核验'

origin=test cb_diff='xray acme' operation=apply retained_db=''
echo '{"selected":["xray","acme"]}' >"$tmp/plan.json"
: >"$tmp/sys-values"
cb_pending_save services
jq -e '.services.agh_tls=="1" and .services.agh_host=="site.example"' "$pending" >/dev/null
cb_svc_validate '' "$target" "$tmp/validate" ' xray acme '
cb_retry_services xray acme
cb_activate xray acme
cb_pending_update 'del(.services.agh_tls)'
cb_retry_services xray acme
[[ ${CB_SVC[agh_tls]} == 1 ]]
cb_pending_update '.services.agh_host="wrong.example"'
if cb_retry_services xray acme; then exit 1; fi
echo 'PASS 证书引用及核验域名随应用记录保存，重试兼容旧记录'

(
    # 文件已发布，记录可能还在 preparing。重试时不能让 Xray 故障阻止恢复原先运行的服务。
    tmp=$box/interrupted pending=$box/interrupted/pending
    mkdir "$tmp"
    : >"$tmp/sys-values"
    systemctl() {
        case $* in
            'is-active --quiet xray') : ;;
            'is-active --quiet AdGuardHome'|'is-active --quiet bark-server') [[ -f $tmp/$3 ]] ;;
            'start AdGuardHome'|'start bark-server') echo "$*" >>"$events"; touch "$tmp/$2" ;;
            'restart xray') echo "$*" >>"$events"; return 1 ;;
            *) exit 92 ;;
        esac
    }
    agh_release_cert_access() { :; }
    agh_check_as_user() { echo check >>"$events"; [[ $fault != config ]]; }
    for fault in preparing services config inactive running; do
        : >"$events"
        rm -f "$tmp/AdGuardHome" "$tmp/bark-server"
        phase=services action=pause
        if [[ $fault == preparing ]]; then phase=preparing; fi
        if [[ $fault == inactive ]]; then action=inactive; fi
        if [[ $fault == running ]]; then touch "$tmp/AdGuardHome" "$tmp/bark-server"; fi
        jq -n --arg phase "$phase" --arg a "$action" \
            '{phase:$phase,services:{xray:"restart",AdGuardHome:$a,"bark-server":$a}}' >"$pending"
        cb_retry_services xray agh bark
        if cb_activate xray agh bark; then exit 1; fi
        cb_resume || :
        case $fault in
            config) [[ $(<"$events") == $'check\nstart bark-server' ]] ;;
            inactive|running) [[ $(<"$events") == $'check\nrestart xray' ]] ;;
            *) [[ $(<"$events") == $'check\nstart AdGuardHome\nstart bark-server\nrestart xray' ]] ;;
        esac
    done
)
echo 'PASS 发布后重试先恢复本轮暂停的服务，配置校验失败不启动 AGH，原本停用的服务保持停用'

paused=1 cb_preflight "$target" acme
grep -q 'AdGuardHome 未运行 → 保持停用' "$box/preview"
[[ ${CB_SVC[AdGuardHome]} == inactive ]]
: >"$events"
cb_activate acme
grep -qx grant "$events"
if grep -Eq 'AdGuardHome|:1029 |stamp .*agh' "$events"; then exit 1; fi
cb_svc_agh '' "$target" "$target$CERT_DIR" "$tmp/seed" dns.example seed
[[ -f $tmp/seed/agh-tls && $(<"$tmp/seed/agh-host") == dns.example ]]
echo 'PASS 仅恢复证书时保留 AGH 停用状态，整机恢复采用恢复点域名'
(
    python3() { return 1; }
    if cb_svc_agh '' "$target" "$target$CERT_DIR" "$tmp/no-yaml" DNS.example >"$box/no-yaml" 2>&1; then exit 1; fi
    grep -q '需要系统提供 python3-yaml' "$box/no-yaml"
)
echo 'PASS 已有主机缺少 YAML 运行依赖时在恢复预检阶段停止'

ports 12443
fixture dns.example
: >"$box/cert-checks"
cb_preflight "$target" xray acme
[[ $(<"$box/cert-checks") == $'site.example\ndns.example' ]]
if missing=443 cb_activate xray acme; then exit 1; fi
if fault=12443 cb_activate xray acme; then exit 1; fi
: >"$events"
cb_activate xray acme
grep -q ':12443 -servername site.example' "$events"
grep -q ':1029 -servername dns.example' "$events"
grep -qx 'probe dns.example' "$events"
echo 'PASS 独立 TLS 启用时仍检查实际端口，AGH 显式域名优先'

(
    NG_MAIN=$box/nginx.conf BARK_SITE=$box/bark.conf
    cp "$SITE" "$target$SITE"
    echo changed >"$target$BARK_SITE"
    managed_bark() { [[ $BARK_SITE == "$target$box/bark.conf" ]]; }
    ufw_h3_changed() { [[ $1 == xray_h3 ]] || return 1; echo h3 >>"$box/h3-checks"; }
    cp "$AGH_BIN" "$box/ufw"
    PATH=$box:$PATH
    ufw() { [[ $1 == status ]] || return 1; echo probe >>"$box/ufw-checks"; echo "Status: $ufw_state"; }
    ui_warn() { echo "${1##* }" >>"$box/ports"; }
    source <(declare -f cb_svc_diff | sed '1s/cb_svc_diff/cb_svc_diff_actual/')
    cb_svc_diff() {
        if [[ $2 == "$BARK_SITE" ]]; then echo bark >>"$box/bark-checks"; fi
        cb_svc_diff_actual "$@"
    }
    ufw_state=inactive restore_mode=apps-only cb_preflight "$target" xray nginx
    [[ $(<"$box/h3-checks") == h3 && $(<"$box/bark-checks") == bark && ${CB_SVC[nginx]} == reload ]]
    [[ $(<"$box/ports") == $'12443/udp\n65432/tcp' && ! ${CB_SVC[ports]:-} && $(<"$box/ufw-checks") == probe ]]
    ufw_state=active restore_mode=apps-only cb_preflight "$target" xray nginx
    [[ ${CB_SVC[ports]} == 12443/udp,65432/tcp && $(<"$box/ufw-checks") == $'probe\nprobe' ]]
    rm "$target$BARK_SITE"
)
echo 'PASS 同轮预览只比对一次 HTTP/3 和 Bark 站点，保留端口计划与 Nginx 重载'

fixture ''
cb_preflight "$target" agh
grep -q 'AdGuardHome 运行中 → 先停服务，写入后启动' "$box/preview"
cb_activate agh
mv "$SITE" "$box/held"
cb_preflight "$target" agh
mv "$CERT_DIR/.acme/active" "$box/active"
if cb_preflight "$target" agh 2>/dev/null; then exit 1; fi
mv "$box/held" "$SITE"
mv "$box/active" "$CERT_DIR/.acme/active"
echo wrong.example >"$CERT_DIR/fullchain.crt"
if cb_preflight "$target" agh 2>/dev/null; then exit 1; fi
echo site.example >"$CERT_DIR/fullchain.crt"
sed -i 's/fullchain.crt/other.crt/' "$target$AGH_CONF"
if cb_preflight "$target" agh 2>/dev/null; then exit 1; fi
fixture '' false
cb_preflight "$target" agh
: >"$events"
cb_activate agh
grep -qx release "$events"
if grep -Eq '^(stamp|grant)' "$events"; then exit 1; fi
echo 'PASS 单独恢复 AGH 拒绝不匹配的证书和非受管路径，TLS 关闭时撤销授权且不补记'

(
    # 使用真实加载记录检查，模拟服务已启动且 DNS 正常，但恢复后的 HTTPS 不可用。
    source <(sed -n '/^cert_stamps() (/,/^)/p' system/delivery.sh)
    service_paused() { return 1; }
    active_cert_domain() { cat "$CERT_DIR/.acme/active"; }
    cert_record_matches() { :; }
    stat() { [[ $* == "-c %u:%g:%a:%h $CERT_DIR/.acme/agh.sha256" ]] && echo 0:0:600:1; }
    systemctl() {
        echo "$*" >>"$events"
        case $1 in
            stop) touch "$box/stopped" ;;
            start) rm -f "$box/stopped" ;;
            is-active) [[ ! -e $box/stopped ]] ;;
            *) exit 92 ;;
        esac
    }
    unset pending
    touch "$CERT_DIR/.acme/reload.lock"
    printf 'site.example\ndns.example\n' >"$CERT_DIR/fullchain.crt"
    sha256sum "$CERT_DIR/fullchain.crt" | cut -d' ' -f1 >"$CERT_DIR/.acme/agh.sha256"
    for name in '' dns.example; do
        fixture "$name"
        cb_preflight "$target" agh
        cb_quiesce agh
        : >"$events"
        if fault=1029 cb_activate agh; then exit 1; fi
        grep -qx 'start AdGuardHome' "$events"
        grep -q ":1029 -servername ${name:-site.example}" "$events"
        cb_activate agh
    done
)
echo 'PASS AGH 单独恢复后即使旧摘要相符，空域名和显式域名也必须通过实际端口握手'

(
    unset pending
    ports 12443
    NG_MAIN=$box/nginx.conf BARK_SITE=$box/bark.conf
    echo changed >"$target$NG_MAIN"
    cp "$SITE" "$target$SITE"
    cb_service_done() { echo "done $1" >>"$events"; }
    for svc in nginx xray; do
        port=8443
        if [[ $svc == xray ]]; then port=12443; fi
        cb_preflight "$target" "$svc"
        [[ ! ${CB_SVC[pair]:-} ]]
        : >"$events"
        if fault=$port cb_activate "$svc"; then exit 1; fi
        grep -q ":$port -servername site.example" "$events"
        if grep -qE '^(stamp|done)' "$events"; then exit 1; fi
        cb_activate "$svc"
        grep -qx "done $svc" "$events"
        CB_SVC[$svc]=verify
        : >"$events"
        if fault=$port cb_activate "$svc"; then exit 1; fi
        if grep -qE '^(restart|reload|done)' "$events"; then exit 1; fi
    done
)
echo 'PASS 单独恢复 Nginx、Xray 即使证书未变也先核验监听，失败不记为完成，同一实例重试仍握手'

(
    unset pending
    source <(sed -n '/^agh_cert_users() {/,/^}/p' system/delivery.sh)
    openssl() {
        if [[ $* == 's_client -help' ]]; then
            [[ -z ${unsupported:-} ]] && echo ' -quic   Use QUIC'
            return
        fi
        echo fixture-fingerprint
    }
    fixture site.example
    jq '.tls += {port_https:0,port_dns_over_tls:0,port_dns_over_quic:853}' "$AGH_CONF" >"$target$AGH_CONF"
    cp "$target$AGH_CONF" "$AGH_CONF"
    if unsupported=1 cb_preflight "$target" agh 2>/dev/null; then exit 1; fi
    cb_preflight "$target" agh
    # 模拟 AGH 启动后写出的块状 YAML，使用真实的端口识别和握手选择。
    cat >"$AGH_CONF" <<EOF
tls:
  enabled: true
  server_name: site.example
  certificate_path: $CERT_DIR/fullchain.crt
  private_key_path: $CERT_DIR/private.key
  port_dns_over_tls: 0
  port_dns_over_quic: 853
  port_https: 0
EOF
    : >"$events"
    cb_activate agh
    grep -q ':853 -servername site.example -quic -alpn doq' "$events"
    if fault=853 cb_activate agh; then exit 1; fi
    sed -i 's/port_dns_over_tls: 0/port_dns_over_tls: 853/' "$AGH_CONF"
    : >"$events"
    cert_live_check "$(agh_cert_users)" site.example
    grep -q ':853 -servername site.example$' "$events"
    grep -q ':853 -servername site.example -quic -alpn doq' "$events"
    jq '.tls.port_dns_over_quic=0' "$target$AGH_CONF" >"$AGH_CONF"
    cp "$AGH_CONF" "$target$AGH_CONF"
    if cb_preflight "$target" agh 2>/dev/null; then exit 1; fi
)
echo 'PASS DoQ 单独恢复走 QUIC，拒绝无探针或不支持 QUIC 的环境，DoT 同号时分别握手'

(
    echo removed >"$STATE_DIR/xray.removed"
    echo '{"DOMAIN":"retired.example","P_TLS":"0"}' >"$STATE_DIR/settings.json"
    cp "$SITE" "$target$SITE"
    fixture ''
    cb_svc_acme() { [[ $DOMAIN == site.example && ! ${acme_fault:-} ]] && cert_ready "$1" "$DOMAIN"; }
    cb_preflight "$target" acme
    [[ ${CB_SVC[agh_host]} == site.example ]]
    if acme_fault=1 cb_preflight "$target" acme 2>/dev/null; then exit 1; fi
    if cb_preflight "$target" nginx acme 2>/dev/null; then exit 1; fi
    touch "$XRAY"
    if cb_preflight "$target" acme 2>/dev/null; then exit 1; fi
    rm "$XRAY"
    echo retired.example >"$target$CERT_DIR/fullchain.crt"
    if cb_preflight "$target" acme 2>/dev/null; then exit 1; fi
)
echo 'PASS 卸载 Xray 后单独恢复证书使用当前站点域名，仍检查 ACME、证书和站点替换冲突'
