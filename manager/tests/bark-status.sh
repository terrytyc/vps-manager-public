#!/usr/bin/env bash
# 只用临时清单和模拟服务，核对首页、--status 共用的组件行与 Bark 菜单。
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source components/bark.sh
source system/units.sh
source ui/terminal.sh
source ui/overview.sh
source ui/dashboard.sh
source ui/site.sh
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
STATE_DIR=$box BARK_BIN=$box/bark BARK_UNIT=$box/bark.service BARK_SITE=$box/site BARK_DATA=$box/data
active_state=active fault='' paused=0
initial_bark_token() { printf SampleDefault; }

systemctl() {
    case $* in
        "is-active $BARK_SERVICE") echo "$active_state"; [[ $active_state == active ]] ;;
        "is-active --quiet $BARK_SERVICE") [[ $active_state == active ]] ;;
        *) return 1 ;;
    esac
}
ufw() { return 1; }
service_paused() { [[ $1 == "$BARK_SERVICE" && $paused == 1 ]]; }
bark_managed() { [[ -f $BARK_BIN && -f $BARK_UNIT ]]; }
bark_version() { printf v >>"$box/calls"; echo v1.2.3; }
bark_listener() { printf l >>"$box/calls"; [[ $fault != listener ]]; }
curl() {
    [[ $* == *"--max-time ${expected_limit:-1} "* ]] || return 1
    case ${!#} in
        */ping) printf p >>"$box/calls"; [[ $fault != ping ]] && echo '{"code":200,"message":"pong"}' ;;
        */info) printf i >>"$box/calls"; echo "{\"version\":\"${fault:-v1.2.3}\"}" ;;
        *) return 1 ;;
    esac
}
overview_badges() {
    local -A OVERVIEW=()
    stack_badges_collect
    stack_badges
}
check() {
    local view got
    for view in overview_badges bark_backend_brief; do
        : >"$box/calls"
        got=$("$view")
        [[ $got == *"Bark"*"$1"* && $(<"$box/calls") == "${2:-}" ]] ||
            { echo "FAIL $view $1: $got (calls $(<"$box/calls"))" >&2; exit 1; }
    done
}

check 未安装
echo '{"bark":false}' >"$STATE_DIR/stack.json"
touch "$BARK_SITE"
check 后端缺失
rm "$BARK_SITE"
check 未安装
echo '{"bark":true}' >"$STATE_DIR/stack.json"
check 后端缺失
touch "$BARK_BIN"
check 未受管
touch "$BARK_UNIT"
check 运行中 vlpi
(
    expected_limit=3
    : >"$box/calls"
    [[ $(bark_status) == *健康检查*正常* && $(<"$box/calls") == vlpi ]]
    : >"$box/calls"
    [[ $(fault=version bark_status) == *健康检查*未通过* && $(<"$box/calls") == vlpi ]]
    : >"$box/calls"
    bark_version() { printf v >>"$box/calls"; return 1; }
    [[ $(bark_status) == *未知*未通过* && $(<"$box/calls") == v ]]
)
fault=listener check 运行异常 vl
fault=ping check 运行异常 vlp
fault=version check 运行异常 vlpi
active_state=failed check 运行失败 v
active_state=inactive
check 未运行 v
paused=1
check 临时停止 v
[[ $(bark_status) == *临时停止*已跳过* ]]
echo 'PASS Bark 概览、简要菜单和暂停状态，运行时仅查询一次版本'

(
    source operations/notification.sh
    rm "$BARK_BIN" "$BARK_UNIT" "$STATE_DIR/stack.json"
    notify_from_cron() { :; }
    notify_push() { touch "$box/sent"; return 1; }
    ui_row() { echo "$*"; }
    ui_toggle() { echo "$*"; }
    ui_options() { :; }
    missing_backend() {
        [[ $(notify_scheduled daily ok test) == '发送失败，Bark 后端缺失' ]]
        [[ $(notify_status menu) == *后端缺失* && $(notify_options) == *后端缺失* ]]
        if notify_default_skipped; then exit 1; fi
    }
    [[ $(notify_scheduled daily ok test) == 'Bark 未安装，已跳过' ]]
    touch "$BARK_SITE"
    missing_backend
    echo '{"bark":false}' >"$STATE_DIR/stack.json"
    missing_backend
    rm "$BARK_SITE"
    notify_default_skipped
    echo '{"bark":true}' >"$STATE_DIR/stack.json"
    missing_backend
    (umask 077; echo '{"enabled":false,"token":""}' >"$STATE_DIR/notify.json")
    [[ $(notify_scheduled daily ok test) == 已关闭 && ! -e $box/sent ]]
)
echo 'PASS Bark 通知回执和菜单区分未安装、已关闭与反代或清单所需的后端缺失'

(
    source operations/notification.sh
    source <(sed "s|/etc/cron|$box/cron|g" operations/audit.sh)
    AGH_BIN=$box/agh AGH_CONF=$box/agh.yaml
    note() { echo "提示 $*"; }
    issue() { echo "异常 $*"; }
    ui_row() { echo "$*"; }
    audit_path() { :; }
    systemctl() { [[ $1 == list-unit-files ]]; }
    rm "$STATE_DIR/notify.json"
    echo '{"agh":false,"bark":false}' >"$STATE_DIR/stack.json"
    [[ $(audit_job_defaults) == *'未安装 Bark，跳过'* ]]
    touch "$BARK_SITE"
    [[ $(audit_apps) == *'异常 Bark 反代'*后端缺失* ]]
    [[ $(audit_job_defaults) == *'后端缺失，无法推送'* ]]
    rm "$BARK_SITE"
    (umask 077; echo '{"enabled":true,"token":""}' >"$STATE_DIR/notify.json")
    [[ $(audit_job_defaults) == *'异常 '*后端缺失* ]]
    echo '{"enabled":false,"token":""}' >"$STATE_DIR/notify.json"
    [[ $(audit_job_defaults) == *'定时通知已关闭'* ]]
    rm "$STATE_DIR/notify.json"
    touch "$BARK_BIN" "$BARK_UNIT"
    [[ $(audit_job_defaults) == *'已暂停推送'* ]]
    paused=0
    [[ $(audit_job_defaults) == *'已开启，使用默认令牌'* ]]
)
echo 'PASS 自检识别残留反代和明确启用通知时的后端缺失，区分未安装、暂停和关闭'
