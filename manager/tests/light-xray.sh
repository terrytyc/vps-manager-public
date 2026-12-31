#!/usr/bin/env bash
# 在临时目录中使用构建产物的实际渲染、预览、发布与回滚。监听和系统操作均使用替身。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL light-xray line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/etc/|$box/etc/|g;s|/root/|$box/root/|g;s|/var/lib/|$box/lib/|g;s|/var/log/|$box/log/|g" \
    -e "s|/usr/local/bin/xray|$box/xray|g;s|/run/lock|$box/lock|g" "$1")
WORK=$box/work
[[ $BASE == "$box/etc/xray" && $STATE_DIR == "$BASE/manager" && $XRAY == "$box/xray" ]]
mkdir -p "$WORK" "$STATE_DIR" "${UNIT%/*}" "${ROTATE%/*}" "$box/lock"
touch "$XRAY"; chmod 700 "$XRAY"
events=$box/events
fault=''
unexpected() { echo unexpected >>"$events"; exit 91; }
systemctl() {
    case $* in
        'is-active --quiet xray') [[ -e $box/running ]] ;;
        'is-enabled xray') if [[ -e $box/enabled ]]; then echo enabled; else return 1; fi ;;
        'enable xray') touch "$box/enabled" ;;
        'daemon-reload') echo reload >>"$events" ;;
        'start xray'|'restart xray')
            echo "$1" >>"$events"
            if [[ $fault == persistent ]]; then return 1; fi
            if [[ $fault == restart && ! -e $box/fault ]]; then touch "$box/fault"; return 1; fi
            touch "$box/running" ;;
        *) unexpected ;;
    esac
}
ss() {
    case $* in
        '-H -lntp sport = :'*) ;;
        *) unexpected ;;
    esac
    local port=${*: -1}
    port=${port##*:}
    [[ $port == 443 || $port == "$P_VIS" || $port == "$P_REAL" ]] || unexpected
    [[ -e $box/running ]] || return 0
    if [[ $fault == listener && $port == 443 && ! -e $box/fault && -e $box/applied ]]; then
        touch "$box/fault"; return 0
    fi
    printf 'users:(("xray",pid=123,fd=4))\n'
}
firewall_sync() {
    echo firewall >>"$events"
    if [[ $fault == firewall && ! -e $box/fault ]]; then touch "$box/fault"; return 1; fi
    ufw_ports existing >"$box/published-ports"
}
stat() {
    if [[ ${2:-} == '%a:%u:%h' && ${3:-} == "$STATE_DIR/config.pending-apply" ]]; then
        command stat -c '%a:0:%h' "$3"
    else command stat "$@"; fi
}
chgrp() { [[ $1 == -R && $2 == xray && $3 == "$BASE"/.candidate.* ]]; }
cb_before() { [[ $1 == edit && $* != *nginx* && $* != *acme* && $* != *bark* ]] || unexpected; }
sleep() { touch "$box/applied"; }
ui_report() { :; }
yesno() { return 0; }
(
    # 使用真实校验入口，仅替换被调用的 Xray 程序。
    sample_xray() {
        [[ $* == "run -test -confdir $CONF" ]] || exit 91
        echo '[Warning] infra/conf: REALITY: Listening on non-443 port'
        echo '[Warning] REALITY: another warning'
        echo '[Warning] REALITY: another warning'
        if [[ $fault == invalid ]]; then echo 'invalid config' >&2; return 23; fi
    }
    xray_check sample_xray "$CONF" >"$box/check" 2>&1
    [[ $(<"$box/check") == '提示 REALITY: another warning' ]]
    VERBOSE=1 xray_check sample_xray "$CONF" >"$box/verbose" 2>&1
    [[ $(<"$box/verbose") == $'[Warning] REALITY: another warning\n[Warning] REALITY: another warning' ]]
    fault=invalid
    if xray_check sample_xray "$CONF" >"$box/error" 2>&1; then exit 1; else [[ $? == 23 ]]; fi
    grep -Fq 'Xray 配置校验 失败（23）' "$box/error"
    grep -Fq 'invalid config' "$box/error"
)
echo 'PASS 普通和详细校验成功时仅略过 REALITY 独立端口提示，保留其他警告和失败原因'
xray_check() { [[ -s $2/01_reality_vision_443.json ]]; }
nginx() { unexpected; }
nginx_check() { unexpected; }
cert_ready() { unexpected; }
prepare_web() { unexpected; }
check_domain_change() { unexpected; }
light_target_check() { unexpected; }
stage_bark() { unexpected; }
keypair() { PUB=$(printf 'k%.0s' {1..43}); }
defaults light 0 7412 0
ID=00000000-0000-4000-8000-000000000001 SID=aa PRIV=$(printf 'A%.0s' {1..43})
DOMAIN=target.example SERVER_IP=192.0.2.42
[[ $P_VIS == 0 && $P_REAL == 7412 && $P_TLS == 0 ]]
[[ $(ufw_ports initial) == $'443/tcp\n7412/tcp' ]]
# 从完整模式切换时，磁盘可能仍是原来的完整配置，不应为新机引入旧网站端口。
echo '{"version":2,"P_VIS":"7413","P_REAL":"7778","P_TLS":"7411"}' >"$STATE_DIR/settings.json"
[[ $(ufw_ports initial) == $'443/tcp\n7412/tcp' ]]
rm "$STATE_DIR/settings.json"
STAGE='' install_candidate_check
STAGE=$WORK/stage
render_all
stage_services
[[ -s $STAGE/unit && -s $STAGE/rotate && ! -e $STAGE/site.conf && ! -e $STAGE/nginx.conf ]]
[[ $(find "$STAGE/config" -name '0[1-6]*' -printf '%f\n' | sort) == $'01_reality_vision_443.json\n05_reality_xhttp_standalone.json' ]]
jq -es 'all(.[]; .inbounds[0] |
    .streamSettings.security=="reality" and .streamSettings.realitySettings.target=="target.example:443" and
    .streamSettings.realitySettings.serverNames==["target.example"] and (.settings|has("fallbacks")|not)) and
    .[0].inbounds[0].settings.clients[0].flow=="xtls-rprx-vision" and
    .[1].inbounds[0].streamSettings.network=="xhttp"' "$STAGE/config"/0[15]* >/dev/null
declare -A changes=()
FORCE_SERVICES=1 build_plan changes
[[ ${changes[@nginx]} == keep && ${changes[@xray]} == start && ${changes[@backup]} == xray ]]
FORCE_SERVICES=1 commit_config 1
[[ -f $box/enabled && -f $box/running && ! -e $STATE_DIR/config.pending-apply ]]
health 123
[[ $(<"$box/published-ports") == $'443/tcp\n7412/tcp' ]]
echo 'PASS 轻量部署只生成 Vision 与可选 REALITY 入站，服务、自启、监听和防火墙不依赖站点'

# 编辑实际经过候选计划、目录交换和生效回执，拒绝任何网站相关动作。
edit() (
    begin_edit
    read_state "$STATE_DIR/settings.json"
    P_VIS=$1 P_REAL=$2 SERVER_IP=$3
    : >"$box/compares"
    jq() {
        if [[ ${!#} == "$WORK/new-input" ]]; then printf j >>"$box/compares"; fi
        command jq "$@"
    }
    xray_check() {
        if [[ $2 == "$STAGE/probe" ]]; then printf p >>"$box/compares"; fi
        [[ -s $2/01_reality_vision_443.json ]]
    }
    apply_changes 0 0
)
: >"$events"
edit 7413 7412 2001:db8::1 >"$box/edit" 2>&1
[[ $(<"$box/compares") == jp ]]
grep -q '配置提交完成' "$box/edit"
[[ $(<"$events") == $'restart\nfirewall' ]]
[[ $(<"$box/published-ports") == $'443/tcp\n7413/tcp\n7412/tcp' ]]
(export_clients 1) >"$box/common"
(export_clients 1 0 1) >"$box/mobile"
python3 -ISB - "$ID" "$box/common" "$box/mobile" <<'PY'
import base64
import sys
import urllib.parse as url

for mobile, path in enumerate(sys.argv[2:]):
    with open(path) as stream:
        links = [line.strip() for line in stream if line.startswith("vless://")]
    assert len(links) == 3
    for link, port in zip(links, [443, 7413, 7412]):
        parsed = url.urlsplit(link)
        query = url.parse_qs(parsed.query)
        authority = base64.b64decode(parsed.netloc).decode() if mobile else parsed.netloc
        assert authority == (":" if mobile else "") + f"{sys.argv[1]}@[2001:db8::1]:{port}"
        assert query["peer" if mobile else "sni"] == ["target.example"]
        if port == 7412:
            assert query["obfsParam" if mobile else "host"] == ["target.example"]
PY
# 非交互菜单中 10 对应快捷键 A。捕获二维码编码器的输入，核对批量导出、切换和重进后的单个入口。
(
    qrencode() {
        [[ $* == '-8 -t ANSIUTF8' ]] || return 1
        cat >>"$box/qr"
        printf '\n' >>"$box/qr"
    }
    clients <<<$'2\n10\n2\n0'
    clients <<<$'3\n0'
) >"$box/client-menu"
grep -q '标准 VLESS → 小火箭' "$box/client-menu"
grep -q '小火箭 → 标准 VLESS' "$box/client-menu"
{
    grep -h '^vless://' "$box/common" "$box/mobile"
    grep -m1 '^vless://' "$box/common"
} >"$box/expected-qr"
cmp -s "$box/expected-qr" "$box/qr"
echo 'PASS 默认使用标准 VLESS，切换小火箭及重新进入后二维码与对应链接一致'
: >"$events"
edit 7413 7412 192.0.2.43 >"$box/only-ip" 2>&1
[[ ! -s $events && $(<"$box/compares") == jp ]]
edit 7413 7412 192.0.2.43 >"$box/same" 2>&1
[[ ! -s $events && $(<"$box/compares") == j ]]
grep -q '未修改配置' "$box/same"
(export_clients 1 0 0) >"$box/common"
[[ $(grep -c '^vless://.*@192.0.2.43:' "$box/common") == 3 ]]
echo 'PASS 客户端区分 IPv4、IPv6 连接地址和 REALITY 目标，单改服务器 IP 不重启'

cp -a "$CONF" "$box/before"
cp "$STATE_DIR/settings.json" "$box/settings"
(
    # 用户确认前，服务已被自动拉起。旧计划的 start 不会让它重新加载配置。
    rm "$box/running"
    yesno() { touch "$box/running"; }
    cb_before() { unexpected; }
    if (edit 0 7412 192.0.2.43) >"$box/review" 2>&1; then exit 1; fi
    grep -q 'Xray 启动' "$box/review"
    grep -q 'xray 运行状态已变化' "$box/review"
    [[ -f $box/running && ! -s $events && ! -e $STATE_DIR/config.pending-apply ]]
    diff -qr "$box/before" "$CONF" >/dev/null
    cmp "$box/settings" "$STATE_DIR/settings.json"
)
echo 'PASS 轻量模式确认前 Xray 已自行启动，放弃旧动作且不写入配置'
(
    # 直接执行配置预览也应检查保存的独立端口，不能把占用冲突显示成正常计划。
    ss() {
        if [[ $* == '-H -lntp sport = :7412' ]]; then echo 'users:(("other",pid=456,fd=7))'; fi
    }
    if (preview_config) >"$box/busy" 2>&1; then exit 1; fi
    grep -q '端口 7412 被其他服务占用' "$box/busy"
    [[ ! -s $events && ! -e $STATE_DIR/config.pending-apply ]]
    cmp "$box/settings" "$STATE_DIR/settings.json"
)
echo 'PASS 轻量配置预览提前发现已占用的独立端口'
for fault in restart listener firewall; do
    : >"$events"
    rm -f "$box/fault" "$box/applied"
    trap - ERR
    set +e
    (set -e; edit 0 0 192.0.2.44) >"$box/failure" 2>&1
    rc=$?
    set -e
    trap 'echo "FAIL light-xray line $LINENO" >&2' ERR
    [[ $rc != 0 && -e $box/fault && ! -e $STATE_DIR/config.pending-apply ]]
    grep -q '已恢复修改前的配置' "$box/failure"
    [[ $(grep -c '^restart$' "$events") == 2 ]]
    diff -qr "$box/before" "$CONF" >/dev/null
    cmp "$box/settings" "$STATE_DIR/settings.json"
    [[ $(<"$box/published-ports") == $'443/tcp\n7413/tcp\n7412/tcp' ]]
done
fault=''
edit 0 0 192.0.2.44 >"$box/disable" 2>&1
[[ $(<"$box/published-ports") == 443/tcp ]]
(export_clients 1 0 0) >"$box/single"
[[ $(grep -c '^vless://' "$box/single") == 1 ]]
echo 'PASS 轻量编辑遇重启、监听或防火墙失败自动还原，停用可选入口只导出 443'

# 反向切换时不能从旧 settings 推断新计划应跳过网站。
(
    defaults
    DOMAIN=site.example ID=sample SID=aa PRIV=$(printf 'A%.0s' {1..43}) P_TLS=0
    STAGE=$WORK/full
    render_all
    systemctl() { [[ $* == 'is-active --quiet xray' ]]; }
    declare -A plan=()
    build_plan plan
    [[ -s $STAGE/site.conf && -s $STAGE/config/02_reality_xhttp_443.json && -s $STAGE/config/03_tls_xhttp_443.json ]]
    [[ ${plan[@nginx]} == start && ${plan[@xray]} == restart ]]
    jq -e '.inbounds[0].settings.fallbacks[0].dest=="127.0.0.1:18081"' "$STAGE/config/01_reality_vision_443.json" >/dev/null
)

# 持续故障下，原配置应已恢复，仍需重启的动作不得被当作完成。
fault=persistent
trap - ERR
set +e
(set -e; edit 7413 0 192.0.2.44) >"$box/recovery" 2>&1
rc=$?
set -e
trap 'echo "FAIL light-xray line $LINENO" >&2' ERR
[[ $rc != 0 && ! -e $CONF/04_reality_vision_standalone.json ]]
grep -q '自动恢复未完成' "$box/recovery"
grep -q 'restart keep existing' "$STATE_DIR/config.pending-apply"
echo 'PASS 模式切换以新候选为准，服务持续异常保留补应用记录'
