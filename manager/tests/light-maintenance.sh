#!/usr/bin/env bash
# 使用发行脚本、临时配置和模拟服务。不会查询宿主机的服务或改动计划。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL light-maintenance line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/etc/cron|$box/cron|g;s|/root/config_xray.sh|$box/panel|g;s|/root/log|$box/log|g;s|/run/lock|$box/lock|g;s|/usr/sbin/reboot|$box/never|g" "$1")
WORK=$box/work STATE_DIR=$box/state CONF=$box/config SHARE=$box/share ROTATE=$box/rotate
CERT_DIR=$box/cert SITE=$box/site BARK_SITE=$box/bsite NG_MAIN=$box/nginx
AGH_BIN=$box/agh AGH_UNIT=$box/agh.service AGH_CONF=$box/agh.yaml
XRAY=$box/xray UNIT=$box/xray.service ACME=$box/acme
mkdir "$WORK" "$STATE_DIR" "$CONF" "$SHARE" "$box/cron.d" "$LOG_LINK_DIR" "$box/lock"
mkdir -p "$CERT_DIR/.acme"
echo '{"version":2,"MODE":"light","DOMAIN":"target.example","SERVER_IP":"192.0.2.8","P_VIS":"0","P_REAL":"7412","P_TLS":"0"}' >"$STATE_DIR/settings.json"
echo '{"agh":false,"bark":false}' >"$STATE_DIR/stack.json"
echo '{}' >"$CONF/01_reality_vision_443.json"
echo '20260501' >"$SHARE/geo_ver.txt"
touch "$UNIT" "$box/tab"
printf '#!/bin/sh\necho Xray 26.1\n' >"$XRAY"
chmod 755 "$XRAY"
echo sample >"$box/panel"
# 即便留有其他站点文件，也不应把它们纳入轻量巡检或推送。
echo unused >"$CERT_DIR/fullchain.crt"
echo unused >"$CERT_DIR/.acme/active"
touch "$SITE" "$BARK_SITE" "$ACME"
chmod 755 "$ACME"
unexpected() { echo "${FUNCNAME[1]} $*" >>"$box/unexpected"; return 1; }
nginx() { unexpected; }
nginx_check() { unexpected; }
cert_pending_services() { unexpected; }
cert_expiry_epoch() { unexpected; }
cert_ready() { unexpected; }
bark_exists() { unexpected; }
bark_backend_required() { unexpected; }
bark_brief_collect() { unexpected; }
bark_brief_render() { unexpected; }
notify_status() { unexpected; }
notify_read() { unexpected; }
notify_scheduled() { unexpected; }
notify_services() { unexpected; }
batch_bark() { unexpected; }
batch_acme() { unexpected; }
agh_cert_users() { unexpected; }
site_h3() { unexpected; }
tls_proxy_layout() { unexpected; }
xray_h3() { unexpected; }
os_submit_reboot() { unexpected; }
curl() { unexpected; }
crontab() {
    case $1 in -l) cat "$box/tab" ;; -) cat >"$box/tab" ;; *) unexpected "$@" ;; esac
}
systemctl() {
    case $* in
        'is-enabled xray'|'is-enabled cron'|'is-enabled AdGuardHome') echo enabled ;;
        'is-active --quiet cron'|'is-active --quiet AdGuardHome') : ;;
        'is-active --quiet xray') [[ $fixture_xray == active ]] ;;
        'is-active xray') echo "$fixture_xray"; [[ $fixture_xray == active ]] ;;
        'is-active cron'|'is-active crond'|'is-active AdGuardHome') echo active ;;
        'show -p FragmentPath --value xray') echo "$UNIT" ;;
        'show -p NeedDaemonReload --value xray') echo no ;;
        list-unit-files*) : ;;
        *) unexpected "$@" ;;
    esac
}
ss() {
    [[ $* == '-H -lntup' ]]
    printf 'tcp LISTEN 0 128 *:%s *:* users:(("xray",pid=1,fd=2))\n' 443 7412
}
ufw() { echo 'Status: active'; }
stack_fw_check() { :; }
guard_present() { return 1; }
service_paused() { return 1; }
job_rotation_status() { echo 正常; }
logrotate_check() { :; }
patrol_space() { patrol_mark 空间 0; }
ui_backup_brief() { echo 暂无; }
ui_row() { echo "$*"; }
ui_title() { echo "$*"; }
ui_color() { printf '%s' "$2"; }
log() { echo "$*"; }
require_v2() {
    MODE=light SERVER_IP=192.0.2.8 DOMAIN=target.example P_TLS=0 P_VIS=0 P_REAL=7412 DOMAIN_STRATEGY=ForceIPv4
}
xray_check() { :; }
xray_compare() { :; }
outbound_strategy() { echo ForceIPv4; }
health() { is_light && [[ $fixture_xray == active ]]; }
cb_before() { [[ $2 == system ]] || unexpected "$@"; }
cb_scheduled() { :; }
lock_manager() { :; }
logger() { :; }
notify_from_cron() { :; }
os_environment() { :; }
os_update_packages() { os_changes='包无变化'; os_kind=unchanged; }
audit_path() { :; }
issue() { unexpected "$@"; }
note() { unexpected "$@"; }
fixture_xray=active
daily_light_defaults true
[[ $DAILY_AGH == true && $DAILY_ACME$DAILY_BARK == falsefalse ]]
daily_ensure 03:15 light
daily_load
[[ $DAILY_OS$DAILY_XRAY$DAILY_GEO == truetruetrue && $DAILY_AGH$DAILY_ACME$DAILY_BARK == falsefalsefalse ]]
daily_verify show
cp "$box/tab" "$box/initial"
daily_ensure 01:23 light
cmp "$box/tab" "$box/initial"
(
    XRAY=$box/missing
    if daily_verify show >/dev/null; then exit 1; fi
    daily_verify light
    DAILY_AGH=true
    if LIGHT_AGH=0 daily_check_mode light >/dev/null; then exit 1; fi
    LIGHT_AGH=1 daily_check_mode light
)
for item in bark acme agh; do
    if (set_schedule 04:30 "$item") >/dev/null 2>&1; then exit 1; fi
    cmp "$box/tab" "$box/initial"
done
echo 'PASS 轻量默认维护仅开启已安装项目，保留已有计划，拒绝 ACME、Bark 和未安装的 AGH'

declare -A OVERVIEW=()
overview_prepare auto
[[ ${OVERVIEW[mode]} == light ]]
wait "$OVERVIEW_PID"
overview_prepare auto
[[ -z $OVERVIEW_PID && ${OVERVIEW[mode]} == light && ${OVERVIEW[server_ip]} == 192.0.2.8 ]]
[[ ${OVERVIEW[listeners]} == '2/2 已监听' && ${OVERVIEW[daily]} == 03:15 && ${OVERVIEW[agh_state]} == absent ]]
for cols in 44 80; do
    UI_COLS=$cols overview_render >"$box/view"
    grep -q '192.0.2.8' "$box/view"
    grep -q 'target.example' "$box/view"
    if grep -Eqi 'Nginx|Bark|acme|证书|AdGuard' "$box/view"; then exit 1; fi
done
[[ $(ui_entry_status '0 0 0' 1) == '1/1 已监听' ]]
[[ $(ui_entry_status '7413 7412 0' 1) == '2/3 待检查' ]]
echo 'PASS 轻量缓存首次加载、复用、宽窄界面、可选入口计数与服务器 IP 和目标区分'

(
    # 模拟系统权限和进程，仅真实核对模板、检查范围和计划。
    BASE=$box LOGDIR=$box/log
    render_all() { cp -R "$CONF" "$STAGE/config"; cp "$STATE_DIR/settings.json" "$STAGE/settings.json"; }
    stage_services() { cp "$UNIT" "$STAGE/unit"; cp "$ROTATE" "$STAGE/rotate"; }
    render_job_rotation >"$box/xray_manager_jobs"
    touch "$ROTATE"
    audit_geo() { :; }
    audit_history() { :; }
    host_audit() { [[ $1 == 0 && $2 == 1 ]]; }
    logrotate() { :; }
    tuning_audit() { :; }
    ufw_audit() { :; }
    id() { echo xray; }
    getent() { echo 'xray:x:1:1::/nonexistent:/usr/sbin/nologin'; }
    stat() {
        case ${!#} in
            "$CONF"/*) echo '640 root:xray' ;;
            "$CONF") echo '750 root:xray' ;;
            "$STATE_DIR") echo '700 root:root' ;;
            "$STATE_DIR/settings.json") echo '600 root:root' ;;
            *) command stat "$@" ;;
        esac
    }
    audit_install
) >"$box/audit"
grep -q '异常 0 项' "$box/audit"
patrol_run show >"$box/patrol"
[[ $PATROL_FAILED == 0 && $PATROL_CRITICAL == 0 ]]
panel_diagnose >"$box/diagnose"
[[ $(xm_service_report) == 'xray=active listen=ok' ]]
fixture_xray=inactive
patrol_run reboot >"$box/down" 2>/dev/null
[[ $PATROL_CRITICAL == 1 ]]
if xm_service_report >/dev/null; then exit 1; fi
fixture_xray=active
(
    batch_xray_files() { batch_add '核心无变化' 0 xray unchanged; }
    batch_run daily
)
grep -q '巡检 .*通过' "$STATE_DIR/daily.last"
UI_VIEW=1 job_status >"$box/jobs"
grep -q '巡检 .*通过' "$box/jobs"
if grep -Eqi 'Nginx|Bark|acme|证书' "$box/audit" "$box/patrol" "$box/diagnose" "$box/jobs" "$STATE_DIR/daily.last"; then exit 1; fi
DAILY_BARK=true
daily_json >"$STATE_DIR/daily.json"
daily_render 03:15 >"$box/tab"
if daily_verify show >/dev/null; then exit 1; fi
if daily_verify light >/dev/null; then exit 1; fi
if batch_run daily; then exit 1; fi
set_schedule 03:15 none >/dev/null
daily_ensure 01:00 light
daily_load
if [[ -s $box/tab ]] || daily_enabled; then exit 1; fi
echo 'PASS 轻量自检、巡检、诊断、定时维护与历史一致，停用和混入不支持项目均不执行更新'

(
    ui_page() { echo "$*"; }
    ui_options() { echo "$*"; }
    ui_warn() { :; }
    ui_run() { unexpected "$@"; }
    journalctl() { [[ $* == *'-u xray' ]] || unexpected "$@"; }
    LOGDIR=$box/log
    component_paths_ui
    updates_manual_ui <<< $'4\n5\n6\n0'
    system_ui <<< $'7\n6\n0\n0'
    daily_ui <<< 0
    service_action logs-1
) >"$box/options"
grep -q 'Xray 服务日志' "$box/options"
if grep -Eqi 'Nginx|Bark|acme|证书|AdGuard|通知设置' "$box/options"; then exit 1; fi
echo 'PASS 轻量系统菜单、路径、服务日志和手动更新仅展示适用项目'

(
    ui_page() { :; }
    ui_options() { echo "$*"; }
    ui_run() { echo "run $*"; }
    light_installed() { [[ $mode == light ]]; }
    for mode in light full; do
        system_ui <<< $'8\n0' >"$box/options"
        grep -q '5 防火墙' "$box/options"
        grep -Fxq '8 更新管理脚本' "$box/options"
        [[ $(grep '^run ' "$box/options") == 'run script_update menu' ]]
    done
    for option in --check-update --update-script; do
        cli_args_valid "$option"
        if cli_args_valid "$option" extra; then exit 1; fi
    done
    cli_args_valid --speed
)
echo 'PASS 完整和轻量模式均从 5 → 8 进入管理脚本更新，保留防火墙与独立网速命令'

cp "$XRAY" "$AGH_BIN"
touch "$AGH_UNIT"
echo '{"agh":true,"bark":false}' >"$STATE_DIR/stack.json"
echo local >"$AGH_CONF"
light_agh_check() { grep -qx local "$AGH_CONF"; }
agh_guard_unit() { :; }
agh_runtime_check() { :; }
agh_health() { [[ $DOMAIN == target.example ]]; }
daily_light_defaults
[[ $DAILY_AGH == true ]]
patrol_run reboot >/dev/null
[[ $PATROL_CRITICAL == 0 ]]
(
    STATE_DIR=$box/probe-state
    mkdir "$STATE_DIR"
    echo '{"version":2,"MODE":"light","DOMAIN":"target.example"}' >"$STATE_DIR/settings.json"
    agh_health() {
        [[ $1 == light ]] || unexpected
        echo "$DOMAIN" >>"$box/patrol-probes"
        if [[ $answer == fallback && $DOMAIN == example.com ]]; then return 0; fi
        if [[ $answer == silent ]]; then return 1; fi
        return 2
    }
    answer=fallback
    patrol_agh
    [[ $(<"$box/patrol-probes") == $'target.example\nexample.com' ]]
    answer=blocked
    if patrol_agh >/dev/null 2>&1; then exit 1; fi
    # geosite 不是域名。公网探针均被过滤时提示用户核对实际分流，完全无应答仍失败。
    echo '{"version":2,"MODE":"light","DOMAIN":"target.example","dns":{"servers":["1.1.1.1",{"address":"127.0.0.1","port":53335,"domains":["geosite:local"]}],"disableFallback":true}}' >"$STATE_DIR/settings.json"
    patrol_agh >"$box/probe-out" 2>&1
    grep -q '实际分流规则' "$box/probe-out"
    patrol_mode=show patrol_notes='' patrol_errors='' patrol_count=0 PATROL_FAILED=0 PATROL_CRITICAL=0
    patrol_probe '本机解析' patrol_agh >"$box/probe-out"
    [[ $patrol_notes == *未验证实际分流规则* && $PATROL_CRITICAL == 0 && $PATROL_FAILED == 0 ]]
    grep -q '分流待核对' "$box/probe-out"
    diagnose_item '本机解析' patrol_agh >"$box/probe-out"
    grep -q '^提示 .*实际分流规则' "$box/probe-out"
    grep -q '分流待核对' "$box/probe-out"
    (
        # 没有可验证的实际域名时，保留巡检提示，但不能把它统计为完整通过。
        patrol_xray() { :; }
        patrol_ports() { :; }
        patrol_run show >"$box/probe-out"
        [[ $PATROL_REPORT =~ ^([0-9]+)/([0-9]+)\ 通过 && $PATROL_REPORT == *待核对\ 1\ 项* ]]
        (( BASH_REMATCH[1] + 1 == BASH_REMATCH[2] && PATROL_FAILED == 0 && PATROL_CRITICAL == 0 ))
        answer=silent
        patrol_run show >"$box/probe-out" 2>&1
        [[ $PATROL_REPORT != *待核对\ 1\ 项* && $PATROL_FAILED == 1 && $PATROL_CRITICAL == 1 ]]
    )
    answer=silent
    if patrol_agh >"$box/probe-out" 2>&1; then exit 1; fi
    grep -q '未正常应答' "$box/probe-out"
)
echo 'PASS 轻量巡检使用备用域名，区分分流探针被过滤与本机无应答'
(
    STATE_DIR=$box/fallback-state
    mkdir "$STATE_DIR"
    plan() {
        : >"$box/rule-probes"
        jq -n --arg rule "$1" --arg general "${2:-1.1.1.1}" \
           '{version:2,MODE:"light",DOMAIN:"target.example",dns:{servers:[$general,
             {address:"127.0.0.1",port:53335,domains:["full:disabled.example"],enabled:false},
             {address:"tcp+local://127.0.0.1:53335",domains:[$rule]}]}}' >"$STATE_DIR/settings.json"
    }
    agh_health() {
        echo "$DOMAIN" >>"$box/rule-probes"
        if [[ $DOMAIN == target.example || $DOMAIN == internal.example && $available == yes ]]; then return 0; fi
        return 2
    }
    available=no
    plan full:internal.example
    [[ $(dns_agh_impact "$(jq -c .dns "$STATE_DIR/settings.json")" 53335 light) == shared ]]
    if patrol_agh >"$box/out" 2>&1; then exit 1; fi
    [[ $(<"$box/rule-probes") == internal.example ]]
    available=yes
    patrol_agh
    [[ $(<"$box/rule-probes") == $'internal.example\ninternal.example' ]]
    # 允许回退时只有巡检和显式检查额外验证分流，安装与恢复仍按实际依赖判断。
    available=no
    : >"$box/rule-probes"
    light_agh_probe "$STATE_DIR/settings.json" wait
    light_agh_probe "$STATE_DIR/settings.json"
    [[ $(<"$box/rule-probes") == $'target.example\ntarget.example' ]]
    plan geosite:local
    patrol_agh >"$box/out"
    grep -q '未验证实际分流规则' "$box/out"
    [[ $(<"$box/rule-probes") == target.example ]]
    plan full:internal.example tcp+local://127.0.0.1:53335
    if patrol_agh >"$box/out" 2>&1; then exit 1; fi
    [[ $(<"$box/rule-probes") == $'target.example\ninternal.example' ]]
)
echo 'PASS 允许回退时巡检仍核验本机分流，规则表达式标为待核对，唯一通用 DNS 单独验证'
(
    ui_report() { :; }
    ui_toggle_confirm() { :; }
    component_agh_managed() { :; }
    dns_agh_preflight() { :; }
    agh_remove() { touch "$box/removed"; }
    firewall_sync() { :; }
    set_schedule 02:37 all >/dev/null
    cp "$box/tab" "$box/valid"
    cp "$STATE_DIR/daily.json" "$box/saved"
    for fault in missing mismatch; do
        case $fault in
            missing) : >"$box/tab" ;;
            mismatch) sed 's/系统软件包/其他项目/' "$box/valid" >"$box/tab" ;;
        esac
        cp "$box/tab" "$box/prior"
        if light_remove_apps 1 0 <<<REMOVE >"$box/uninstall" 2>&1; then exit 1; fi
        [[ ! -e $box/removed ]]
        cmp "$box/prior" "$box/tab"
        cmp "$box/saved" "$STATE_DIR/daily.json"
    done
    echo 'PASS 卸载 AGH 遇缺失或冲突的计划会提前终止，不重建系统更新和按需重启任务'

    XRAY=$box/missing
    cb_scheduled() { echo backup >>"$box/events"; }
    os_update_packages() { echo system >>"$box/events"; os_changes='包无变化'; os_kind=unchanged; }
    patrol_space() { echo patrol >>"$box/events"; patrol_mark 空间 0; }
    if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 2 ]]; fi
    if batch_run daily; then exit 1; else [[ $? == 1 ]]; fi
    [[ ! -s $box/events ]]
    cp "$box/valid" "$box/tab"
    daily_disable agh
    [[ $(daily_checked_time) == 02:37 ]]
    if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 3 ]]; fi
    if batch_run daily; then exit 1; else [[ $? == 2 ]]; fi
    [[ $(<"$box/events") == $'backup\nsystem\npatrol' ]]
    grep -q '部分失败.*缺少 Xray.*巡检' "$STATE_DIR/daily.last"
    daily_toggle 5 >/dev/null
    daily_load
    [[ $DAILY_XRAY$DAILY_GEO == falsetrue ]]
    if daily_toggle 5 >/dev/null; then exit 1; fi
    daily_toggle 6 >/dev/null
    daily_load
    [[ $DAILY_OS$DAILY_XRAY$DAILY_GEO == truefalsefalse && $(daily_checked_time inspect) == 02:37 ]]
    echo 'PASS 轻量缺 Xray 时保留备份、系统维护和巡检，允许逐项停用，拒绝开启缺失项目或执行冲突计划'
)
echo invalid >"$AGH_CONF"
patrol_run reboot >/dev/null 2>&1
[[ $PATROL_CRITICAL == 1 && $PATROL_REPORT == *'AdGuard Home'* ]]
if [[ -e $box/unexpected ]]; then cat "$box/unexpected"; exit 1; fi
echo 'PASS 轻量巡检核对可选 AGH 配置和解析，异常阻止重启，跳过站点、证书和 Bark'

(
    # 复用同一套发行脚本与模拟 cron，核对完整模式的重签、重装以及升级计划。
    STATE_DIR=$box/full
    mkdir "$STATE_DIR"
    echo '{"version":2,"MODE":"full","DOMAIN":"target.example"}' >"$STATE_DIR/settings.json"
    job_rotation() { :; }
    set_schedule 02:37 os,acme >/dev/null
    cp "$STATE_DIR/daily.json" "$box/full.saved"
    : >"$box/tab"
    if (stack_plan_exists verify || :) >"$box/out" 2>&1; then exit 1; fi
    if install_acme >"$box/out" 2>&1 || stack_jobs >"$box/out" 2>&1; then exit 1; fi
    [[ ! -s $box/tab ]]
    cmp "$STATE_DIR/daily.json" "$box/full.saved"
    set_schedule 02:37 none >/dev/null
    install_acme >"$box/out"
    stack_jobs
    daily_load
    if daily_enabled || [[ -s $box/tab ]]; then exit 1; fi
    (
        ui_toggle_confirm() { :; }
        ui_warn() { :; }
        ui_report() { :; }
        printf '5 1 * * * %s --cron --home %s\n' "$ACME" "$box" >"$box/tab"
        cp "$box/tab" "$box/legacy-acme"
        if (stack_plan_exists verify || :) >"$box/out" 2>&1; then exit 1; fi
        if install_acme >"$box/out" 2>&1 || daily_toggle 3 >"$box/out" 2>&1; then exit 1; fi
        cmp "$box/tab" "$box/legacy-acme"
        daily_load
        if daily_enabled; then exit 1; fi
        # 没有 daily.json 也不得在新建计划时直接接管独立任务。
        mv "$STATE_DIR/daily.json" "$box/disabled"
        if daily_toggle 3 >"$box/out" 2>&1 || stack_jobs >"$box/out" 2>&1; then exit 1; fi
        (
            # 不能等到服务已安装才发现独立任务无法接管。
            STATE_DIR=$box/new-install CONF=$box/no-conf
            mkdir "$STATE_DIR"
            setup=1 with_jobs=1 any_add=0 any_remove=0
            add=(0 0 0 0 0 0) drop=(0 0 0 0 0 0)
            lock_edit() { :; }
            stack_flags() { :; }
            config_apply_pending() { return 1; }
            check_domain_change() { exit 91; }
            install_candidate_check() { exit 91; }
            defaults light
            light_check_paths() { :; }
            if light_apply deploy previewed >"$box/out" 2>&1; then exit 1; fi
            grep -q '无法确认每日维护计划' "$box/out"
            defaults full
            has_saved=1
            if install_apply_plan >"$box/out" 2>&1; then exit 1; fi
            grep -q '无法确认每日维护计划' "$box/out"
        )
        cmp "$box/tab" "$box/legacy-acme"
        [[ ! -e $STATE_DIR/daily.json ]]
        for flags in missing disabled; do
            if [[ $flags == disabled ]]; then cp "$box/disabled" "$STATE_DIR/daily.json"; fi
            # 开关不能隐式接管，统一时间页允许从空白草稿中明确选择续期。
            schedule_prompt <<<$'06:43\n7\n9\nn' >"$box/out"
            grep -q '独立 ACME 任务.*统一计划检查续期' "$box/out"
            cmp "$box/tab" "$box/legacy-acme"
            if [[ $flags == disabled ]]; then cmp "$box/disabled" "$STATE_DIR/daily.json"
            else [[ ! -e $STATE_DIR/daily.json ]]; fi
            if (lock_manager() { sed -i 's/^5 1 /5 2 /' "$box/tab"; }
                schedule_prompt <<<$'06:43\n7\n9\ny') >"$box/out" 2>&1; then exit 1; fi
            grep -q '原计划已被修改' "$box/out"
            grep -q '^5 2 ' "$box/tab"
            cp "$box/legacy-acme" "$box/tab"
            schedule_prompt <<<$'06:43\n7\n9\ny' >"$box/out"
            daily_load
            [[ $(daily_items) == 'ACME 证书按需续期' && $(daily_checked_time) == 06:43 ]]
            if grep -q -- '--cron' "$box/tab"; then exit 1; fi
            cp "$box/legacy-acme" "$box/tab"
        done
        echo 'PASS 无开关和全关状态均可明确接管独立 ACME，取消或确认期间任务变化不会覆盖'
        # 已有项目时也能一次性处理独立续期，预选原项目，取消不写入。
        set_schedule 02:37 os >/dev/null
        cat "$box/legacy-acme" >>"$box/tab"
        cp "$box/tab" "$box/combined"
        cp "$STATE_DIR/daily.json" "$box/prior-flags"
        for answers in $'02:37\n7\n0' $'02:37\n7\n9\nn'; do
            schedule_prompt <<<"$answers" >"$box/out"
            cmp "$box/tab" "$box/combined"
            cmp "$STATE_DIR/daily.json" "$box/prior-flags"
        done
        schedule_prompt <<<$'02:37\n7\n9\ny' >"$box/out"
        daily_load
        [[ $DAILY_OS$DAILY_ACME == truetrue && $(daily_checked_time) == 02:37 ]]
        if grep -q -- '--cron' "$box/tab"; then exit 1; fi
        # 正常改时间仍然只问时间和确认；无需编辑已启用的项目。
        schedule_prompt <<<$'02:51\ny' >"$box/out"
        [[ $(daily_checked_time) == 02:51 ]]
        (
            set_schedule 02:37 os,xray,geo >/dev/null
            XRAY=$box/missing
            cat "$box/legacy-acme" >>"$box/tab"
            schedule_prompt <<<$'02:37\n5\n6\n7\n9\ny' >"$box/out"
            daily_load
            [[ $DAILY_OS$DAILY_XRAY$DAILY_GEO$DAILY_ACME == truefalsefalsetrue ]]
            daily_verify show
            # 没有独立任务时，仅修复缺失组件也不能被“时间未变”提前返回。
            DAILY_GEO=true
            daily_json >"$STATE_DIR/daily.json"
            daily_render 02:37 >"$box/tab"
            schedule_prompt <<<$'02:37\n6\n9\ny' >"$box/out"
            daily_verify show
        )
        echo 'PASS 接管可保留原项目、取消失效的 Xray 和 Geo，并在同一时间启用续期'
        set_schedule 03:15 none >/dev/null
        [[ ! -s $box/tab ]]
        daily_toggle 3 >/dev/null
        [[ $(daily_checked_time) == 03:15 ]]
        daily_toggle 3 >/dev/null
        [[ ! -s $box/tab ]]
    )
    echo 'PASS 计划全关或设置未创建时保留独立 ACME 任务，显式接管后可正常启停'
    # 轻量升级到完整模式已经预告新增 ACME，不能同时打开系统更新。
    notify_read() { :; }
    notify_candidate() { echo '{}' >"$WORK/notification"; }
    stack_apply() { :; }
    stack_flags() { :; }
    add_bark=0 add_agh=0
    mode_upgrade
    daily_load
    [[ $(daily_items) == 'ACME 证书按需续期' && $(daily_checked_time) == 03:15 ]]
    set_schedule 02:37 os >/dev/null
    mode_upgrade
    daily_load
    [[ $DAILY_OS$DAILY_ACME == truetrue && $(daily_checked_time) == 02:37 ]]
    set_schedule 02:37 none >/dev/null
)
echo 'PASS 完整模式重签和重装只复用原计划，模式升级只补续期项目并保留原时间'

(
    BASE=$box
    begin_edit() { :; }
    lock_edit() { :; }
    xray_guard_remove() { :; }
    config_apply_removed_step() { :; }
    ui_report() { :; }
    ui_danger() { :; }
    firewall_sync() { :; }
    systemctl() {
        case $* in
            'is-active --quiet AdGuardHome') [[ -f $AGH_UNIT ]] ;;
            'is-active --quiet cron') : ;;
            'is-enabled cron') echo enabled ;;
            'disable --now xray'|daemon-reload) touch "$box/stopped" ;;
            *) unexpected "$@" ;;
        esac
    }
    set_schedule 02:37 os,xray,geo >/dev/null
    cp "$box/tab" "$box/before-removal"
    for keep in agh system; do
        if [[ $keep == system ]]; then
            AGH_UNIT=$box/no-agh.service AGH_BIN=$box/no-agh
            echo '{"agh":false,"bark":false}' >"$STATE_DIR/stack.json"
        fi
        if light_remove_core 1 1 1 1 1 <<<REMOVE >"$box/out" 2>&1; then exit 1; fi
        grep -q '轻量管理参数' "$box/out"
        light_installed
        cmp "$box/before-removal" "$box/tab"
        [[ ! -e $box/stopped && -x $XRAY && -f $UNIT ]]
    done
    daily_disable os
    light_remove_core 1 1 1 1 1 <<<REMOVE >"$box/out" 2>&1
    [[ -f $box/stopped && ! -e $STATE_DIR/settings.json && ! -s $box/tab ]]
    daily_load
    if daily_enabled; then exit 1; fi
    xray_intentionally_absent
    bark_managed() { return 1; }
    install_read_components() { available=(0 0 1 0 0 0); ownership=managed; }
    # 真有原站点时仍保留组件清单，不能误入新机安装。
    install_flow components <<<0 >"$box/out"
    grep -q '保留现有站点' "$box/out"
    rm "$SITE" "$BARK_SITE" "$ACME"
    (
        install_profile() { echo "profile=$MODE"; INITIAL_READY=0; }
        for entrance in custom components; do
            install_flow "$entrance" <<<2 >"$box/out"
            grep -qx 'profile=light' "$box/out"
            install_flow "$entrance" <<<0 >"$box/out"
            if grep -q 'profile=' "$box/out"; then exit 1; fi
        done
    )
    echo 'PASS 轻量分项卸载后可重选部署模式，有保留站点时沿用组件清单'
    # 模拟完整模式已移除站点和 ACME，再分项卸载代理、反代与 Nginx。
    for app in bark agh; do
      for once in 1 0; do (
        echo '{"version":2,"MODE":"full"}' >"$STATE_DIR/settings.json"
        touch "$UNIT" "$XRAY"
        nginx_present=1
        has_bark=0 has_agh=0
        if [[ $app == bark ]]; then
            has_bark=1
            touch "$BARK_SITE"
        else
            has_agh=1
            touch "$AGH_UNIT" "$AGH_BIN"
            chmod 755 "$AGH_BIN"
            echo 'tls: {enabled: false}' >"$AGH_CONF"
        fi
        component_agh_managed() { ((has_agh)); }
        bark_exists() { ((has_bark)); }
        bark_managed() { ((has_bark)); }
        managed_bark() { [[ -f $BARK_SITE ]]; }
        nginx_check() { :; }
        nginx_preflight() { :; }
        systemctl() { [[ $1 != is-active ]]; }
        apt-get() { [[ $* == '-s remove nginx' ]]; }
        run_checked() {
            case $2 in
                apt-get) touch "$box/nginx-removed" ;;
                agh_check_as_user) [[ -s $3 && $4 == "$AGH_CONF" ]] ;;
                *) unexpected "$@" ;;
            esac
        }
        cb_before() { :; }
        rm -f "$box/nginx-removed" "$box/reinstalled"
        uninstall_menu 1 1 1 1 1 0 0 "$once" 0 0 "$has_bark" <<<REMOVE >"$box/out"
        xray_intentionally_absent
        if ((!once)); then
            uninstall_menu 0 0 0 0 0 0 0 1 0 0 0 <<<REMOVE >"$box/out"
            xray_intentionally_absent
        fi
        [[ -e $box/nginx-removed && ! -e $STATE_DIR/settings.json ]]
        light_paths_clear
        if ((has_bark)); then bark_site_removed; fi
        (
            # 旧版的一次卸载未写标记，只有实际保留受管后端且没有代理、站点残留才可兼容。
            systemctl() {
                case $* in
                    'is-active xray'|'show -p ActiveState --value xray') echo inactive ;;
                    'show -p LoadState --value xray') echo "${load_state:-not-found}" ;;
                    'show -p DropInPaths --value xray') echo "${overrides:-}" ;;
                    *) unexpected "$@" ;;
                esac
            }
            require_v2() { unexpected; }
            diagnose_jobs() { :; }
            patrol_agh_expected() { ((has_agh)); }
            patrol_agh() { ((has_agh)); }
            bark_backend_check() { ((has_bark)); }
            bark_backend_required() { return 1; }
            agh_update_state() { echo inactive; }
            yesno() { return 1; }
            ui_feedback() { :; }
            for marker in current legacy; do
                if [[ $marker == legacy ]]; then mv "$STATE_DIR/xray.removed" "$box/legacy"; fi
                panel_diagnose >"$box/out"
                grep -q 'Xray 已卸载' "$box/out"
                if ((has_agh)); then
                    grep -q 'AdGuard Home 服务与 DNS 解析' "$box/out"
                    agh_action update
                else grep -q 'Bark 本机后端' "$box/out"; fi
            done
            if xray_intentionally_absent || load_state=loaded xray_absent_for_apps ||
               overrides=override.conf xray_absent_for_apps; then exit 1; fi
            for path in "$SITE" "$BARK_SITE" "$ACME" "$CONF" "$UNIT" "$XRAY" "$ROTATE" \
                        "$STATE_DIR/xray.removed" "$STATE_DIR/settings.json" "$STATE_DIR/uninstalled.json"; do
                ln -s "$box/missing" "$path"
                if xray_absent_for_apps; then exit 1; fi
                rm "$path"
            done
            has_bark=0 has_agh=0
            if xray_absent_for_apps; then exit 1; fi
            mv "$box/legacy" "$STATE_DIR/xray.removed"
        )
        install_read_components() { available=(0 0 "$nginx_present" 0 "$has_agh" "$has_bark"); ownership=managed; }
        EDIT_REVISION=unchanged
        config_revision() { echo unchanged; }
        ri_bark_state() { echo inactive; }
        ri_agh_state() { echo inactive; }
        ri_agh_version() { echo 0.107.0; }
        need() { :; }
        cb_before_setup() { [[ $* == "$app" ]]; }
        cb_before() { [[ $* == "install $app" ]]; }
        bark_fetch() { echo sample >"$1"; }
        bark_reinstall() { [[ -s $1 ]] && touch "$box/reinstalled"; }
        agh_fetch() { [[ $AGH_BIN == "$WORK/AdGuardHome" ]] && echo sample >"$AGH_BIN"; }
        agh_publish_candidate() { [[ -s $1 && $2 == inactive ]] && touch "$box/reinstalled"; }
        sync_bark() { unexpected; }
        for nginx_present in 0 1; do
            rm -f "$box/reinstalled"
            # 全选也不能把没有受管站点的 Nginx 带入覆盖预检。
            install_flow components <<<$'6\n6\n0\n9\nREINSTALL' >"$box/out"
            [[ -e $box/reinstalled && ! -e $STATE_DIR/settings.json && ! -e $BARK_SITE ]]
            grep -q '保留现有组件' "$box/out"
        done
        # 只有受管后端时，重新选择代理参数后也能放弃草稿并继续原来的覆盖操作。
        nginx_present=0
        initial_random() { ID=sample; }
        validate_settings() { :; }
        rm -f "$box/reinstalled" "$STATE_DIR/bark-site.removed"
        install_flow components <<<"$(printf '6\n%s\n0\n7\n2\nsite.example\n9\n7\n5\n9\nREINSTALL' "$((4+has_bark))")" >"$box/out" 2>&1
        grep -q '放弃草稿，保留现有组件' "$box/out"
        [[ -z $ID && $INITIAL_READY == 0 && -e $box/reinstalled && ! -e $BARK_SITE ]]
        install_profile() { echo "profile=$MODE"; INITIAL_READY=0; }
        install_flow custom <<<2 >"$box/out"
        grep -qx 'profile=light' "$box/out"
        echo removed >"$STATE_DIR/bark-site.removed"
        bark_managed() { return 1; }
        component_agh_managed() { return 1; }
        install_flow components <<<2 >"$box/out"
        grep -qx 'profile=light' "$box/out"
      ); done
    done
    echo 'PASS 一次或分次卸载后可覆盖受管 Bark 或独立 AGH，能撤回草稿且不补建反代，残留标记不阻止重选模式'
    echo 'PASS 受管后端可单独诊断和更新，兼容旧版无标记卸载，残留单元、站点和异常路径不会被忽略'
)
if [[ -e $box/unexpected ]]; then cat "$box/unexpected"; exit 1; fi
echo 'PASS 保留 AGH 或系统维护时提前阻止删除轻量管理参数，无剩余依赖时允许移除'
