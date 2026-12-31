#!/usr/bin/env bash
# 真实脚本的部署入口，临时目录模拟文件和变更日志。无外部连接或服务操作。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL light-install line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/etc/|$box/etc/|g;s|/root/|$box/root/|g;s|/var/lib/|$box/lib/|g;s|/var/log/|$box/log/|g" \
    -e "s|/usr/local/bin/xray|$box/xray|g;s|/run/lock|$box/lock|g" "$1")
WORK=$box/work events=$box/events
mkdir -p "$WORK" "$STATE_DIR" "$box/root" "${AGH_CONF%/*}"
touch "$events"
has_saved=0 config_policy=未选择
event() { echo "$*" >>"$events"; }
unexpected() { event unexpected; exit 91; }
openssl genpkey -algorithm X25519 -outform DER -out "$box/key"
cat >"$XRAY" <<'MOCK'
#!/bin/bash
[[ $1 == x25519 ]] || exit 91
printf 'PrivateKey: '
tail -c 32 "${0%/*}/key" | base64 | tr -d '=\n' | tr '/+' '_-'
MOCK
chmod 700 "$XRAY"
for ip in 127.0.0.1 ::1 0.0.0.0 224.0.0.1 'foo' '198.51.100.8:443'; do
    if light_endpoint ip "$ip" 2>/dev/null; then exit 1; fi
done
light_endpoint ip 2001:db8::1
for input in '{"mode":"light","domain":"test.example"}' '{"mode":"auto","domain":"test.example"}' \
        '{"mode":"light","reality_target":"https://a.example"}' \
        '{"mode":"light","server_ip":"192.0.2.9","reality_target":"a.example","tls_port":7411}' \
        '{"mode":"light","adguard_home":1,"reality_targets":["bad.example"]}'; do
    printf '%s\n' "$input" >"$INITIAL_FILE"
    if (initial_read "$INITIAL_FILE") >"$box/out" 2>&1; then exit 1; fi
done
cp vps-install.light.example.json "$INITIAL_FILE"
chmod 600 "$INITIAL_FILE"
defaults
if initial_read "$INITIAL_FILE" full 2>/dev/null; then exit 1; fi
initial_read "$INITIAL_FILE" light
[[ $SERVER_IP == 203.0.113.10 && $DOMAIN == authorized.example.org && $P_VIS == 0 && $P_REAL -ge 20000 && $P_REAL -lt 32000 && $P_TLS == 0 ]]
[[ $DNS_JSON == "$(light_dns)" && $LIGHT_AGH == 0 && $PRIV == r && $MODE == light ]]
light_target_ui <<<2 >"$box/out"
[[ $DOMAIN == other.example.org ]]
light_editor <<<$'1\n192.0.2.5\n0' >"$box/out"
[[ $SERVER_IP == 203.0.113.10 ]]
agh_template >"$AGH_CONF"
light_agh_check
[[ $(agh_admin_data endpoint) == '127.0.0.1 53335' ]]
MODE=full agh_template >"$box/full"
if light_agh_check "$box/full" 2>/dev/null; then exit 1; fi
light_agh_convert "$box/full" >"$AGH_CONF"
light_agh_check
[[ $(agh_admin_data endpoint) == '127.0.0.1 53335' ]]
(
    STATE_DIR=$box/menu-state AGH_BIN=$XRAY
    mkdir "$STATE_DIR"
    ui_run() { echo "$*" >>"$box/menu-actions"; }
    service_autostart_enabled() { return 1; }
    service_display_state() { echo paused; }
    agh_show_version() { :; }
    printf '%s\n' '{"version":2,"MODE":"light","DOMAIN":"dns.example"}' >"$STATE_DIR/settings.json"
    agh_settings_ui <<<$'5\n4\n0' >"$box/out" 2>&1
    [[ $(<"$box/menu-actions") == 'agh_settings_edit 4' && $(<"$box/out") != *'5  加密与证书'* ]]
    agh_admin_show 1 >"$box/out" 2>&1
    grep -q '请通过 SSH 隧道登录' "$box/out"
    printf '%s\n' '{"version":2,"MODE":"full","DOMAIN":"dns.example"}' >"$STATE_DIR/settings.json"
    AGH_CONF=$box/full
    agh_settings_ui <<<$'5\n0' >"$box/out" 2>&1
    [[ $(<"$box/menu-actions") == $'agh_settings_edit 4\nagh_settings_edit 5' && $(<"$box/out") == *'5  加密与证书'* ]]
    agh_admin_show 1 >"$box/out" 2>&1
    grep -q '请通过 HTTPS 或 SSH 隧道登录' "$box/out"
)
echo 'PASS 轻量模式隐藏并拦截加密与证书入口，登录提示和完整模式各自匹配'
rm "$AGH_CONF"
echo 'PASS 轻量初装文件、候选目标、编辑撤销、地址校验和本机 AdGuard Home 模板及转换'

# 替换目标检查，不将初装或测试地址带到网络。
light_endpoint() {
    case $1 in
        check) [[ $3 == authorized.example.org || $3 == other.example.org ]] || unexpected; event target ;;
        detect) echo 198.51.100.8 ;;
        ip) [[ -n $2 ]] ;;
        *) unexpected ;;
    esac
}
stack_plan_exists() { return 1; }
install_candidate_check() { :; }
bark_exists() { return 1; }
begin_edit() { :; }
lock_edit() { event lock; }
cb_before_setup() { event "before $*"; }
stack_pin() { :; }
stack_pin_script() { :; }
bootstrap() { event "bootstrap $MODE"; }
ensure_service_account() { :; }
render_all() { validate_settings; save_state "$STAGE/settings.json"; }
stage_services() { :; }
commit_config() {
    cp "$STAGE/settings.json" "$STATE_DIR/settings.json"
    mkdir -p "$CONF"
    echo '{}' >"$CONF/01_reality_vision_443.json"
    event "commit $MODE"
}
ensure_log_links() { :; }
firewall_sync() { event "ufw $*"; }
config_apply_finish() { :; }
daily_ensure() { event "jobs $*"; }
daily_init_disabled() { event disabled; }
job_rotation() { :; }
guard_setup() { event guard; }
guard_present() { return 1; }
tuning_prompt() { event tune; }
health() { event health; }
finish_redeployment() { :; }
agh_install() { unexpected; }
bark_install() { unexpected; }
prepare_web() { unexpected; }
stage_bark() { unexpected; }
issue_cert() { unexpected; }
(
    # 无人值守初装与已写入 settings.json 的初装重试都要在备份和提交前检查。
    STATE_DIR=$box/dns-state CONF=$box/dns-conf INITIAL_FILE=$box/dns-profile events=$box/dns-events
    mkdir "$STATE_DIR"
    for draft in '{"servers":["tcp+local://localhost:53335",{"address":"192.0.2.1","enabled":false}]}' \
        '{"servers":["192.0.2.1",{"address":"127.0.0.1","port":53335,"domains":["full:internal.example"]}],"disableFallbackIfMatch":true}'; do
        printf '{"mode":"light","server_ip":"192.0.2.5","reality_target":"authorized.example.org","xray_dns":%s}\n' "$draft" >"$INITIAL_FILE"
        initial_read "$INITIAL_FILE" light
        if light_apply deploy apps-only >"$box/out" 2>&1; then exit 1; fi
        [[ $(<"$box/out") == *'启用 adguard_home'* && ! -s $events ]]
        save_state "$STATE_DIR/settings.json"
    done
    DNS_JSON=$(dns_default)
    light_apply deploy apps-only >"$box/out" 2>&1
    grep -qx 'commit light' "$events"
    grep -q '备用 DNS' "$box/out"
)
echo 'PASS 无人值守轻量初装和重试拒绝依赖未安装的本机 DNS，有可用回退时仅提示'
stack_wizard <<<$'2\n2\n\n2\n0' >"$box/out"
[[ ! -s $events && ! -e $STATE_DIR/settings.json ]]
stack_wizard <<<$'2\n1\n\n3\n4\n5\n6\n9\ny' >"$box/out"
[[ $(<"$events") == $'target\nlock\nbefore xray system\nbootstrap light\ncommit light\nufw existing\ndisabled\nhealth' ]]
light_installed
read_state "$STATE_DIR/settings.json"
identity="$ID $SID $PRIV $PUB"
[[ $SERVER_IP == 203.0.113.10 && $DOMAIN == authorized.example.org ]]
: >"$events"
rm "$INITIAL_FILE"
defaults
stack_apply deploy >"$box/out"
[[ $(<"$events") == $'target\nbefore xray system\nbootstrap light\nufw full initial\ncommit light\nufw full\njobs 03:15 light\nguard\nhealth' ]]
read_state "$STATE_DIR/settings.json"
[[ "$ID $SID $PRIV $PUB" == "$identity" && ! -e $STATE_DIR/notify.json ]]
echo 'PASS 轻量安装向导取消、选择性启用系统项和非交互重装，保留身份且不创建网站或通知'

(
    # 已有 AGH 从菜单临时停用。重装必须按本轮 DNS 草稿核对，不能擅自启动。
    cp -r "$STATE_DIR" "$box/paused"
    STATE_DIR=$box/paused AGH_BIN=$box/agh-paused AGH_CONF=$box/paused.yaml AGH_UNIT=$box/paused.unit
    touch "$AGH_BIN" "$AGH_UNIT" "$STATE_DIR/AdGuardHome.stopped"
    chmod 755 "$AGH_BIN"
    agh_template >"$AGH_CONF"
    has_saved=1
    service_paused() { [[ $1 == AdGuardHome && -e $STATE_DIR/AdGuardHome.stopped ]]; }
    agh_check_as_user() { event offline; }
    systemctl() { unexpected; }
    for DNS_JSON in "$(light_dns)" "$(dns_default)"; do
        : >"$events"
        light_plan components <<<$'9\ny' >"$box/out" 2>&1
        grep -q '保持临时停止' "$box/out"
        grep -qx offline "$events"
        grep -qx 'commit light' "$events"
        [[ -f $STATE_DIR/AdGuardHome.stopped ]]
        if [[ $DNS_JSON == "$(dns_default)" ]]; then grep -q '备用 DNS' "$box/out"; fi
    done
    for DNS_JSON in '{"servers":["tcp+local://127.0.0.1:53335"]}' \
        '{"servers":["1.1.1.1",{"address":"127.0.0.1","port":53335,"domains":["full:internal.example"]}],"disableFallbackIfMatch":true}'; do
        : >"$events"
        light_plan components <<<$'9\n0' >"$box/out" 2>&1
        grep -q '依赖已临时停止' "$box/out"
        [[ $(<"$events") == target ]]
    done
    # 预览时服务尚在运行，确认后才暂停，也不能越过锁内核对。
    rm "$STATE_DIR/AdGuardHome.stopped"
    lock_edit() { event lock; touch "$STATE_DIR/AdGuardHome.stopped"; }
    : >"$events"
    if (light_plan components <<<$'9\ny') >"$box/out" 2>&1; then exit 1; fi
    grep -q '依赖已临时停止' "$box/out"
    [[ $(<"$events") == $'target\nlock' && -f $STATE_DIR/AdGuardHome.stopped ]]
)
echo 'PASS 轻量重装保留已暂停的 AGH，必要 DNS 依赖在预览和锁内均阻止安装'

cb_capture() { event backup; echo preview-backup; }
prepare_web() { event web; }
issue_cert() { event cert; }
cert_ready() { return 0; }
systemctl() { return 1; }
uninstall_menu() { event "remove $1"; }
: >"$events"
mode_switch <<<n >"$box/out"
[[ ! -s $events ]]
mode_switch <<<$'y\nsite.example\nn\nn\nSWITCH' >"$box/out" 2>&1
read_state "$STATE_DIR/settings.json"
[[ $MODE == full && $DOMAIN == site.example && "$ID $SID $PRIV $PUB" == "$identity" ]]
[[ $(<"$events") == $'lock\nbackup\nbootstrap full\nweb\ncommit full\nufw existing\ncert\nufw existing\njobs 03:15 cert\nhealth' ]]
jq -e '.enabled==false and .use_default==false' "$STATE_DIR/notify.json" >/dev/null
P_TLS=7411
save_state "$STATE_DIR/settings.json"
: >"$events"
mode_switch <<<$'y\n\nother.example.org\nSWITCH' >"$box/out" 2>&1
read_state "$STATE_DIR/settings.json"
[[ $MODE == light && $DOMAIN == other.example.org && $SERVER_IP == 198.51.100.8 && $LAST_P_TLS == 7411 && $P_TLS == 0 ]]
[[ "$ID $SID $PRIV $PUB" == "$identity" ]]
[[ $(<"$events") == $'remove --switch-preview\ntarget\nlock\nbackup\nremove --switch-locked\ncommit light\nufw existing\nhealth' ]]
echo 'PASS 模式切换取消、切换前备份、先同步已启用 UFW 再签发、降级保留身份和可恢复的端口'

# 无额外开关标记的旧轻量配置可恢复原端口。已被占用时仅保留历史值。
cp "$STATE_DIR/settings.json" "$box/old-light"
jq -e 'has("TLS_WAS_DISABLED")|not' "$box/old-light" >/dev/null
P_REAL=7411
save_state "$STATE_DIR/settings.json"
(
    # 升级时可单独补 Bark，保留已有防火墙策略，不隐式启用整机安装。
    install_bark_ready() { :; }
    stage_bark() { event stage-bark; }
    bark_install() { event bark; }
    : >"$events"
    mode_switch <<<$'y\nsite.example\nn\ny\nSWITCH' >"$box/out" 2>&1
    [[ $(<"$events") == $'lock\nbackup\nbootstrap full\nweb\nstage-bark\ncommit full\nufw existing\ncert\nufw existing\nbark\nufw existing\njobs 03:15 cert\nhealth' ]]
)
read_state "$STATE_DIR/settings.json"
[[ $MODE == full && $P_REAL == 7411 && $P_TLS == 0 && $LAST_P_TLS == 7411 ]]
cp "$box/old-light" "$STATE_DIR/settings.json"
mode_switch <<<$'y\nsite.example\nn\nn\nSWITCH' >"$box/out" 2>&1
read_state "$STATE_DIR/settings.json"
[[ $MODE == full && $P_TLS == 7411 && -z $LAST_P_TLS ]]
LAST_P_TLS=$P_TLS P_TLS=0

# 模拟受管 DNS 使用自定义端口。阻断发生在加锁、备份、停止服务及写入之前。
AGH_BIN=$box/agh AGH_UNIT=$box/agh.service
AGH_USER=$(id -un) AGH_GROUP=$(id -gn)
component_agh_managed() { :; }
agh_guard_unit() { :; }
agh_config_safe() { :; }
agh_check_as_user() { :; }
agh_cert_access_ready() { return 1; }
touch "$AGH_UNIT"
# 转换器只得到模拟网卡。即使外部 DNS 使用相同端口，也不能按通配监听直接判为本机。
mkdir "$box/bin"
cat >"$box/bin/ip" <<'MOCK'
#!/bin/bash
[[ $* == '-j address show' ]] || exit 91
echo probe >>"${0%/*}/calls"
echo '[{"addr_info":[{"local":"192.0.2.9"},{"local":"2001:db8::99"}]}]'
MOCK
chmod 700 "$box/bin/ip"
PATH="$box/bin:$PATH"
reject_dns_switch() {
    cp "$AGH_CONF" "$box/original-agh"
    save_state "$STATE_DIR/settings.json"
    cp "$STATE_DIR/settings.json" "$box/before-switch"
    : >"$events"
    if mode_switch <<<$'y\n\nother.example.org\nSWITCH' >"$box/out" 2>&1; then exit 1; fi
    [[ $(<"$events") == $'remove --switch-preview\ntarget' ]]
    grep -q "端口 $1）.*2 → 3 → 5.*53335" "$box/out"
    cmp "$box/original-agh" "$AGH_CONF"
    cmp "$box/before-switch" "$STATE_DIR/settings.json"
}
sed 's/^  port: 53335$/  port: 5353/' "$box/full" >"$AGH_CONF"
[[ $(agh_admin_data endpoint) == '127.0.0.1 5353' ]]
DNS_JSON='{"servers":["tcp+local://127.0.0.1:5353"],"disableCache":true}'
reject_dns_switch 5353
rule='{"servers":["1.1.1.1",{"address":"127.0.0.1","port":5353,"domains":["example.com"]}]}'
if light_agh_convert "$AGH_CONF" "$rule" >"$box/out" 2>&1; then exit 1; fi
grep -q '原监听' "$box/out"
light_agh_convert "$AGH_CONF" '{"servers":["1.1.1.1",{"address":"127.0.0.1","port":5353,"enabled":false}]}' >"$box/disabled"
sed 's/^  port: 53335$/  port: 53/' "$box/full" >"$box/port53"
if light_agh_convert "$box/port53" '{"servers":["127.0.0.1"]}' >"$box/out" 2>&1; then exit 1; fi
grep -q '原监听.*端口 53）' "$box/out"
sed 's/^    - 0\.0\.0\.0$/    - ::1/' "$box/full" >"$box/loopback6"
if light_agh_convert "$box/loopback6" '{"servers":["tcp://[::1]:53335"]}' >"$box/out" 2>&1; then exit 1; fi
grep -q '原监听' "$box/out"
light_agh_convert "$box/full" "$(dns_default)" >"$box/default-agh"
light_agh_check "$box/default-agh"

# 非回环地址在降级后也失效。包含 IPv4 和 IPv6 的网卡快照每次预检只读一次。
cp "$box/full" "$AGH_CONF"
DNS_JSON='{"servers":["tcp+local://192.0.2.9:53335"]}'
reject_dns_switch 53335
sed 's/^    - 0\.0\.0\.0$/    - "::"/' "$box/full" >"$box/any6"
if light_agh_convert "$box/any6" '{"servers":["udp://[2001:db8::99]:53335"]}' >"$box/out" 2>&1; then exit 1; fi
grep -q '原监听' "$box/out"
[[ $(wc -l <"$box/bin/calls") == 2 ]]

# 即使未启用普通 DNS，也要核对旧 HTTPS 端口。未设置 TLS 名称时取切换前域名。
sed -e 's/__MANAGED_DOMAIN__/dns.example/' -e 's/serve_plain_dns: true/serve_plain_dns: false/' \
    -e 's/port_dns_over_tls: 0/port_dns_over_tls: 853/' -e 's/port_dns_over_quic: 0/port_dns_over_quic: 853/' \
    "$box/full" >"$AGH_CONF"
DNS_JSON='{"servers":["https+local://DNS.example.:1029/dns-query"]}'
reject_dns_switch 1029
for old in 'https://192.0.2.9:1029/dns-query' 'quic+local://dns.example' 'tls://127.0.0.1:853'; do
    if light_agh_convert "$AGH_CONF" "{\"servers\":[\"$old\"]}" >"$box/out" 2>&1; then exit 1; fi
    grep -q '原监听' "$box/out"
done
light_agh_convert "$AGH_CONF" '{"servers":["tls://external.example:853","tcp://192.0.2.9:53335"]}' >"$box/other"
# 站点和 AGH 可各有一个域名。即使 TLS 域名已设置也要检查旧站点，普通 DNS 同样检查。
sed -e 's/__MANAGED_DOMAIN__/dns.example/' -e 's/port: 53335$/port: 5353/' "$box/full" >"$box/dual-names"
for old in 'https+local://SITE.EXAMPLE.:01029/dns-query' 'tcp+local://site.example:5353' \
           'tcp+local://DNS.EXAMPLE.:5353' 'tcp://[::ffff:127.0.0.1]:05353'; do
    if light_agh_convert "$box/dual-names" "{\"servers\":[\"$old\"]}" site.example >"$box/out" 2>&1; then exit 1; fi
    grep -q '原监听' "$box/out"
done
light_agh_convert "$box/dual-names" '{"servers":["https://site.example/dns-query","tcp://dns.example:53"]}' site.example >"$box/other"
sed 's/__MANAGED_DOMAIN__/""/' "$box/full" >"$AGH_CONF"
DNS_JSON='{"servers":["1.1.1.1",{"address":"https://site.example:1029/dns-query","domains":["example.com"]}]}'
reject_dns_switch 1029
echo 'PASS 降级前识别本机网卡、旧域名及加密 DNS 依赖，未修改配置或服务'

(
    # 在真实切换确认和加锁之间改变模拟网卡、AGH 源文件或服务状态。
    cp "$AGH_CONF" "$box/switch-agh"
    cp "$box/bin/ip" "$box/ip.saved"
    systemctl() {
        [[ $* == 'is-active --quiet AdGuardHome' ]] || unexpected
        [[ $case_name != shared && ! -f $box/agh-stopped ]]
    }
    lock_edit() {
        event lock
        case $case_name in
            addr) sed -i 's/192.0.2.9/192.0.2.8/' "$box/bin/ip" ;;
            config) echo '# changed' >>"$AGH_CONF" ;;
            stop|rule|mapped|padded) touch "$box/agh-stopped" ;;
        esac
    }
    cb_capture() {
        event backup
        if [[ $case_name == late ]]; then touch "$box/agh-stopped"; fi
        if [[ $case_name == site ]]; then touch "$box/site-changed"; fi
        echo preview-backup
    }
    uninstall_menu() {
        event "remove $1"
        [[ ! -f $box/site-changed ]]
    }
    for case_name in addr config stop mapped padded rule site late; do
        cp "$box/ip.saved" "$box/bin/ip"
        cp "$box/switch-agh" "$AGH_CONF"
        rm -f "$box/agh-stopped" "$box/site-changed"
        DNS_JSON='{"servers":["tcp+local://127.0.0.1:53335"]}'
        expected=$'remove --switch-preview\ntarget\nlock'
        msg='该服务已停用'
        case $case_name in
            addr) DNS_JSON='{"servers":["tcp+local://192.0.2.8:53335"]}'; msg='原监听' ;;
            config) msg='配置已变更' ;;
            mapped) DNS_JSON='{"servers":["tcp+local://[::ffff:127.0.0.1]:53335"]}' ;;
            padded) DNS_JSON='{"servers":["tcp+local://127.0.0.1:053335"]}' ;;
            rule) DNS_JSON='{"servers":["1.1.1.1",{"address":"127.0.0.1","port":53335,"domains":["example.com"]}],"disableFallbackIfMatch":true}' ;;
            site|late)
                expected+=$'\nbackup\nremove --switch-preview'
                if [[ $case_name == site ]]; then msg='未转换 AdGuard Home'; fi ;;
        esac
        save_state "$STATE_DIR/settings.json"
        cp "$STATE_DIR/settings.json" "$box/before-switch"
        : >"$events"
        trap - ERR
        set +e
        (set -e; mode_switch <<<$'y\n\nother.example.org\nSWITCH') >"$box/out" 2>&1
        rc=$?
        set -e
        trap 'echo "FAIL light-install line $LINENO" >&2' ERR
        [[ $rc != 0 && $(<"$events") == "$expected" ]]
        grep -q "$msg" "$box/out"
        cmp "$box/before-switch" "$STATE_DIR/settings.json"
        if [[ $case_name == config ]]; then grep -qx '# changed' "$AGH_CONF"
        else cmp "$box/switch-agh" "$AGH_CONF"; fi
    done
    case_name=shared
    # 原来只监听 IPv4 的 AGH 处于停用状态，IPv6 回环的独立解析服务仍可使用。
    DNS_JSON='{"servers":["tcp://[::1]:53335"]}'
    save_state "$STATE_DIR/settings.json"
    : >"$events"
    mode_switch <<<$'y\n\nother.example.org\nSWITCH' >"$box/out" 2>&1
    light_installed
    if grep -q '备用 DNS' "$box/out" || grep -qx unexpected "$events"; then exit 1; fi
    [[ $(dns_agh_impact "$DNS_JSON" 53335 full) == only ]]
    cp "$box/switch-agh" "$AGH_CONF"
    DNS_JSON=$(dns_default)
    save_state "$STATE_DIR/settings.json"
    : >"$events"
    mode_switch <<<$'y\n\nother.example.org\nSWITCH' >"$box/out" 2>&1
    grep -q '备用 DNS' "$box/out"
    light_installed
    if grep -qx unexpected "$events"; then exit 1; fi
    cp "$box/switch-agh" "$AGH_CONF"
    cp "$box/before-switch" "$STATE_DIR/settings.json"
)
echo 'PASS 降级锁内复查网卡、配置和服务，备份期间停用也能拦截，有备用 DNS 时不启动已停用的服务'

(
    # 降级时旧站点还在磁盘，探针应使用候选目标和备用域名。
    cp "$STATE_DIR/settings.json" "$box/pre-switch-state"
    cp "$AGH_CONF" "$box/pre-switch-agh"
    DNS_JSON='{"servers":["tcp+local://127.0.0.1:53335"]}'
    save_state "$STATE_DIR/settings.json"
    systemctl() {
        case $* in
            'is-active --quiet AdGuardHome'|'start AdGuardHome'|'stop AdGuardHome') : ;;
            *) unexpected ;;
        esac
    }
    agh_health() {
        [[ $1 == light ]] || unexpected
        echo "$DOMAIN" >>"$box/switch-probes"
        if [[ $DOMAIN == other.example.org ]]; then return 2; fi
        [[ $DOMAIN == example.com ]]
    }
    mode_switch <<<$'y\n\nother.example.org\nSWITCH' >"$box/out" 2>&1
    [[ $(<"$box/switch-probes") == $'other.example.org\nexample.com' ]]
    light_installed
    cp "$box/pre-switch-agh" "$AGH_CONF"
    cp "$box/pre-switch-state" "$STATE_DIR/settings.json"
)
echo 'PASS 降级应用前只探测新目标，目标被过滤时改用备用域名'

: >"$box/bin/calls"
DNS_JSON=$(jq -c . <<'JSON'
{"servers":["1.1.1.1","https://external.example:1029/dns-query","https://site.example/dns-query",
            "https://8.8.8.8:1029/dns-query",{"address":"8.8.8.8","port":53335,"domains":["example.com"]},
            {"address":"https://site.example:1029/dns-query","enabled":false}]}
JSON
)
expected_dns=$DNS_JSON
save_state "$STATE_DIR/settings.json"
mode_switch <<<$'y\n\nother.example.org\nSWITCH' >"$box/out" 2>&1
[[ $(wc -l <"$box/bin/calls") == 2 ]]
read_state "$STATE_DIR/settings.json"
[[ $(agh_admin_data endpoint) == '127.0.0.1 53335' && $DNS_JSON == "$expected_dns" ]]
[[ $MODE == light && $P_TLS == 0 && $LAST_P_TLS == 7411 && $TLS_WAS_DISABLED == 1 ]]
save_state "$STATE_DIR/settings.json"
mode_switch <<<$'y\nsite.example\nn\nn\nSWITCH' >"$box/out" 2>&1
read_state "$STATE_DIR/settings.json"
[[ $MODE == full && $P_TLS == 0 && $LAST_P_TLS == 7411 && $DNS_JSON == "$expected_dns" ]]
jq -e 'has("TLS_WAS_DISABLED")|not' "$STATE_DIR/settings.json" >/dev/null
echo 'PASS 自定义 DNS 原监听依赖阻止降级，其他规则原样保留，完整往返保留 TLS 手动停用和冲突状态'

cp "$box/old-light" "$STATE_DIR/settings.json"
mkdir -p "${SITE%/*}"
echo original >"$SITE"
: >"$events"
trap - ERR
set +e
mode_switch <<<$'y\nsite.example\nn\nn\nSWITCH' >"$box/out" 2>&1
rc=$?
trap 'echo "FAIL light-install line $LINENO" >&2' ERR
set -e
[[ $rc != 0 && ! -s $events && $(<"$SITE") == original ]]
agh_wait_configured() { return 1; }
systemctl() { event "$1"; }
echo previous >"$AGH_CONF"
cp "$AGH_CONF" "$WORK/agh.before"
echo new >"$WORK/agh.local"
trap - ERR
set +e
(set -e; light_agh_commit "$STATE_DIR/settings.json") >"$box/out" 2>&1
rc=$?
trap 'echo "FAIL light-install line $LINENO" >&2' ERR
set -e
[[ $rc != 0 && $(<"$AGH_CONF") == previous && $(<"$events") == $'is-active\nstop\nstart\nstop\nstart' ]]
echo 'PASS 升级保护同名文件，降级时 DNS 健康检查失败恢复原配置与服务'
