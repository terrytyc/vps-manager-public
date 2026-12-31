#!/usr/bin/env bash
# 测试实际菜单处理器、计划引擎和配置渲染，所有服务写入、通知和备份均使用替身。
# shellcheck disable=SC2034
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d /tmp/ui-links.XXXXXXXX)
trap 'rm -rf -- "$box"' EXIT
python3 -B build.py -o "$box/candidate" >/dev/null
# shellcheck source=/dev/null
source <(sed '/^SELF=/d; /^main "\$@"$/d' "$box/candidate")
WORK=$box STATE_DIR=$box/state CONF=$box/config UNIT=$box/unit ROTATE=$box/rotate
WEB_DIR=$box/www SITE=$box/site.conf BARK_SITE=$box/bark.conf NG_MAIN=$box/nginx.conf
AGH_CONF=$box/agh.yaml AGH_BIN=$box/agh XRAY=$box/xray CERT_DIR=$box/cert
mkdir "$STATE_DIR" "$CONF" "$WEB_DIR" "$CERT_DIR"
events=$box/events
event() { echo "$*" >>"$events"; }
lock_manager() { event lock; }
cb_before() { event "backup $*"; }
xm_install() { [[ $2 == "$STATE_DIR/notify.json" ]]; install -m "$3" "$1" "$2"; }
firewall_sync() { :; }
stack_flags() { :; }
service_paused() { return 1; }
bark_managed() { :; }
bark_running() { :; }
notify_push() { event "mock ${bn_token:-}"; }
initial_bark_token() { echo SampleDefault; }
notify_file=$STATE_DIR/notify.json
printf '{"enabled":true,"token":"SampleCustom"}\n' >"$notify_file"
stack_uninstall_apps 0 0 0 1 <<<REMOVE >"$box/log" 2>&1
jq -e '.enabled==false and .token=="SampleCustom"' "$notify_file" >/dev/null
guard_notify <<<'{"title":"test","body":"test"}'
[[ $(tail -1 "$events") == 'mock SampleCustom' ]]
: >"$events"
stack_uninstall_apps 0 0 0 1 <<<REMOVE >"$box/log" 2>&1
[[ $(<"$events") == lock ]]
notify_action 2 <<<y >"$box/log" 2>&1
jq -e '.enabled and .token=="SampleCustom"' "$notify_file" >/dev/null
notify_action 4 <<<y >"$box/log" 2>&1
grep -q '安全通知' "$box/log"
stack_uninstall_apps 0 0 0 1 <<<REMOVE >"$box/log" 2>&1
jq -e '.enabled==false and .token==""' "$notify_file" >/dev/null
printf 'invalid\n' >"$notify_file"
if stack_uninstall_apps 0 0 0 1 <<<REMOVE >"$box/log" 2>&1; then exit 1; fi
[[ $(<"$notify_file") == invalid ]]
echo 'PASS 关闭定时通知保留安全通知设备，保持默认引用、重复关闭和异常配置不改写'

fixture_defaults() {
    defaults full 7413 7412 7411 /one /two/
    DOMAIN=panel.example ID=${fixture_id:-00000000-0000-4000-8000-000000000001} SID=aa
    PRIV=$(printf 'p%.0s' {1..43}) PUB=$(printf 'k%.0s' {1..43})
}
fixture_defaults
render_outbound >"$CONF/z_direct_outbound.json"
echo 'fixture' >"$CONF/01_reality_vision_443.json"
echo 'fixture' >"$SITE"
echo 'fixture' >"$UNIT"
echo 'fixture' >"$BARK_SITE"
stack_uninstall_apps 0 1 0 0 <<<'' >"$box/log" 2>&1
grep -q '系统更新后不会自动重启' "$box/log"
echo 'fixture' >"$WEB_DIR/index.html"
touch "$AGH_BIN" "$XRAY"; chmod 700 "$AGH_BIN" "$XRAY"
printf 'dns:\n  bind_hosts:\n    - 0.0.0.0\n  port: 53335\n' >"$AGH_CONF"
DNS_JSON='{"servers":["tcp+local://127.0.0.1:53335",{"address":"8.8.8.8","enabled":false}]}'
render_dns >"$CONF/11_dns.json"
systemctl() {
    case $1 in
        is-active) [[ ${!#} != nginx || ! -e $box/stopped ]] ;;
        stop) event "stop $2" ;;
        *) exit 92 ;;
    esac
}
agh_guard_unit() { :; }
service_pause_record() { :; }
component_agh_managed() { :; }
daily_disable() { event "disable $*"; }
agh_remove() { event remove; }
: >"$events"
agh_action service-2 <<<n >"$box/log" 2>&1
grep -q ForceIPv4 "$box/log"
stack_uninstall_apps 1 0 0 0 <<<n >"$box/log" 2>&1
grep -q ForceIPv4 "$box/log"
[[ ! -s $events ]]
agh_action service-2 <<<$'y\ny' >"$box/log" 2>&1
grep -q 'stop AdGuardHome' "$events"
stack_uninstall_apps 1 0 0 0 <<<$'y\nREMOVE' >"$box/log" 2>&1
grep -q '^remove$' "$events"
echo 'PASS 唯一通用 DNS 仅为本机时，停止和移除 AdGuard Home 都先提示代理影响，可取消'
DNS_JSON='{"servers":["8.8.8.8",{"address":"127.0.0.1","port":53335,"enabled":false}]}'
dns_agh_preflight planned </dev/null >"$box/log" 2>&1
[[ ! -s $box/log ]]
DNS_JSON='{"servers":["8.8.8.8",{"address":"tcp://[::1]:53335","domains":["geosite:example"]}],"disableFallbackIfMatch":true}'
if dns_agh_preflight planned <<<n >"$box/log" 2>&1; then exit 1; fi
grep -q '分流规则' "$box/log"
DNS_JSON=$(dns_default)
dns_agh_preflight planned </dev/null >"$box/log" 2>&1
grep -q '其他 DNS' "$box/log"
sed -i 's/53335/15353/' "$AGH_CONF"
DNS_JSON='{"servers":[{"address":"127.0.0.1","port":15353}]}'
if dns_agh_preflight planned <<<n >"$box/log" 2>&1; then exit 1; fi
grep -q 15353 "$box/log"
(
    agh_admin_data() { return 1; }
    if dns_agh_preflight planned <<<n >"$box/log" 2>&1; then exit 1; fi
    dns_agh_preflight planned <<<y >"$box/log" 2>&1
)
echo 'PASS 草稿按启用条目、分流回退、备用 DNS 和实际 AdGuard Home 端口判断'

(
    DNS_JSON='{"disableFallback":true,"servers":[{"address":"::1","port":5353},"https://dns.example/path?hidden=1",
        {"address":"tcp+local://127.0.0.1","port":15353},{"address":"https://[::1]:8443/dns","port":9953}]}'
    original_dns=$DNS_JSON
    dns_menu <<<$'5\n0' >"$box/log" 2>&1
    [[ $DNS_JSON == "$original_dns" ]]
    grep -q '全局关闭' "$box/log"
    grep -Fq '[::1]:5353' "$box/log"
    grep -Fq 'tcp+local://127.0.0.1:15353' "$box/log"
    grep -Fq 'https://[::1]:8443/…' "$box/log"
    grep -Fq 'https://dns.example/…' "$box/log"
    if grep -Eq 'hidden|9953' "$box/log"; then exit 1; fi
    DNS_JSON=$(dns_default)
    dns_menu <<<5 >"$box/log" 2>&1
    jq -e '.disableFallbackIfMatch and (has("disableFallback")|not)' <<<"$DNS_JSON" >/dev/null
)
echo 'PASS DNS 全局关闭时不改写局部回退，普通模式仍可切换，IPv6 端口与私有 URL 显示正确'

fixture_defaults
save_state "$STATE_DIR/settings.json"
(
    : >"$events"
    require_v2() { event read; load_config; }
    apply_changes() { lock_edit; event "$P_VIS $P_REAL $P_TLS"; }
    xray_config_ui <<<$'1\n2\n0\n2\n2\n0\n3\n2\n0\n0' >"$box/log" 2>&1
    [[ $(<"$events") == $'read\nlock\n0 7412 7411\nread\nread\nlock\n7413 0 7411\nread\nread\nlock\n7413 7412 0\nread' ]]
)
echo 'PASS 三个入口按当前菜单编号修改，每次显示只读一次，编辑沿用同一份配置'
(
    WEB_DIR=$box/pages
    mkdir "$WEB_DIR"
    echo page >"$box/page"
    : >"$events"
    xm_install() { install -m "$3" "$1" "$2"; }
    cb_before() { event "backup $*"; echo changed >"$box/page"; }
    web_menu <<<"$box/page"$'\ny' >"$box/log" 2>&1
    [[ $(<"$events") == $'lock\nbackup edit nginx' && $(<"$WEB_DIR/index.html") == page ]]
    : >"$events"
    web_menu <<<"$WEB_DIR/index.html" >"$box/log" 2>&1
    [[ ! -s $events ]]
    cb_before() { echo newer >"$WEB_DIR/index.html"; }
    if (web_menu <<<"$box/page"$'\ny') >"$box/log" 2>&1; then exit 1; fi
    [[ $(<"$WEB_DIR/index.html") == newer ]]
    grep -q '首页已变化' "$box/log"
    : >"$events"
    ln -sf "$box/page" "$WEB_DIR/index.html"
    if (web_menu <<<"$box/page"$'\ny') >"$box/log" 2>&1; then exit 1; fi
    [[ ! -s $events && -L $WEB_DIR/index.html ]]
)
echo 'PASS 首页按确认时的快照发布，内容相同跳过，目标发生变化或为软链接时停止'
render_dns >"$CONF/11_dns.json"
P_VIS=7778
config_policy=自定义参数 has_saved=1 has_jobs=1 with_jobs=0 with_fw=0 with_tuning=0
ownership=managed
available=(0 1 1 1 1 1) plan_want=(0 1 1 1 1 1) replace=(0 0 0 0 0 0)
programs=('' Xray Nginx acme.sh AGH Bark)
cert_setup_incomplete() { return 1; }
render_all() {
    event render
    cp -r "$CONF" "$SITE" "$STAGE/"
    render_dns >"$STAGE/config/11_dns.json"
    save_state "$STAGE/settings.json"
}
prepare_web() { :; }
ss() { :; }
xray_check() { :; }
# 记录每次候选的计算次数，提交时应直接使用预览给出的动作。
eval "$(declare -f build_plan | sed '1s/^build_plan /real_build_plan /')"
build_plan() { event plan; real_build_plan "$@"; }
commit_config() {
    if [[ -z ${actions[@xray]:-} ]]; then build_plan actions; fi
    [[ ! -e $STAGE/.plan.json && ! -e $STAGE/.plan.rows ]]
    event "commit ${actions[@nginx]}"
}
reinstall_preview() { event --preview; }
reinstall_apply() { if ((RI_TRACK_CONFIG)); then event --locked-defer-xray; else event --locked; fi; }
cb_before_setup() { event backup; }
begin_edit
(
    plan_want[4]=0
    DNS_JSON='{"disableFallback":true,"servers":[{"address":"tcp+local://127.0.0.1","port":15353}]}'
    # shellcheck disable=SC2317
    uninstall_menu() { [[ $1 == --preview ]]; }
    : >"$events"
    install_review <<<n >"$box/log" 2>&1
    grep -Fq 'tcp+local://127.0.0.1:15353' "$box/log"
    grep -q '开启 → 全局关闭' "$box/log"
    grep -q '全部依赖本机 AdGuard Home' "$box/log"
    [[ $(<"$events") == $'render\nplan' && ${finished:-} == 0 ]]
)
echo 'PASS 自选安装同时编辑 DNS 并移除 AdGuard Home 时按新配置预警，返回不执行变更'
(
    yesno() { echo 'v1 0 restart keep none' >"$STATE_DIR/config.pending-apply"; }
    : >"$events"
    set +e
    (set -e; install_review) >"$box/log" 2>&1
    code=$?
    set -e
    [[ $code == 1 && $(<"$events") == $'render\nplan\nlock' ]]
    grep -q '编辑期间配置已变化' "$box/log"
    rm "$STATE_DIR/config.pending-apply"
)
echo 'PASS 预览后新增待应用记录时在锁内中止，不重复计算计划或写入配置'
(
    touch "$box/stopped"
    yesno() { rm "$box/stopped"; }
    : >"$events"
    set +e
    (set -e; install_review) >"$box/log" 2>&1
    code=$?
    set -e
    [[ $code == 1 && $(<"$events") == $'render\nplan\nlock' ]]
    grep -q 'Nginx 启动' "$box/log"
    grep -q 'nginx 运行状态已变化' "$box/log"
)
echo 'PASS 自选安装确认前 Nginx 已启动，锁内拒绝复用旧计划'
yesno() { return 0; }
replace[1]=1
: >"$events"
install_review <<<REINSTALL >"$box/log" 2>&1
[[ $(<"$events") == $'render\nplan\n--preview\nlock\nbackup\n--locked\ncommit keep' ]]
echo 'PASS 自选安装只生成一次计划，覆盖安装复用已确认的候选'
(
    DNS_JSON='{"servers":["8.8.8.8"]}'
    : >"$events"
    install_review <<<REINSTALL >"$box/log" 2>&1
    [[ $(<"$events") == $'render\nplan\n--preview\nlock\nbackup\n--locked-defer-xray\ncommit keep' ]]
)
echo 'PASS 配置分片变化与核心覆盖同时进行时继续合并重启'
has_saved=0 INITIAL_READY=1 available=(0 0 0 0 0 0) replace=(0 0 0 0 0 0) plan_want=(0 1 1 1 0 0)
stack_pin() { :; }
bootstrap() { event bootstrap; }
ensure_service_account() { :; }
stage_services() { :; }
ensure_log_links() { :; }
job_rotation() { :; }
issue_cert() { :; }
cert_ready() { :; }
: >"$events"
install_review >"$box/log" 2>&1
[[ $(<"$events") == $'lock\nbackup\nbootstrap\nrender\nplan\ncommit keep' ]]
echo 'PASS 缺少程序的新机仍可确认后准备依赖并首次生成候选'

# systemd 启动的部署任务忽略 SIGPIPE。让后续键延迟到达，模拟先读到可写项。
(
    mkdir -p "$box/root/etc/sysctl.d"
    printf 'preserve\n' >"$box/root/etc/sysctl.d/99-xray.conf"
    tuning_root() { printf '%s/\n' "$box/root"; }
    tuning_render() {
        trap '' PIPE
        printf 'fs.nr_open = 1048576\n'
        sleep 0.08
        printf 'net.core.somaxconn = 4096\n'
    }
    tuning_can_write() { echo "$2" >>"$box/key-check"; }
    tuning_snapshot() { sleep 0.15; echo '2048 2'; }
    tuning_prompt auto >"$box/tune-log" 2>&1
    grep -q '保留已有调优设置' "$box/tune-log"
    if grep -Eq 'Broken pipe|write error|管道断开' "$box/tune-log"; then exit 1; fi
    [[ $(<"$box/key-check") == fs.nr_open && $(<"$box/root/etc/sysctl.d/99-xray.conf") == preserve ]]
)
echo 'PASS 重装保留调优值，读完整个键列表，只探测至首个可写项'
