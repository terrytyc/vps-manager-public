#!/usr/bin/env bash
# 运行构建后的分派、管理锁和退出处理。工作目录、回执、服务与缓存均使用临时样例。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL overview-hooks line $LINENO" >&2' ERR
python3 -B build.py -o "$box/panel" >/dev/null
export OVERVIEW_SESSION=$box/inherited
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/run/lock|$box/lock|g;s|/var/tmp|$box/tmp|g;s|/root/|$box/root/|g;s|/etc/|$box/etc/|g" "$box/panel")
[[ -z $OVERVIEW_SESSION ]]
mkdir -p "$box/lock" "$box/tmp" "$STATE_DIR"
events=$box/events
cli_root() { :; }
speed_begin() { :; }
cpu_sample() { :; }
system_brief() { :; }
resource_line() { :; }
ui_overview() { echo "live=${OVERVIEW_SAVE_LIVE:-0}" >>"$events"; }
sleep() { :; }
logger() { :; }
overview_stop() { [[ -d $WORK && $OVERVIEW_SESSION == "$WORK" ]] && echo stop >>"$events"; }
overview_invalidate() { echo dirty >>"$events"; return 1; }
overview_refresh() {
    # 模拟另一位调用者，收尾采集期间应该能立即取得独占锁。
    if ! command flock -n "$box/lock/xray-manager.lock" /bin/true; then echo busy >>"$events"; fi
    [[ -d $WORK ]] && echo refresh >>"$events"
    if [[ -n ${during_refresh:-} ]]; then
        kill -s "$during_refresh" "$test_pid"
        echo signal >>"$events"
    fi
    echo refresh-output
    exit 91
}
job_status() { echo jobs >>"$events"; }
diagnose() { echo check >>"$events"; return 3; }
audit_install() ( echo audit >>"$events"; return 1 )
patrol_run() {
    if [[ ${1:-} == show ]]; then echo health >>"$events"; PATROL_FAILED=1
    else echo patrol >>"$events"; fi
}
preview_config() { lock_manager read; echo preview >>"$events"; }
maintain() { echo write >>"$events"; return 2; }
cb_capture() { echo backup >>"$events"; echo sample; }
cert_curve() { echo invalid; }
guard_dispatch() { echo emergency >>"$events"; }
notify_from_cron() { return 0; }
batch_schedule_stamp() { echo scheduled; }
batch_notice() { echo receipt >>"$events"; sent=1; }
daily_verify() { :; }
cb_scheduled() { echo scheduled >>"$events"; }
batch_system() { echo system >>"$events"; batch_add 已更新; }
batch_summary() { return 1; }
flock() {
    if [[ $* == '-w 600 9' ]]; then command flock -n 9
    else command flock "$@"; fi
}
verify() {
    local want=$1 expected=$2 rc result
    shift 2
    : >"$events"
    trap - ERR
    set +e
    (set -Eeuo pipefail; test_pid=$BASHPID; main "$@") </dev/null >"$box/output" 2>&1
    rc=$?
    set -e
    trap 'echo "FAIL overview-hooks line $LINENO" >&2' ERR
    result=$(paste -sd, "$events")
    if [[ $rc != "$want" || $result != "$expected" ]] || grep -q refresh-output "$box/output"; then
        echo "FAIL $* rc=$rc events=$result" >&2
        exit 1
    fi
    [[ -z $(find "$box/tmp" -mindepth 1 -print -quit) ]]
}
verify 0 live=1 --status
verify 0 jobs --jobs
verify 0 preview,stop --preview
verify 2 '' --health extra
verify 3 health,stop,refresh --health
verify 3 check,stop,refresh --check
verify 1 audit,stop,refresh --audit
verify 2 dirty,write,stop,refresh --update-core
verify 0 dirty,backup,stop,refresh --backup
verify 1 dirty,receipt,stop,refresh --daily
daily_os_only
daily_json >"$STATE_DIR/daily.json"
verify 0 dirty,scheduled,system,patrol,receipt,stop,refresh --daily
echo 'PASS 状态复用实时查询，巡检、诊断、自检、写入及定时中断保留原退出码，回执先于刷新'

during_refresh=TERM verify 3 check,stop,refresh,signal --check
during_refresh=HUP verify 0 dirty,backup,stop,refresh,signal --backup
during_refresh=INT verify 2 dirty,write,stop,refresh,signal --update-core
(
    # 模拟调用方已经持有同一把锁，退出时不能解开继承的锁。
    menu() { :; }
    exec 9>"$box/lock/xray-manager.lock"
    flock 9
    verify 0 stop
    if command flock -n "$box/lock/xray-manager.lock" /bin/true; then exit 1; fi
)
echo 'PASS 仅释放本进程取得的管理锁，收尾采集期间中断仍清理目录并返回原结果'

exec 7>"$box/lock/xray-manager.lock"
flock 7
verify 75 receipt,stop --daily
verify 1 stop --backup
verify 1 dirty --reload-cert
echo '{}' >"$STATE_DIR/security.json"
verify 0 dirty,stop,emergency --guard off
exec 7>&-
echo 'PASS 争锁失败不触发刷新，独立证书回调与紧急防护只标旧'

(
    guard_snapshot() { echo snapshot; }
    guard_revision() { echo revision; }
    guard_call() {
        if [[ $1 == preview ]]; then echo "$effect"
        else echo commit >>"$events"; fi
    }
    guard_before() { echo backup >>"$events"; }
    yesno() { return 0; }
    ui_feedback() { :; }
    menu() {
        if [[ ${operation:-} == off ]]; then guard_submit snapshot 停用 off
        else guard_submit snapshot 间隔 set notify interval 15m; fi
    }
    effect=same
    verify 0 stop --guard set notify interval 15m
    verify 0 stop
    operation=off verify 0 stop
    effect=change
    verify 0 dirty,backup,commit,stop,refresh --guard set notify interval 15m
    verify 0 dirty,backup,commit,refresh,stop
    operation=off verify 0 dirty,backup,commit,stop
)
echo 'PASS 防护预检无变化时不刷新，实际修改时先标旧，紧急操作不等重新采集'

menu() { ui_run nested; }
nested() {
    ui_result service_action diagnose
    ui_result service_action audit
    ui_result patrol_cli
    ui_run preview_config
    ui_run cancelled
    ui_run edit
}
cancelled() { echo cancel >>"$events"; }
edit() ( lock_manager; echo edit >>"$events"; exit 2 )
verify 0 check,refresh,audit,refresh,health,refresh,preview,cancel,dirty,edit,refresh,stop
touch "$STATE_DIR/uninstalled.json"
verify 0 dirty,backup,stop --backup
unset -f overview_stop overview_refresh overview_invalidate
verify 2 write --update-core
echo 'PASS 嵌套菜单逐操作刷新，预览和取消不刷新，完整卸载及缺少缓存模块不影响业务'
