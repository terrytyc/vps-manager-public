#!/usr/bin/env bash
# 仅使用临时初装文件与本机设置。推送、备份、系统状态全部为替身。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL notification defaults line $LINENO" >&2' ERR
source <(sed -e '/^@@file tools\/initial.py$/ {r tools/initial.py' -e 'd;}' core/initial.sh)
source operations/notification.sh
source core/settings.sh
source core/lock.sh
source operations/guard_hooks.sh
source operations/maintenance.sh
source <(sed "s|/etc/cron|$box/cron|g" operations/audit.sh)
WORK=$box STATE_DIR=$box/state INITIAL_FILE=$box/profile.json BARK_SERVICE=bark-server
mkdir "$STATE_DIR"
file=$STATE_DIR/notify.json
log() { echo "$*" >>"$box/log"; }
die() { exit 1; }
ui_feedback() { log "$@"; }
ui_prompt() { :; }
ui_report() { :; }
ui_row() { echo "$*"; }
note() { echo "提示 $*"; }
issue() { echo "异常 $*"; }
audit_path() { :; }
systemctl() { [[ $1 == list-unit-files ]]; }
yesno() { :; }
ui_toggle_confirm() { :; }
lock_manager() { :; }
cb_before() { [[ $* == 'edit bark' ]]; }
xm_install() { [[ $2 == "$file" && $3 == 0600 ]]; install -m 600 "$1" "$2"; }
service_paused() { return 1; }
bark_exists() { :; }
notify_from_cron() { :; }
notify_push() {
    [[ $bn_token == "$expected" ]] || return 1
    echo delivered >>"$box/push"
}
event() { guard_notify <<<'{"title":"测试","body":"事件"}'; }
skipped() {
    local result=0
    event || result=$?
    [[ $result == 75 ]]
}
default_profile() { echo '{"domain":"test.example","bark_token":"SyntheticDevice"}' >"$INITIAL_FILE"; }

# 没有设备时不尝试推送，不记为安全通知已送达，也不影响维护成功。
notify_read
[[ $bn_enabled == false && -z $bn_token && ! -e $file ]]
[[ $(audit_job_defaults) == *'未配置令牌，跳过'* && $(notify_status menu) == *未配置* ]]
skipped
notify_action 3
(
    scope=daily XM_SOURCE=scheduled rc=0 locked=1 report_fd='' summary_log=$box/logbook
    batch_versions='' PATROL_REPORT=正常 report_name=daily.last
    batch_summary() { echo 完成; }
    xm_result_store() { cp "$2" "$STATE_DIR/$1"; }
    batch_notice 成功 完成
    [[ $rc == 0 && $(<"$STATE_DIR/daily.last") == *'成功  完成，Bark 通知 已关闭'* ]]
)
[[ ! -e $box/push ]]
echo 'PASS 未配置设备时维护成功、自检正常，安全通知与手动测试均跳过'

# 未选择固定文件的新机不能继承它的令牌。仅显式恢复默认才建立引用。
echo '{"domain":"test.example","bark_token":"SyntheticDevice","bark_enabled":false}' >"$INITIAL_FILE"
notify_read
[[ $bn_enabled == false && $bn_token == SyntheticDevice && -z $bn_custom ]]
echo '{"enabled":true,"token":"","use_default":true}' >"$file"
notify_read
[[ $bn_enabled == true && $bn_token == SyntheticDevice && -z $bn_custom ]]
rm "$file"
default_profile
notify_read
[[ $bn_enabled == true && $bn_token == SyntheticDevice && -z $bn_custom ]]
INITIAL_READY=1 INSTALL_BARK_TOKEN=''
initial_notify
notify_read
[[ $bn_enabled == false && -z $bn_token && $bn_use_default == false ]]
[[ $(audit_job_defaults) == *'未配置令牌，跳过'* ]]
skipped
if notify_action 2; then exit 1; fi
[[ ! -e $box/push ]]
notify_action 4
expected=SyntheticDevice
notify_read
[[ $bn_enabled == false && $bn_token == "$expected" && -z $bn_custom ]]
[[ $(notify_scheduled daily ok test) == 已关闭 ]]
event
notify_action 2
[[ $(notify_scheduled daily ok test test) == 服务已受理 ]]
echo 'PASS 新机忽略未选择的默认值，显式恢复令牌不改变定时开关，安全通知独立'

(
    STATE_DIR=$box/installed file=$box/installed/notify.json
    mkdir "$STATE_DIR"
    INSTALL_BARK_TOKEN=LocalDevice
    initial_notify
    notify_read
    [[ $bn_enabled == true && $bn_custom == LocalDevice && $bn_use_default == false ]]
    notify_action 2
    INSTALL_BARK_TOKEN=SyntheticDevice
    initial_notify
    notify_read
    [[ $bn_enabled == false && $bn_token == LocalDevice && $bn_use_default == false ]]
)

# 旧本机设置可保留空串引用，固定文件变化后，下次投递使用最新值。
echo '{"enabled":true,"token":""}' >"$file"
echo '{"domain":"test.example","bark_token":"UpdatedDevice"}' >"$INITIAL_FILE"
expected=UpdatedDevice
event
[[ $(notify_scheduled daily ok test test) == 服务已受理 ]]
echo '{"domain":"test.example"}' >"$INITIAL_FILE"
[[ $(notify_scheduled daily ok test) == *未配置令牌* ]]
skipped
echo 'broken' >"$INITIAL_FILE"
notify_read local
if notify_read 2>/dev/null; then exit 1; fi
notify_action 1 <<<LocalDevice 2>/dev/null
expected=LocalDevice
[[ $(notify_scheduled daily ok test test) == 服务已受理 ]]
[[ $(audit_job_defaults) == *自定义令牌* ]]
notify_action 2
event
[[ $(notify_scheduled daily ok test) == 已关闭 ]]
if notify_action 4 2>/dev/null; then exit 1; fi
echo '{"domain":"test.example"}' >"$INITIAL_FILE"
notify_action 4
notify_read
[[ $bn_enabled == false && $bn_custom == "$expected" ]]
default_profile
lock_manager() { echo '{"domain":"test.example","bark_token":"ChangedDevice"}' >"$INITIAL_FILE"; }
if notify_action 4; then exit 1; fi
notify_read
[[ $bn_custom == "$expected" && $bn_enabled == false ]]
echo '{"enabled":true,"token":"","use_default":"false"}' >"$file"
if notify_read; then exit 1; fi
if grep -Eq 'SyntheticDevice|LocalDevice|UpdatedDevice|ChangedDevice' "$box/log"; then exit 1; fi
echo 'PASS 旧版引用按需读取，自定义令牌优先，缺失、损坏或确认时变化的默认值不覆盖现有设置'
