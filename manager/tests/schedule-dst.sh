#!/usr/bin/env bash
# 离线模拟服务器时区、日期、cron 与菜单确认，不读写宿主机计划。
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source core/settings.sh
trap 'echo "FAIL schedule-dst line $LINENO" >&2' ERR
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
WORK=$box STATE_DIR=$box/state ACME=$box/acme tab=$box/tab
mkdir "$STATE_DIR" "$box/cron.d"
source <(sed -e '/^@@file tools\/daily_plan.py$/ {r tools/daily_plan.py' -e 'd;}' \
    -e "s|/etc/cron|$box/cron|g;s|/root/config_xray.sh|$box/panel|g" system/scheduler.sh)
source system/units.sh
source operations/history.sh
source ui/site.sh
source ui/schedule.sh
log() { echo "$*"; }
ui_warn() { echo "$*"; }
ui_row() { echo "$*"; }
ui_feedback() { echo "$*"; }
ui_report() { :; }
ask() { :; }
yesno() { :; }
lock_manager() { :; }
cb_before() { :; }
die() { echo "$*" >&2; exit 1; }
crontab() {
    case $1 in
        -l) cat "$tab" ;;
        -) cat >"$tab" ;;
        *) exit 91 ;;
    esac
}
systemctl() {
    case $* in
        'list-unit-files --type=timer --no-legend --no-pager') : ;;
        'is-active cron'|'is-active crond') echo active ;;
        'is-active --quiet cron') : ;;
        'is-enabled cron') if [[ -f $box/runtime ]]; then echo enabled-runtime; else echo enabled; fi ;;
        'enable --now cron') if [[ ${stuck:-0} == 0 ]]; then rm -f "$box/runtime"; fi ;;
        *) exit 92 ;;
    esac
}
# 固定查询时刻，保留真实时区数据库的冬夏偏移。
env() {
    if [[ $1 == -u && $2 == TZ ]]; then shift 2; TZ=$server "$@"
    else [[ $1 == TZ=Asia/Shanghai ]]; shift; TZ=Asia/Shanghai "$@"; fi
}
date() {
    case $1 in
        +%s) command date -d "$day ${utc_clock:-12:00} UTC" +%s ;;
        -d)
            case $2 in
                @*) command date "$@" ;;
                *) command date -d "$day $2" "$3" ;;
            esac ;;
        *) exit 93 ;;
    esac
}
printf 'echo "$1" >>"%s"\n' "$box/events" >"$box/panel"
daily_os_only
daily_json >"$STATE_DIR/daily.json"
chmod 600 "$STATE_DIR/daily.json"
day=2026-01-16 server=UTC
daily_render 05:30 >"$tab"
[[ $(daily_root_line) == "30 21 * * * /bin/bash $box/panel --daily" ]]
daily_verify current
[[ $(daily_checked_time) == 05:30 ]]
echo 'PASS 固定时区保留单次 cron 任务'
(
    source operations/diagnostics.sh
    CERT_DIR=$box/cert
    crontab() { [[ $1 == -l ]] || return 1; echo tab >>"$box/reads"; cat "$tab"; }
    jq() {
        if [[ ${!#} == "$STATE_DIR/daily.json" ]]; then echo flags >>"$box/reads"; fi
        command jq "$@"
    }
    diagnose_jobs
    [[ $(<"$box/reads") == $'flags\ntab' ]]
    mkdir -p "$CERT_DIR/.acme"
    echo sample >"$CERT_DIR/.acme/active"
    [[ $(diagnose_jobs) == *自动续期已关闭* ]]
)
echo 'PASS 无受管证书时诊断只读一次开关和计划，有受管证书仍提示停用续期'
(
    cp "$tab" "$box/unified"
    cp "$STATE_DIR/daily.json" "$box/flags"
    for job in acme os; do
        cp "$box/unified" "$tab"
        if [[ $job == acme ]]; then printf '5 1 * * * %s --cron --home %s\n' "$ACME" "$box" >>"$tab"
        else printf '10 2 * * * /bin/bash %s --os-scheduled\n' "$box/panel" >>"$tab"; fi
        cp "$tab" "$box/independent"
        for time in 05:30 04:20; do
            if set_schedule "$time" >"$box/refused" 2>&1; then exit 1; fi
            grep -q '独立维护任务' "$box/refused"
            cmp "$box/independent" "$tab"
            cmp "$box/flags" "$STATE_DIR/daily.json"
        done
        set_schedule 05:30 os >/dev/null
        cmp "$box/unified" "$tab"
    done
    set_schedule 04:20 >/dev/null
    [[ $(xm_schedule_time) == 04:20 ]]
    cmp "$box/flags" "$STATE_DIR/daily.json"
    cp "$box/unified" "$tab"
)
echo 'PASS 命令行只改时间时保留独立续期和系统任务，明确指定项目后可接管'

(
    STATE_DIR=$box/inspect tab=$box/inspect-tab AGH_BIN=$box/agh AGH_UNIT=$box/agh.service
    mkdir "$STATE_DIR"
    daily_none
    DAILY_AGH=true
    daily_json >"$STATE_DIR/daily.json"
    chmod 600 "$STATE_DIR/daily.json"
    daily_render 05:30 >"$tab"
    [[ $(daily_checked_time) == 05:30 ]]
    if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 3 ]]; fi
    if daily_verify show >/dev/null || daily_verify next >/dev/null; then exit 1; fi
    # 缺组件时也要先核实 cron 和下一次执行时间，不能掩盖计划本身的错误。
    touch "$box/runtime"
    if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 2 ]]; fi
    rm "$box/runtime"
    (
        daily_next() { return 1; }
        if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 2 ]]; fi
    )
    touch "$AGH_BIN" "$AGH_UNIT"
    chmod 700 "$AGH_BIN"
    [[ $(daily_checked_time inspect) == 05:30 ]]
    rm "$STATE_DIR/daily.json"
    echo '0 2 * * * /bin/bash /root/config_xray.sh --maintenance' >"$tab"
    if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 2 ]]; fi
    : >"$tab"
    if daily_checked_time inspect >/dev/null; then exit 1; else [[ $? == 1 ]]; fi
)
echo 'PASS 概览检查计划所需组件与未接管的旧任务，单项操作仍可单独核对计划时间'

server=America/New_York
sed -i 's/^30 21 /30 16 /' "$tab"
cp "$tab" "$box/old"
[[ $(daily_checked_time) == 05:30 ]]
day=2026-07-16
[[ $(daily_checked_time) == 04:30 && $(xm_schedule_time) == 05:30 ]]
[[ $(daily_summary) == *'北京时间 04:30'* ]]
xm_daily_status "$DAILY_JOB" >"$box/result"
grep -q '重新保存.*05:30' "$box/result"
grep -q '下次计划 2026-07-17 04:30' "$box/result"
cmp "$box/old" "$tab"
(
    # 旧表冬季按 05:30 保存，夏季实际 04:30。只调整组件不能迁移任务时间。
    AGH_BIN=$box/agh AGH_UNIT=$box/agh.service
    touch "$AGH_BIN" "$AGH_UNIT"
    chmod 700 "$AGH_BIN"
    ui_toggle_confirm() { :; }
    daily_ensure '' cert
    daily_ensure
    cmp "$box/old" "$tab"
    daily_toggle 4 >"$box/toggle"
    grep -q '下次维护北京时间 04:30' "$box/toggle"
    daily_verify show
    [[ $(daily_checked_time) == 04:30 && $(daily_root_line) == "30 16 * * * /bin/bash $box/panel --daily" ]]
    daily_disable agh
    cmp "$box/old" "$tab"
    daily_toggle 4 >/dev/null
    daily_toggle 4 >/dev/null
    cmp "$box/old" "$tab"
    daily_verify show
)
echo 'PASS 旧表在夏令时重签、重装、切换维护开关和卸载单项时保留服务器时间'
schedule_prompt >"$box/result"
daily_verify current
[[ $(daily_checked_time) == 05:30 && $(daily_root_line) == '30 * * * * if '* ]]
xm_daily_status "$DAILY_JOB" >"$box/result"
grep -q '下次计划 2026-07-17 05:30' "$box/result"
day=2026-01-16
[[ $(daily_checked_time) == 05:30 ]]
echo 'PASS 旧表跨季可运行，按实际时间展示，原时间重新保存后始终按北京时间触发'

(
    source <(sed "s|/etc/cron|$box/cron|g" operations/audit.sh)
    audit_path() { :; }
    note() { echo "$*"; }
    issue() { exit 94; }
    notify_read() { bn_enabled=true bn_token=sample bn_custom='' bn_use_default=true; }
    notify_valid() { :; }
    notify_backend_state() { echo present; }
    service_paused() { return 1; }
    BARK_SERVICE=bark-server STATE_DIR=$box/audit tab=$box/audit/tab
    mkdir "$STATE_DIR"
    daily_load
    daily_json >"$STATE_DIR/daily.json"
    chmod 600 "$STATE_DIR/daily.json"
    daily_render 03:15 >"$tab"
    sed -i "3c15 14 * * * /bin/bash $box/panel --daily" "$tab"
    daily_require_components() { echo checked >>"$box/checks"; }
    daily_checked_time() { echo duplicate >>"$box/checks"; return 2; }
    next=$(daily_verify time inspect)
    [[ $(daily_summary "$next") == *'北京时间 03:15'* && $(audit_job_defaults 0 "$next") != *'整机默认北京时间'* ]]
    day=2026-07-16
    next=$(daily_verify time inspect)
    [[ $(daily_summary "$next") == *'北京时间 02:15'* && $(audit_job_defaults 0 "$next") == *'整机默认北京时间'* ]]
    [[ $(daily_summary '') == 每日维护未启用 && $(<"$box/checks") == $'checked\nchecked' ]]
)
echo 'PASS 自检复用已核实的下一次时间展示摘要和比对默认值，兼容旧表夏令时和停用状态'

check_next() {
    local utc_clock=$1
    [[ $(daily_checked_time) == "${2##* }" ]]
    xm_daily_status "$DAILY_JOB" >"$box/result"
    grep -Fq "下次计划 $2" "$box/result"
}
day=2026-03-08 server=America/New_York
daily_render 15:30 >"$tab"
sed -i "3c30 2 * * * /bin/bash $box/panel --daily" "$tab"
check_next 06:59 '2026-03-08 15:00'
check_next 07:00 '2026-03-09 14:30'
day=2026-10-25 server=Europe/Berlin
daily_render 08:30 >"$tab"
sed -i "3c30 2 * * * /bin/bash $box/panel --daily" "$tab"
check_next 00:10 '2026-10-25 08:30'
check_next 00:45 '2026-10-26 09:30'
check_next 01:10 '2026-10-26 09:30'
day=2026-10-03 server=Australia/Lord_Howe
daily_render 23:45 >"$tab"
sed -i "3c15 2 * * * /bin/bash $box/panel --daily" "$tab"
check_next 15:29 '2026-10-03 23:30'
echo 'PASS 固定小时旧表在跳时后立即补跑，回拨只按第一次执行，兼容半小时跳变'

# 模拟 cron 对转义百分号的处理，回拨时两次本地 01:30 只有一次匹配北京时间。
server=America/New_York
daily_render 14:30 >"$tab"
raw=$(daily_root_line)
guard=${raw#*\* \* \* \* }
guard=${guard//\\%/%}
for hour in 05 06; do
    stamp="2026-11-01 $hour:30 UTC"
    [[ $(TZ=$server command date -d "$stamp" +%H:%M) == 01:30 ]]
    /bin/sh -c "${guard/\/bin\/date//bin/date -d \"$stamp\"}"
done
[[ $(<"$box/events") == --daily ]]
server=Australia/Lord_Howe
daily_render 14:30 >"$tab"
[[ $(daily_root_line) == '0,30 * * * * if '* ]]
daily_verify
cp "$tab" "$box/half-hour"
echo 'PASS 夏令时回拨只执行一次，半小时夏令时覆盖两个候选分钟'

# 用相同分钟的固定偏移模拟夏令时退出采样窗口，避免依赖特定版本的时区数据库。
server=America/New_York
daily_render 14:30 >"$box/guarded"
cp "$box/guarded" "$tab"
server=Etc/GMT+4
daily_verify
[[ $(daily_checked_time) == 14:30 && $(daily_render 14:30 | tail -1) == "30 2 * * * /bin/bash $box/panel --daily" ]]
cmp "$box/guarded" "$tab"
cp "$box/half-hour" "$tab"
server=Etc/GMT-11
daily_verify
[[ $(daily_checked_time) == 14:30 ]]
server=Asia/Kolkata
daily_verify
[[ $(daily_checked_time) == 14:30 ]]
cmp "$box/half-hour" "$tab"
for minutes in 0 30; do
    sed "s/^0,30 /$minutes /" "$box/half-hour" >"$tab"
    if server=Australia/Lord_Howe daily_verify >/dev/null 2>&1; then exit 1; fi
done
server=Etc/GMT-11
for minutes in 0 30,0 30,30 0,30,30 0,15,30 1,31 15,30; do
    sed "s/^0,30 /$minutes /" "$box/half-hour" >"$tab"
    if daily_verify >/dev/null 2>&1; then exit 1; fi
done
for change in 's/^30 /31 /' 's/^30 /30,31 /' 's/系统软件包/Bark/' 's/14:30（/14:31（/' 's/--daily;/--daily extra;/'; do
    sed "$change" "$box/guarded" >"$tab"
    if daily_verify >/dev/null 2>&1; then exit 1; fi
done
echo 'PASS 偏移窗口收窄后沿用仍有效的北京时间任务，继续严格核对时间、命令和项目'

(
    # 模拟温哥华自 2026 年夏季起固定 UTC-7，不依赖时区数据库是否已记录该变更。
    server=America/Vancouver day=2028-07-01
    daily_cron() {
        TZ=$server python3 -I -c '
import runpy,time
clock=time.localtime
summer=time.mktime((2026,7,1,12,0,0,0,0,-1))
now=time.mktime((2028,7,1,12,0,0,0,0,-1))
time.time=lambda:now
time.localtime=lambda t=now:clock(min(t,summer))
runpy.run_path("tools/daily_plan.py")
' "$box/panel" "$@"
    }
    # 旧表在 UTC-8 时按 03:15 保存。历史偏移只用于认可原表，不改变新表的生成。
    daily_render 03:15 >"$box/current"
    grep -q '^15 12 ' "$box/current"
    sed 's/^15 12 /15 11 /' "$box/current" >"$tab"
    [[ $(xm_schedule_time) == 03:15 && $(daily_checked_time) == 02:15 ]]
    if daily_verify current >/dev/null 2>&1; then exit 1; fi
    schedule_prompt >"$box/result"
    cmp "$tab" "$box/current"
    for change in 's/^15 12 /15 10 /' 's/^15 12 /14 11 /' 's/--daily/--daily extra/'; do
        sed "$change" "$box/current" >"$tab"
        if daily_verify >/dev/null 2>&1; then exit 1; fi
    done
)
echo 'PASS 取消夏令时一年后仍核对固定小时旧表，重新保存按原北京时间生成新表'

server=America/New_York
daily_render 14:30 >"$box/valid"
for change in 's/系统软件包/Bark/' 's/14:30（/14:31（/' 's/^30 /31 /' 's/--daily;/--daily extra;/' '1iCRON_TZ=UTC'; do
    sed "$change" "$box/valid" >"$tab"
    if daily_verify >/dev/null 2>&1; then exit 1; fi
done
cat "$box/valid" "$box/valid" >"$tab"
if daily_verify >/dev/null 2>&1; then exit 1; fi
sed 's/^30 16 /30 18 /' "$box/old" >"$tab"
if daily_verify >/dev/null 2>&1; then exit 1; fi
echo 'PASS 拒绝开关与时间不一致、非标准命令、重复任务和自定义时区'

(
    server=UTC
    daily_os_only
    daily_json >"$STATE_DIR/daily.json"
    daily_render 05:30 >"$tab"
    touch "$box/runtime"
    if daily_verify >/dev/null 2>&1; then exit 1; fi
    if stuck=1 daily_commit 05:30 >/dev/null 2>&1; then exit 1; fi
    daily_commit 05:30
    daily_verify
    [[ ! -e $box/runtime ]]
)
echo 'PASS cron 临时自启不能通过检查，重新保存后核实持久启用'

(
    # 走实际的备份选择、计划读取、归档和替换流程，所有路径均在临时目录。
    source <(sed -e '/^@@file templates\/render_job_rotation.conf$/ {r templates/render_job_rotation.conf' -e 'd;}' \
        -e '/^@@file templates\/render_job_rotation_weekly.conf$/ {r templates/render_job_rotation_weekly.conf' -e 'd;}' system/rotation.sh)
    source tests/storage.sh
    cb_root() { printf '%s' "$box/live"; }
    ufw() { echo 'Status: inactive'; }
    server=UTC STATE_DIR=$box/live/etc/xray/manager tab=$box/legacy-tab
    mkdir -p "$STATE_DIR"
    daily_os_only
    daily_json >"$STATE_DIR/daily.json"
    chmod 600 "$STATE_DIR/daily.json"
    : >"$tab"
    printf '30 23 * * * root /bin/bash %s --scheduled\n' "$box/panel" >"$DAILY_JOB"
    cp "$DAILY_JOB" "$box/legacy"
    if cb_sysinfo system >/dev/null 2>&1; then exit 1; fi
    if daily_ensure '' proxy >/dev/null 2>&1; then exit 1; fi
    if CB_SKIP=1 daily_disable os >/dev/null 2>&1; then exit 1; fi
    original_policy=$(cb_policy)
    cb_engine policy-write "$(jq -c '.edit=false' <<<"$original_policy")" "$original_policy"
    if daily_ensure '' cert >/dev/null 2>&1; then exit 1; fi
    cb_engine policy-write "$original_policy" "$(cb_policy)"
    [[ ! -s $tab && $(jq -r .os "$STATE_DIR/daily.json") == true ]]
    cmp "$box/legacy" "$DAILY_JOB"
    echo '10 2 * * * root /bin/true' >>"$DAILY_JOB"
    if set_schedule 04:20 os >/dev/null 2>&1; then exit 1; fi
    [[ ! -s $tab && -s $DAILY_JOB ]]
    cp "$box/legacy" "$DAILY_JOB"
    set_schedule 04:20 os >"$box/result"
    jq -e '.metadata.parts.system.system.time=="07:30"' "$box/live/root/bak/components"/*/manifest.json >/dev/null
    [[ ! -e $DAILY_JOB && $(xm_schedule_time) == 04:20 ]]
    daily_verify
    : >"$tab"
    cp "$box/legacy" "$DAILY_JOB"
    CB_SKIP=1 set_schedule 04:25 os >"$box/result"
    [[ ! -e $DAILY_JOB && $(xm_schedule_time) == 04:25 ]]
    daily_verify
    : >"$tab"
    cp "$box/legacy" "$DAILY_JOB"
    if (lock_manager() { sed -i 's/^30 23 /10 10 /' "$DAILY_JOB"; }; schedule_prompt) >"$box/result" 2>&1; then exit 1; fi
    grep -q '原计划已被修改' "$box/result"
    [[ ! -s $tab && $(xm_schedule_time adopt) == 18:10 ]]
    cp "$box/legacy" "$DAILY_JOB"
    schedule_prompt >"$box/result"
    grep -q '07:30（北京时间）.*计划需要修复或合并' "$box/result"
    [[ ! -e $DAILY_JOB && $(xm_schedule_time) == 07:30 ]]
    daily_verify
    : >"$tab"
    sed 's/^30 23 /30 2 /' "$box/legacy" >"$DAILY_JOB"
    server=America/New_York day=2026-03-08 utc_clock=06:59
    [[ $(xm_schedule_time adopt) == 15:00 && $(utc_clock=07:00 xm_schedule_time adopt) == 14:30 ]]
    [[ $(server=Europe/Berlin day=2026-10-25 utc_clock=00:45 xm_schedule_time adopt) == 09:30 ]]
    schedule_prompt >"$box/result"
    [[ ! -e $DAILY_JOB && $(xm_schedule_time) == 15:00 ]]
    jq -es 'any(.[]; .metadata.parts.system.system.time=="15:00")' "$box/live/root/bak/components"/*/manifest.json >/dev/null
    daily_verify
)
echo 'PASS 接管旧表预填并备份原时间，兼容跳时与回拨，拒绝并发改动和绕过备份的隐式接管'
