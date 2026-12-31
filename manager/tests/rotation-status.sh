#!/usr/bin/env bash
# 模拟 systemd 时钟，使用真实文件大小和修改时间，不触碰主机日志。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL rotation-status line $LINENO" >&2' ERR
source system/units.sh
source operations/patrol.sh
source operations/diagnostics.sh
source <(sed -e '/^@@file templates\/render_job_rotation.conf$/ {r templates/render_job_rotation.conf' -e 'd;}' system/rotation.sh)
ROTATE=$box/xray LOG_LINK_DIR=$box/log
mkdir "$LOG_LINK_DIR"
render_job_rotation >"$box/xray_manager_jobs"
timer=enabled active=yes result=success
now=$(date +%s)
timer_trigger=$(date -u -d "@$((now-3600))" '+%a %F %T UTC')
systemctl() {
    case $* in
        'is-active --quiet logrotate.timer') [[ $active == yes ]] ;;
        'is-enabled logrotate.timer') echo "$timer" ;;
        'show -p Result --value logrotate.service') echo "$result" ;;
        'show -p LastTriggerUSec --value logrotate.timer') echo "$timer_trigger" ;;
        'is-active --quiet logrotate.service') return 3 ;;
        *) exit 92 ;;
    esac
}
run_checked() { [[ $* == '日志轮转 logrotate -d /etc/logrotate.conf' ]]; }
check_fail() {
    if logrotate_check >"$box/result"; then exit 1; fi
    grep -q "$1" "$box/result"
}
logrotate_check >"$box/result"
grep -q '上次触发' "$box/result"
timer=enabled-runtime check_fail '持久自启'
active=no check_fail '未运行'
result=exit-code check_fail '上次日志轮转失败'
timer_trigger='Sun 2020-01-05 00:00:00 UTC' check_fail '超过 48 小时'
timer_trigger=n/a logrotate_check | grep -q '尚无触发记录'
file=$LOG_LINK_DIR/update.log
truncate -s 4194304 "$file"
logrotate_check | grep -q '待轮转 1 个'
touch -d "@$((now-7200))" "$file"
check_fail 'update.log.*未轮转'
truncate -s 4194303 "$file"
touch -d "@$((now-7200))" "$file"
logrotate_check | grep -q '待轮转 0 个'
echo custom >>"$box/xray_manager_jobs"
check_fail '标准规则不一致'
echo 'PASS 日志轮转检查定时器、最近执行结果和实际文件大小，区分新增长与错过轮转'

log() { echo "$*"; }
ui_warn() { echo "$*"; }
ui_row() { echo "$*"; }
cb_engine() {
    local summary='1|3 KiB|1|2 KiB|5|20 GiB|0|-|0|0'
    if [[ $1 == space ]]; then summary+='|system:1'; fi
    echo "$summary|$usable_count|$used_size|1|2 KiB"
}
cb_ui_name() { echo "$1"; }
patrol_mode=show patrol_count=0 PATROL_FAILED=0 patrol_errors='' patrol_notes=''
usable_count=0 used_size='0 B'
cb_ui_space >"$box/output"
grep -q '没有可自动恢复的系统设置副本' "$box/output"
patrol_space >"$box/output"
[[ $PATROL_FAILED == 1 && $patrol_notes == *'仅供核对 1 份（2 KiB）'* ]]
usable_count=1 used_size='1 KiB'
PATROL_FAILED=0 patrol_notes=''
patrol_space >"$box/output"
[[ $PATROL_FAILED == 0 && $patrol_notes == *'可恢复 1 份（1 KiB）'* ]]
echo 'PASS 系统设置包分别报告可恢复与仅供核对的数量和空间，无可用副本时巡检告警'
