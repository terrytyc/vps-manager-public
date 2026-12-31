#!/usr/bin/env bash
# 真实的归档、预览、应用和卸载路径，系统操作仅使用临时目录内的替身。
# shellcheck disable=SC1090,SC2034,SC2317
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL light-restore line $LINENO" >&2' ERR
panel=${1:-$box/panel}
if ((!$#)); then python3 -B "$(dirname "$0")/../build.py" -o "$panel" >/dev/null; fi
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/run/lock/xray-manager.lock|$box/manager.lock|g" "$panel")
WORK=$box/work live=$box/live events=$box/events store=$box/live/root/bak/components
mkdir -p "$WORK" "$live$STATE_DIR" "$live${UNIT%/*}" "$live${SITE%/*}" "$live${XRAY%/*}" "$live${ROTATE%/*}"
unexpected() { echo "unexpected ${FUNCNAME[*]}" >>"$events"; exit 91; }
cb_root() { printf %s "$live"; }
cb_xray_removed() { return 1; }
cb_sysinfo() { echo '{"time":"none","ufw":[]}'; }
lock_manager() { :; }
yesno() { return 0; }
stack_pin() { :; }
ensure_service_account() { :; }
stack_redeploy() {
    [[ $1 == apps-only ]] && light_installed "$live$STATE_DIR/settings.json" || unexpected
    jq -e '.bark==false' "$live$STATE_DIR/stack.json" >/dev/null || unexpected
    echo seed >>"$events"
}
keypair() { PUB=$(printf 'k%.0s' {1..43}); }
xray_check() { [[ -s $2/01_reality_vision_443.json ]]; }
check_ports() { is_light && [[ $1 == 0 ]]; }
health() { is_light && echo health >>"$events"; }
systemctl() {
    case $* in
        'is-active --quiet xray') [[ -e $live$XRAY ]] ;;
        'show -p MainPID --value xray') echo 101 ;;
        'show -p InvocationID --value xray') printf '1%.0s' {1..32} ;;
        'is-active --quiet AdGuardHome'|'cat AdGuardHome'|'is-active --quiet nginx') return 1 ;;
        'restart xray'|'disable --now xray'|daemon-reload) echo "$*" >>"$events" ;;
        *) unexpected ;;
    esac
}
logrotate() { [[ $1 == -d && $2 == "$WORK/"* ]]; }
light_target_check() { unexpected; }
# 先用合成 TCP 报文单独验证真实解析器。域名经 fd 3 输入，绝不发包。
command python3 -IB - "$(dirname "$0")/../tools/agh_lookup.py" <<'PY'
import contextlib, io, os, runpy, socket, struct, sys
from unittest.mock import patch

tool = sys.argv[1]
sys.argv = [tool, '127.0.0.1 53335', '', 'health']
def rr(kind, data, owner=b'\xc0\x0c'):
    return owner + struct.pack('!HHIH', kind, 1, 60, len(data)) + data

class Socket:
    def settimeout(self, value):
        assert 0 < value <= 3
    def sendall(self, query):
        if answer == 'timeout':
            raise TimeoutError
        records = []
        if isinstance(answer, bytes):
            records.append(rr(1, answer))
        elif answer == 'alias':
            # test.example → app.example，A 记录引用前一条 CNAME 中的压缩名称。
            alias = b'\x03app\xc0\x11'
            owner = struct.pack('!H', 0xc000 + len(query) - 2 + 12)
            records = [rr(5, alias), rr(1, b'\xc0\x00\x02\x01', owner)]
        elif answer == 'cycle':
            records.append(rr(5, b'\xc0\x0c'))
        elif answer == 'pointer':
            records.append(rr(1, b'\xc0\x00\x02\x01', b'\xc0\x01'))
        elif answer == 'unrelated':
            records.append(rr(1, b'\xc0\x00\x02\x01', b'\x05other\xc0\x11'))
        flags = 0x8180 + (answer if isinstance(answer, int) else 0)
        ns = int(answer in ('soa', 'bad-soa', 'missing-ns', 'missing-nxdomain-ns'))
        if answer == 'missing-nxdomain-ns':
            flags += 3
        ar = int(answer in ('opt', 'opt-data', 'badvers', 'short-opt', 'missing-ar'))
        if answer == 'double-opt':
            ar = 2
        body = query[2:4] + struct.pack('!HHHHH', flags, 1, len(records), ns, ar)
        body += query[14:] + b''.join(records)
        if answer in ('soa', 'bad-soa'):
            body += rr(6, b'\xc0\x11\xc0\x11' + bytes(20 if answer == 'soa' else 19))
        if ar and answer != 'missing-ar':
            option = struct.pack('!HH', 12, 2) + bytes(2) if answer in ('opt-data', 'short-opt') else b''
            if answer == 'short-opt':
                option = option[:-1]
            ttl = 1 << 24 if answer == 'badvers' else 0
            body += (b'\0' + struct.pack('!HHIH', 41, 1232, ttl, len(option)) + option) * ar
        if answer == 'trailing':
            body += b'\0'
        self.data = io.BytesIO(struct.pack('!H', len(body)) + body)
    def recv(self, size):
        return self.data.read(size)

for answer, expected in ((b'\xc0\x00\x02\x01', 0), ('alias', 0), (b'\0'*4, 2), (0, 2), (3, 2), (5, 2),
                         ('soa', 2), ('opt', 2), ('opt-data', 2), ('badvers', 1), ('short-opt', 1),
                         ('double-opt', 1), (2, 1), ('timeout', 1), (bytes(3), 1), ('bad-soa', 1),
                         ('pointer', 1), ('cycle', 1), ('unrelated', 1), ('missing-ns', 1),
                         ('missing-nxdomain-ns', 1), ('missing-ar', 1), ('trailing', 1)):
    with patch.object(socket, 'create_connection', return_value=contextlib.nullcontext(Socket())), \
         patch.object(os, 'fdopen', return_value=io.StringIO('test.example\n')), \
         contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        try:
            runpy.run_path(tool)
        except SystemExit as exc:
            status = exc.code if isinstance(exc.code, int) else 1
        else:
            status = 0
        assert status == expected, (answer, status)
PY
echo 'PASS 合成 DNS 报文核对 CNAME、A、SOA 和分区计数，区分合法无地址、服务故障和异常应答'
# 只替换真正发包的 Python 入口，保留本机端点和域名的选择逻辑。
python3() {
    if [[ ${FUNCNAME[1]:-} != agh_lookup ]]; then command python3 "$@"; return; fi
    [[ $# == 4 && $1 == - && $2 == '127.0.0.1 53335' && -z $3 && $4 == health ]] || unexpected
    local probe
    IFS= read -r probe <&3 || unexpected
    mock_agh_answer "$probe"
}
mock_agh_answer() { [[ $1 == target.example ]] || unexpected; }
nginx() { unexpected; }
nginx_check() { unexpected; }
cert_ready() { unexpected; }
apt-get() { unexpected; }
daily_present() { return 1; }
daily_disable() { echo "jobs $*" >>"$events"; }
firewall_sync() { is_light && echo firewall >>"$events" || unexpected; }
defaults light
ID=00000000-0000-4000-8000-000000000001 SID=aa PRIV=$(printf 'A%.0s' {1..43})
DOMAIN=target.example SERVER_IP=192.0.2.7
STAGE=$box/stage
render_all
stage_services
cp -r "$STAGE/config" "$live$CONF"
cp "$STAGE/settings.json" "$live$STATE_DIR/settings.json"
cp "$STAGE/unit" "$live$UNIT"
cp "$STAGE/rotate" "$live$ROTATE"
echo unrelated >"$live$SITE"
echo unrelated >"$live$NG_MAIN"
mkdir -p "$live$BARK_DATA" "$live$CERT_DIR/.acme" "$live${ACME%/*}"
echo unrelated >"$live$BARK_DATA/bark.db"
echo unrelated >"$live$CERT_DIR/.acme/active"
echo unrelated >"$live$ACME"
[[ $(cb_available) == xray ]]
if cb_capture manual '' nginx >"$box/out" 2>&1; then exit 1; fi
grep -q '轻量模式' "$box/out"
policy=$(cb_policy)
cb_engine policy-write "$(jq -c '.scheduled=true|.keep=1' <<<"$policy")" "$policy"
[[ $(cb_engine select scheduled) == 'xray system' ]]
[[ $(STATE_DIR=$live$STATE_DIR cb_ui_scheduled_names 'xray nginx acme agh bark system') == 'Xray、AdGuard Home、系统设置' ]]
point=$(cb_capture edit '' xray)
cb_engine verify "$point"
[[ $(cb_engine choices) == $'xray\t'"$point"$'\tedit\tlight' ]]
echo '{"version":2}' >"$live$STATE_DIR/settings.json"
if cb_engine preview "$point" "$box" "$(cb_sysinfo)" xray >"$box/out" 2>&1; then exit 1; fi
grep -q '部署模式不同' "$box/out"
full=$(cb_capture edit '' xray nginx)
[[ -f $store/$point/xray.tar.gz ]]
cp "$STAGE/settings.json" "$live$STATE_DIR/settings.json"
if cb_engine preview "$full" "$box" "$(cb_sysinfo)" xray >"$box/out" 2>&1; then exit 1; fi
grep -q '部署模式不同' "$box/out"
echo 'PASS 轻量范围排除无关组件，保留跨模式副本且拒绝直接覆盖'

rm -rf -- "$live$CONF" "$live$STATE_DIR/settings.json" "$live$UNIT" "$live$ROTATE"
if cb_engine preview "mix:xray=$point,nginx=$full" "$box" "$(cb_sysinfo)" xray nginx >"$box/out" 2>&1; then exit 1; fi
grep -q '组合恢复' "$box/out"
if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
grep -q '已有服务或站点' "$box/out"
[[ ! -e $live$STATE_DIR/settings.json ]]
mv "$live$SITE" "$live${SITE%/*}/other.conf"
mv "$live$ACME" "$live${ACME%/*}/other"
(
    yesno() { echo unrelated >"$live$BARK_SITE"; }
    if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
    grep -q '确认期间目标机出现' "$box/out"
    [[ $(<"$live$BARK_SITE") == unrelated && ! -e $live$STATE_DIR/settings.json ]]
    mv "$live$BARK_SITE" "$box/bark.saved"
)
(
    source <(declare -f read_state | sed '1s/read_state/read_state_actual/')
    source <(declare -f render_dns | sed '1s/render_dns/render_dns_actual/')
    read_state() { echo read >>"$box/seed-reads"; read_state_actual "$@"; }
    render_dns() { echo render >>"$box/seed-dns"; render_dns_actual "$@"; }
    DOMAIN=outer.invalid
    cb_restore "$point" xray >"$box/out"
    [[ $(<"$box/seed-reads") == read && $DOMAIN == outer.invalid ]]
    [[ $(<"$box/seed-dns") == render ]]
)
grep -qx seed "$events"
cmp "$live$STATE_DIR/settings.json" "$STAGE/settings.json"
[[ $(<"$live${SITE%/*}/other.conf") == unrelated ]]
cp "$STAGE/unit" "$live$UNIT"
touch "$live$XRAY"; chmod 700 "$live$XRAY"
echo '{}' >"$live$CONF/01_reality_vision_443.json"
cb_restore "$point" xray >"$box/out"
cmp "$live$CONF/01_reality_vision_443.json" "$STAGE/config/01_reality_vision_443.json"
grep -qx 'restart xray' "$events"
grep -qx health "$events"
echo 'PASS 轻量 Xray 单独恢复支持空机与已有主机，无 Nginx、证书检查或变更'

(
    src=$box/check cb_host=$live
    mkdir -p "$src$STATE_DIR" "$src${AGH_CONF%/*}"
    cp -r "$STAGE/config" "$src$CONF"
    DNS_JSON='{"servers":[{"address":"127.0.0.1","port":53335},{"address":"8.8.8.8","enabled":false}]}'
    save_state "$src$STATE_DIR/settings.json"
    render_dns >"$src$CONF/11_dns.json"
    if cb_light_inbounds "$src" "$WORK" ' xray ' >"$box/out" 2>&1; then exit 1; fi
    grep -q '依赖本机' "$box/out"
    cb_light_inbounds "$src" "$WORK" ' xray agh '
    (
        cp -r "$live" "$box/agh-live"
        cp -r "$src" "$box/agh-src"
        live=$box/agh-live src=$box/agh-src active=1
        mkdir -p "$src${UNIT%/*}" "$live${AGH_BIN%/*}" "$live${AGH_CONF%/*}"
        cp "$STAGE/unit" "$src$UNIT"
        agh_render_unit >"$src$AGH_UNIT"
        agh_template >"$src$AGH_CONF"
        printf '#!/bin/sh\n[ "$1" = --check-config ] && [ -s "$3" ]\n' >"$live$AGH_BIN"
        chmod 700 "$live$AGH_BIN"
        systemctl() {
            case $* in
                'is-active --quiet xray') return 0 ;;
                'is-active --quiet AdGuardHome') ((active)) ;;
                *) unexpected ;;
            esac
        }
        echo 'http: [' >"$live$AGH_CONF"
        cb_preflight "$src" xray agh >"$box/out" 2>&1
        [[ ${CB_SVC[AdGuardHome]} == pause ]]
        if cb_preflight "$src" xray >"$box/out" 2>&1; then exit 1; fi
        grep -q '依赖本机' "$box/out"
        cp "$src$AGH_CONF" "$live$AGH_CONF"
        cb_preflight "$src" xray >"$box/out"
        # 旧版行内 YAML 省略 serve_plain_dns，也能直接核对本机固定端口。
        printf 'http: {address: "127.0.0.1:3000"}\ndns: {bind_hosts: ["127.0.0.1"], port: 53335}\ntls: {enabled: false}\n' >"$live$AGH_CONF"
        cb_light_live_agh "$live" "$src"
        cp "$src$AGH_CONF" "$live$AGH_CONF"
        if cb_light_inbounds "$src" "$WORK" ' xray ' >"$box/out" 2>&1; then exit 1; fi
        grep -q '依赖本机' "$box/out"
        sed -i 's/127.0.0.1:3000/0.0.0.0:3000/' "$src$AGH_CONF"
        if cb_preflight "$src" xray agh >"$box/out" 2>&1; then exit 1; fi
        grep -q '轻量模式仅支持' "$box/out"
        cp "$live$AGH_CONF" "$src$AGH_CONF"
        active=0
        if cb_preflight "$src" xray >"$box/out" 2>&1; then exit 1; fi
        grep -q '依赖本机' "$box/out"
        if cb_preflight "$src" xray agh >"$box/out" 2>&1; then exit 1; fi
        grep -q '仍将停用' "$box/out"
        echo '{"services":{"AdGuardHome":"pause"},"pausing":["AdGuardHome"]}' >"$box/pending"
        replan=1 cb_preflight "$src" xray agh >"$box/out"
        [[ ${CB_SVC[resume_AdGuardHome]} == 1 ]]
        DNS_JSON=$(dns_default)
        save_state "$src$STATE_DIR/settings.json"
        render_dns >"$src$CONF/11_dns.json"
        cb_preflight "$src" xray agh >"$box/out" 2>&1
        grep -q '备用 DNS' "$box/out"
        [[ ${CB_SVC[AdGuardHome]} == inactive ]]
    )
    echo 'PASS 轻量联合恢复检查候选 AGH，区分本机复用、保持停用和中断重试'
    DNS_JSON=$(dns_default)
    save_state "$src$STATE_DIR/settings.json"
    render_dns >"$src$CONF/11_dns.json"
    cb_light_inbounds "$src" "$WORK" ' xray ' >"$box/out" 2>&1
    grep -q '备用 DNS' "$box/out"
    echo '{"inbounds":[{"port":18081}]}' >"$src$CONF/02_reality_xhttp_443.json"
    if cb_light_inbounds "$src" "$WORK" ' xray agh ' >"$box/out" 2>&1; then exit 1; fi
    grep -q '入口' "$box/out"
    daily_light_defaults true
    daily_json >"$src$STATE_DIR/daily.json"
    if cb_daily_validate "$src" 03:15 >"$box/out" 2>&1; then exit 1; fi
    grep -q '同时恢复' "$box/out"
    printf 'http: {address: "127.0.0.1:3000"}\ndns: {bind_hosts: ["127.0.0.1"], port: 53335}\ntls: {enabled: false}\n' >"$src$AGH_CONF"
    mkdir -p "$src${AGH_UNIT%/*}"
    agh_render_unit >"$src$AGH_UNIT"
    if cb_daily_validate "$src" 03:15 >"$box/out" 2>&1; then exit 1; fi
    grep -q '补齐程序' "$box/out"
    cb_daily_validate "$src" 03:15 locked 1
    cb_svc_agh "$live" "$src" "$src$CERT_DIR" "$WORK" '' seed
    sed -i 's/127.0.0.1:3000/0.0.0.0:3000/' "$src$AGH_CONF"
    if cb_svc_agh "$live" "$src" "$src$CERT_DIR" "$WORK" '' seed >"$box/out" 2>&1; then exit 1; fi
    grep -q '轻量模式' "$box/out"
    DAILY_ACME=true
    daily_json >"$src$STATE_DIR/daily.json"
    if cb_daily_validate "$src" 03:15 >"$box/out" 2>&1; then exit 1; fi
    grep -q '证书续期' "$box/out"
)
echo 'PASS 轻量恢复核对真实入口、DNS 依赖、面板监听和维护计划，有备用 DNS 时允许继续'

(
    cp -r "$live" "$box/restore-live"
    live=$box/restore-live events=$box/restore-events active=1 fault='' answers=1
    mkdir -p "$live${AGH_BIN%/*}" "$live${AGH_CONF%/*}"
    agh_template >"$live$AGH_CONF"
    agh_render_unit >"$live$AGH_UNIT"
    chmod 644 "$live$AGH_UNIT"
    printf '#!/bin/sh\n[ "$1" = --check-config ] && [ -s "$3" ]\n' >"$live$AGH_BIN"
    chmod 700 "$live$AGH_BIN"
    source <(sed -n '/^health() {/,/^}/p' "$panel")
    ss() { echo 'users:(("xray",pid=101,fd=4))'; }
    systemctl() {
        case $* in
            'is-active --quiet xray') return 0 ;;
            'is-active --quiet AdGuardHome') ((active)) ;;
            'show -p MainPID --value xray') echo 101 ;;
            'show -p InvocationID --value xray') printf '1%.0s' {1..32} ;;
            'stop AdGuardHome') active=0; echo stopped >>"$events" ;;
            'start AdGuardHome') active=1; echo started >>"$events" ;;
            'restart xray')
                echo restart >>"$events"
                if [[ $fault == late ]]; then active=0; fi
                if [[ $fault == silent-late ]]; then answers=0; fi ;;
            *) unexpected ;;
        esac
    }
    sleep() { [[ $1 == 1 ]] || unexpected; }
    mock_agh_answer() {
        echo "$1" >>"$box/probes"
        case "$1" in
            target.example) if [[ $fault == filtered ]]; then return 2; fi; ((answers)) ;;
            example.com) ((answers)) ;;
            internal.example)
                if [[ $fault == retry && $(wc -l <"$box/probes") == 1 ]]; then return 1; fi
                [[ $fault != unavailable ]] ;;
            *) unexpected ;;
        esac
    }
    yesno() {
        case $fault in
            stop) active=0 ;;
            silent) answers=0 ;;
            port) sed -i 's/port: 53335/port: 53336/' "$live$AGH_CONF" ;;
        esac
    }
    # 非 root 离线测试只模拟本次恢复执行记录的属主。
    stat() {
        if [[ $* == "-c %a:%u $record" && $(command stat -c '%a:%u' "$record") == "600:$EUID" ]]; then
            echo 600:0
        else command stat "$@"; fi
    }
    set_dns() {
        DNS_JSON=$1
        save_state "$live$STATE_DIR/settings.json"
        render_dns >"$live$CONF/11_dns.json"
    }
    record=''
    set_dns '{"servers":[{"address":"127.0.0.1","port":53335}]}'
    point=$(cb_capture manual '' xray agh)
    record=$live/root/bak/components/.restore-$point.json
    set_dns "$(light_dns 0)"
    cp "$live$CONF/11_dns.json" "$box/prior-dns"
    for fault in stop port silent; do
        if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
        grep -q '确认期间 Xray DNS' "$box/out"
        cmp "$live$CONF/11_dns.json" "$box/prior-dns"
        [[ ! -e $record && ! -e $events ]]
        agh_template >"$live$AGH_CONF"
    done
    # 即使勾选了 AGH，只要文件无差异，恢复仍然依赖正在运行的本机服务。
    fault=stop
    if cb_restore "$point" xray agh >"$box/out" 2>&1; then exit 1; fi
    grep -q '确认期间 Xray DNS' "$box/out"
    [[ ! -e $record && ! -e $events ]]
    fault=late
    if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
    grep -q '文件已恢复，Xray DNS' "$box/out"
    jq -e '.phase=="services"' "$record" >/dev/null
    cp "$record" "$box/prior-record"
    fault=stop
    if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
    grep -q '确认期间 Xray DNS' "$box/out"
    cmp "$record" "$box/prior-record"
    fault=''
    cb_restore "$point" xray >"$box/out" 2>&1
    [[ ! -e $record && $(grep -cx restart "$events") == 1 ]]
    echo 'PASS 轻量恢复在确认和应用后复查 AGH，服务停用或端口变化可安全中止和重试'

    set_dns "$(light_dns 0)"
    : >"$events"
    fault=silent-late
    if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
    grep -q '文件已恢复，Xray DNS' "$box/out"
    jq -e '.phase=="services"' "$record" >/dev/null
    cp "$record" "$box/prior-record"
    answers=0
    if cb_restore "$point" xray >"$box/out" 2>&1; then exit 1; fi
    grep -q '依赖本机 AdGuard Home' "$box/out"
    cmp "$record" "$box/prior-record"
    answers=1 fault=filtered
    : >"$box/probes"
    cb_restore "$point" xray >"$box/out" 2>&1
    [[ ! -e $record && $(grep -cx restart "$events") == 1 ]]
    [[ $(<"$box/probes") == $'target.example\nexample.com\ntarget.example\nexample.com\ntarget.example\nexample.com' ]]
    echo 'PASS 本机 DNS 运行但解析失败保留恢复进度，目标被过滤时使用备用探测域名，重试不重复重启'

    set_dns "$(dns_default)"
    shared=$(cb_capture manual '' xray)
    sed -i 's/serve_plain_dns: true/serve_plain_dns: false/' "$live$AGH_CONF"
    if cb_restore "$point" xray agh >"$box/out" 2>&1; then exit 1; fi
    grep -q '监听地址或端口不同' "$box/out"
    sed -i '/serve_plain_dns:/d' "$live$AGH_CONF"
    : >"$box/probes"
    cb_restore "$point" xray agh >"$box/out" 2>&1
    [[ $(<"$box/probes") == $'target.example\nexample.com' ]]
    grep -qx stopped "$events"
    grep -qx started "$events"
    grep -q 'serve_plain_dns: true' "$live$AGH_CONF"
    fault=stop
    cb_restore "$shared" xray >"$box/out" 2>&1
    grep -q '备用 DNS' "$box/out"
    # 仅指定规则依赖本机 AGH。不能用无关公网应答替代这条规则。
    set_dns '{"servers":["1.1.1.1",{"address":"127.0.0.1","port":53335,"domains":["full:disabled.example"],"enabled":false},{"address":"tcp+local://127.0.0.1:53335","domains":["geosite:local","full:internal.example"]}],"disableFallbackIfMatch":true}'
    printf 'http: {address: "127.0.0.1:3000"}\ndns: {bind_hosts: ["127.0.0.1"], port: 53335}\ntls: {enabled: false}\n' >"$live$AGH_CONF"
    scoped=$(cb_capture manual '' xray agh)
    set_dns "$(light_dns 0)"
    : >"$box/probes"
    fault=unavailable
    if cb_restore "$scoped" xray >"$box/out" 2>&1; then exit 1; fi
    grep -q '依赖本机' "$box/out"
    [[ $(<"$box/probes") == internal.example ]]
    : >"$box/probes"
    fault='' answers=0
    cb_restore "$scoped" xray >"$box/out" 2>&1
    [[ $(<"$box/probes") == $'internal.example\ninternal.example\ninternal.example' ]]
    set_dns "$(light_dns 0)"
    echo '# changed' >>"$live$AGH_CONF"
    : >"$box/probes"
    fault=retry
    cb_restore "$scoped" xray agh >"$box/out" 2>&1
    [[ $(<"$box/probes") == $'internal.example\ninternal.example' ]]
    echo 'PASS 仅依赖本机分流规则时验证实际域名，行内 YAML 联合恢复会等待本机应答'
    # 独立的必选规则不能互为备用。即使目标列在第三位，也应先测目标，再测另一个明确域名。
    set_dns '{"servers":["1.1.1.1",{"address":"tcp+local://127.0.0.1:53335","domains":["full:internal.example","full:other.example","full:TARGET.example."]}],"disableFallbackIfMatch":true}'
    required=$(cb_capture manual '' xray)
    set_dns "$(light_dns 0)"
    cp "$live$CONF/11_dns.json" "$box/prior-dns"
    cp "$events" "$box/prior-events"
    for fault in first filtered unavailable; do
        : >"$box/probes"
        answers=1
        if [[ $fault == first ]]; then answers=0; fi
        if cb_restore "$required" xray >"$box/out" 2>&1; then exit 1; fi
        grep -q '依赖本机' "$box/out"
        if [[ $fault == unavailable ]]; then
            [[ $(<"$box/probes") == $'target.example\ninternal.example' ]]
        else [[ $(<"$box/probes") == target.example ]]; fi
        cmp "$live$CONF/11_dns.json" "$box/prior-dns"
        cmp "$events" "$box/prior-events"
    done
    : >"$box/probes"
    fault='' answers=1
    cb_restore "$required" xray >"$box/out" 2>&1
    [[ $(<"$box/probes") == $'target.example\ninternal.example\ntarget.example\ninternal.example\ntarget.example\ninternal.example' ]]
    echo 'PASS 精确分流优先验证目标，任一必测域名失败都不会发布，均成功时确认前后及恢复后分别复核'
    (
        mock_agh_answer() {
            echo "$1" >>"$box/probes"
            case $1 in
                app.corp.example|internal.example) return 0 ;;
                corp.example) return "$apex_status" ;;
                outside.example|example.com) ((answers)) ;;
                *) unexpected ;;
            esac
        }
        state=$box/dns-rules
        mkdir -p "$state$STATE_DIR"
        rules() {
            : >"$box/probes"
            DOMAIN=$1
            DNS_JSON=$(jq -cn --argjson rules "$2" --arg general "$3" \
                '{servers:[$general,{address:"tcp+local://127.0.0.1:53335",domains:$rules}],disableFallback:true}')
            save_state "$state$STATE_DIR/settings.json"
        }
        apex_status=2
        rules app.corp.example '["domain:CORP.example."]' 1.1.1.1
        cb_light_live_agh "$live" "$state"
        AGH_CONF=$live$AGH_CONF agh_wait_configured '' "$state$STATE_DIR/settings.json"
        [[ $(<"$box/probes") == $'app.corp.example\napp.corp.example' ]]
        rules outside.example '["domain:corp.example"]' 1.1.1.1
        cb_light_live_agh "$live" "$state" >"$box/out" 2>&1
        grep -q '未验证实际分流规则' "$box/out"
        [[ $(<"$box/probes") == corp.example ]]
        apex_status=1
        if cb_light_live_agh "$live" "$state" >"$box/out" 2>&1; then exit 1; fi
        rules outside.example '["geosite:local"]' 1.1.1.1
        cb_light_live_agh "$live" "$state" >"$box/out" 2>&1
        grep -q '未验证实际分流规则' "$box/out"
        # 通用解析仅有本机时，不能因单个分流域名成功就放过通用解析失败。
        answers=0
        rules outside.example '["full:internal.example","full:other.example"]' tcp+local://127.0.0.1:53335
        if cb_light_live_agh "$live" "$state" >"$box/out" 2>&1; then exit 1; fi
        [[ $(<"$box/probes") == $'outside.example\nexample.com' ]]
    )
    echo 'PASS 后缀规则命中目标子域，未知分流仅确认应答，保留通用 DNS 的独立核对'
    if grep '^unexpected ' "$events"; then exit 1; fi
    echo 'PASS 联合恢复兼容缺省普通 DNS，拒绝显式关闭，存在备用 DNS 时仅警告'
)

(
    BASE=$live$BASE STATE_DIR=$live$STATE_DIR CONF=$live$CONF SHARE=$live$SHARE
    XRAY=$live$XRAY UNIT=$live$UNIT ROTATE=$live$ROTATE
    SITE=$live$SITE NG_MAIN=$live$NG_MAIN WEB_DIR=$live$WEB_DIR CERT_DIR=$live$CERT_DIR ACME=$live$ACME
    AGH_BIN=$live$AGH_BIN AGH_UNIT=$live$AGH_UNIT AGH_CONF=$live$AGH_CONF
    BARK_SITE=$live$BARK_SITE BARK_BIN=$live$BARK_BIN BARK_DATA=$live$BARK_DATA BARK_UNIT=$live$BARK_UNIT
    begin_edit() { :; }
    lock_edit() { :; }
    ufw_ssh_ports() { echo 22; }
    stack_flags() { :; }
    guard_uninstall() { :; }
    xray_guard_remove() { [[ -x $XRAY && -f $UNIT ]]; }
    bark_exists() { unexpected; }
    cp "${SITE%/*}/other.conf" "$SITE"
    cp "${ACME%/*}/other" "$ACME"
    if uninstall_menu --preview site >"$box/out" 2>&1; then exit 1; fi
    grep -q '轻量模式不管理' "$box/out"
    uninstall_menu all <<<REMOVE-ALL >"$box/out"
    grep -qx firewall "$events"
    [[ ! -e $XRAY && ! -e $UNIT && ! -e $CONF && ! -e $STATE_DIR/settings.json ]]
    for path in "$SITE" "$NG_MAIN" "$CERT_DIR/.acme/active" "$ACME" "$BARK_DATA/bark.db"; do
        [[ $(<"$path") == unrelated ]]
    done
    mv "$SITE" "$box/site.saved"
    mv "$ACME" "$box/acme.saved"
)
cb_engine retained-check light
[[ $(cb_available) == system ]]
if cb_engine retained-check full >"$box/out" 2>&1; then exit 1; fi
point=$(cb_engine choices | awk '$1=="xray" && $3=="install" {print $2}')
[[ -n $point ]]
cb_restore "$point" xray >"$box/out"
[[ $(grep -cx seed "$events") == 2 && ! -e $live$STATE_DIR/uninstalled.json ]]
echo 'PASS 轻量完整卸载和重新部署保留非受管网站、Bark 和证书'

(
    STATE_DIR=$box/state SITE=$box/site NG_MAIN=$box/nginx.conf WEB_DIR=$box/www
    CERT_DIR=$box/cert ACME=$box/acme BARK_SITE=$box/bark AGH_BIN=$box/agh AGH_CONF=$box/agh.yaml AGH_UNIT=$box/agh.unit
    UNIT=$box/unit XRAY=$box/xray CONF=$box/config
    mkdir -p "$STATE_DIR"
    defaults
    DOMAIN=panel.example ID=00000000-0000-4000-8000-000000000001 SID=aa
    PRIV=$(printf 'A%.0s' {1..43}) PUB=$(printf 'k%.0s' {1..43})
    save_state "$STATE_DIR/settings.json"
    echo unit >"$UNIT"
    render_site >"$SITE"
    render_ng_main >"$NG_MAIN"
    bark_exists() { return 1; }
    nginx() { [[ $1 == -T ]] && cat "$NG_MAIN"; }
    nginx_preflight() { [[ -z $1 && $2 == "$NG_MAIN" ]]; }
    nginx_check() { :; }
    apt-get() { [[ $* == '-s remove nginx' ]]; }
    run_checked() { [[ $* == '卸载 Nginx apt-get -y remove nginx' ]] || unexpected; }
    cb_before() { [[ $* == 'install system nginx' ]] || unexpected; }
    touch "$AGH_BIN" "$AGH_UNIT"; chmod 700 "$AGH_BIN"
    echo 'tls: {enabled: true}' >"$AGH_CONF"
    uninstall_menu --switch-preview >"$box/out"
    [[ -f $SITE ]]
    exec 9>"$box/manager.lock"
    flock 9
    if uninstall_menu --switch-locked >"$box/out" 2>&1; then exit 1; fi
    grep -q '本机 DNS' "$box/out"
    printf 'http: {address: "127.0.0.1:3000"}\ndns: {bind_hosts: ["127.0.0.1"], port: 53335}\ntls: {enabled: false}\n' >"$AGH_CONF"
    echo 'custom' >>"$SITE"
    if uninstall_menu --switch-locked >"$box/out" 2>&1; then exit 1; fi
    grep -q '自定义' "$box/out"
    render_site >"$SITE"
    uninstall_menu --switch-locked >"$box/out"
    [[ ! -e $SITE && -f $UNIT && -f $STATE_DIR/settings.json ]]
    grep -qx 'jobs acme bark' "$events"
)
if grep '^unexpected ' "$events"; then exit 1; fi
echo 'PASS 切换预检兼容待转换 AGH，锁内拒绝旧 TLS 和自定义网站，保留 Xray'
