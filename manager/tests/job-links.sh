#!/usr/bin/env bash
# 只在临时目录模拟更新、证书和服务，不请求 CA、不发送通知、不调用主机重启。
# shellcheck disable=SC2034,SC1090,SC1091,SC2317
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
source core/settings.sh
box=$(mktemp -d /tmp/job-links.XXXXXXXX)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL job-links line $LINENO" >&2' ERR
source core/runtime.sh
source components/releases.sh
source components/bark.sh
source system/units.sh
source system/scheduler.sh
source operations/apply_state.sh
source operations/diagnostics.sh
source operations/history.sh
source operations/patrol.sh
source ui/overview.sh
SCRIPT_VERSION=v3-000000000000
source <(sed "s|/root/config_xray.sh|$box/panel|g" components/issuance.sh)
source <(sed "s|/root/log|$box/log|g;s|/run/lock|$box/lock|g;s|/usr/sbin/reboot|$box/never|g" operations/maintenance.sh)
STATE_DIR=$box/state WORK=$box CONF=$box/config CERT_DIR=$box/cert SHARE=$box/share LOG_LINK_DIR=$box/log
AGH_BIN=$box/agh AGH_UNIT=$box/agh.service BARK_BIN=$box/bark BARK_UNIT=$box/bark.service BARK_SERVICE=bark-server
SITE=$box/site NG_MAIN=$box/nginx BARK_SITE=$box/bsite UNIT=$box/xray.service XRAY=$box/xray ACME=$box/acme
mkdir -p "$STATE_DIR" "$CONF" "$CERT_DIR/.acme"
touch "$UNIT" "$AGH_UNIT" "$BARK_UNIT" "$SITE"
echo '{"DOMAIN":"old.test"}' >"$STATE_DIR/settings.json"
echo '{}' >"$CONF/01_reality_vision_443.json"
(
    STATE_DIR=$box/history LOG_LINK_DIR=$box/history
    mkdir "$STATE_DIR"
    log() { echo "$*"; }
    ui_row() { echo "$*"; }
    awk() { echo "${!#}" >>"$box/scans"; command awk "$@"; }
    file=$STATE_DIR/update.log
    stamp=2026-05-06T03:15:00+08:00
    printf '%s\n' "$stamp source=manual action=geo update=unchanged restart=none exit=0" \
        "$stamp source=scheduled action=all update=failed restart=none exit=1" >"$file.1"
    printf '%s\n' "$stamp source=scheduled action=core update=partial restart=pending exit=2" \
        "2026-05-05T20:00:00+08:00 source=manual action=core update=failed exit=1" >"$file"
    echo "$stamp source=scheduled action=core update=updated restart=ok exit=0" >"$STATE_DIR/maintenance.last"
    report=$(UI_VIEW=0 xm_last_maintenance "$file")
    [[ $(<"$box/scans") == "$(printf '%s\n' "$file.1" "$file" "$STATE_DIR/maintenance.last")" ]]
    [[ $report == *'Xray定时 source=scheduled'*'核心 已更新，Xray 已重启'*'Xray手动 source=manual'*'GeoIP 和 GeoSite 已是最新'* ]]
    rm "$STATE_DIR/maintenance.last"
    touch "$LOG_LINK_DIR/maintenance.last.manual.failed"
    report=$(UI_VIEW=1 xm_last_maintenance "$file")
    [[ $report == *'Xray 定时 2026-05-06 03:15:00 部分失败（退出码 2）'*'Xray 手动 最近结果保存失败'* ]]
)
echo 'PASS 维护历史单次扫描两种来源，保留轮转回退、同时间优先级和独立失败标记'
lock_manager() { :; }
logger() { :; }
systemctl() {
    case "$*" in
        'is-enabled '*)
            if [[ $2 == "${disabled:-}" ]]; then echo "$startup"; [[ $startup == enabled-runtime ]]
            else echo enabled; fi ;;
        'is-active xray') echo "${xr_state-inactive}"; [[ ${xr_state-} == active ]] || return 3 ;;
        'is-active nginx') echo active ;;
        'is-active --quiet cron'|'is-active --quiet nginx') : ;;
        'show -p MainPID --value xray') echo 0 ;;
        *) return 98 ;;
    esac
}
notify_from_cron() { return 1; }
batch_system() { batch_add '系统更新'; os_pending=1; }
batch_bark() { batch_add 'Bark 已核对'; }
os_job_step() { [[ $1 == 同步磁盘 ]]; }
os_reboot_arm() { :; }
os_reboot_finish() { echo "$1" >>"$box/reboots"; }
os_submit_reboot() { echo submit >>"$box/reboots"; }
batch_notice() { sent=1; echo "$PATROL_REPORT" >"$box/report"; }
patrol_ports() { [[ $fault != nginx ]]; }
patrol_xray() { :; }
patrol_tls() { :; }
cert_expiry_epoch() { echo 2000000000; }
cert_expiry_text() { echo '剩余 60 天'; }
guard_present() { return 1; }
patrol_space() { patrol_mark 磁盘 "$low"; }
bark_site_removed() { return 1; }
service_paused() { [[ $paused == "$1" ]]; }
patrol_agh() { [[ $fault != agh ]] && { [[ $paused != AdGuardHome ]] || [[ $1 == paused ]]; }; }
patrol_bark() { [[ $fault != bark ]] && { [[ $paused != bark-server ]] || [[ $1 == paused ]]; }; }
fault='' paused='' low=0
verify_reboot() {
    local scope=$1 wanted=$2 expected=$3 rc=0
    daily_os_only
    DAILY_AGH=$4 DAILY_BARK=$4
    daily_json >"$STATE_DIR/daily.json"
    : >"$box/reboots"
    batch_run "$scope" >"$box/run" 2>&1 || rc=$?
    [[ $rc == "$wanted" && $(<"$box/reboots") == "$expected" ]]
}
for mode in daily os; do
    for updated in false true; do
        for fault in agh bark; do
            verify_reboot "$mode" 2 cancel "$updated"
            grep -q '异常' "$box/report"
        done
        fault=''
        for paused in AdGuardHome bark-server; do
            verify_reboot "$mode" 0 submit "$updated"
            grep -q '临时停止' "$box/report"
        done
        paused=''
    done
done
echo '{"installed":true,"mode":"observe"}' >"$STATE_DIR/security.json"
for mode in daily os; do
    for disabled in xray nginx AdGuardHome bark-server cron vps-guard.service; do
        for startup in disabled enabled-runtime; do
            verify_reboot "$mode" 2 cancel false
            grep -q "$disabled 未确认开机自启" "$box/report"
        done
    done
    paused=AdGuardHome disabled=AdGuardHome verify_reboot "$mode" 2 cancel false
    disabled=''
done
echo '{"installed":true,"mode":"off"}' >"$STATE_DIR/security.json"
disabled=vps-guard.service verify_reboot os 0 submit false
rm "$STATE_DIR/security.json"
echo 'PASS 手动和定时重启均要求受管服务持久自启，包括临时停止的服务'
low=1 verify_reboot daily 2 submit false
rm "$AGH_UNIT" "$BARK_UNIT"
fault=agh verify_reboot os 0 submit false
echo '{"agh":true}' >"$STATE_DIR/stack.json"
fault=agh verify_reboot os 2 cancel false
rm "$STATE_DIR/stack.json"
touch "$BARK_SITE"
fault=bark verify_reboot os 2 cancel false
rm "$BARK_SITE"
echo 'PASS daily and manual reboot gates respect managed, paused and absent services'

# 即使组件清单也已丢失，已启用的项目仍必须报告失败。此时普通巡检允许组件不存在。
(
    source <(sed "s|/root/log|$box/log|g;s|/run/lock|$box/lock|g;s|/usr/sbin/reboot|$box/never|g" operations/maintenance.sh)
    batch_notice() { sent=1; echo "$1 $completed $failed $details" >"$box/report"; }
    daily_os_only
    DAILY_OS=false
    for item in DAILY_AGH DAILY_BARK; do
        printf -v "$item" true
        daily_json >"$STATE_DIR/daily.json"
        rc=0
        batch_run daily >"$box/run" 2>&1 || rc=$?
        [[ $rc == 2 && $(<"$box/report") == '失败 0 1 '*未安装* ]]
        printf -v "$item" false
    done
)
echo 'PASS 已启用的 AGH、Bark 维护项缺失时均计为失败'

# 握手和交付归档都正常时，保留的待处理标记也必须在两处报告。
DOMAIN=site.test P_TLS=0 WEB_DIR=$box/web
printf '#!/bin/sh\nexit 0\n' >"$ACME"
chmod 700 "$ACME"
echo panel >"$box/panel"
mkdir -p "$box/${DOMAIN}_ecc" "$WEB_DIR/.well-known/acme-challenge"
echo "$DOMAIN" >"$CERT_DIR/.acme/active"
echo dummy >"$CERT_DIR/fullchain.crt"
touch "$CERT_DIR/.acme/reload.lock"
cat >"$box/${DOMAIN}_ecc/$DOMAIN.conf" <<EOF
Le_RealFullChainPath='$CERT_DIR/.acme/$DOMAIN/fullchain.crt'
Le_RealKeyPath='$CERT_DIR/.acme/$DOMAIN/private.key'
Le_ReloadCmd='XRAY_CERT_DOMAIN=$DOMAIN /bin/bash $box/panel --reload-cert'
EOF
require_v2() { :; }
cert_ready() { [[ $fault != cert ]]; }
cert_record_matches() { :; }
active_cert_domain() { echo "$DOMAIN"; }
cert_renew_epoch() { date +%s; }
nginx_cert_users() { echo @nginx; }
agh_cert_users() { :; }
check_cert_names() { :; }
acme_http_check() { :; }
retained_http_only() { return 1; }
managed_bark() { return 1; }
cert_served() { :; }
notify_hash() { sha256sum "$1" | cut -d' ' -f1; }
cb_before() { :; }
acme_log=$box/acme.log batch_origin=定时 cert_restarted=0
for id in nginx xray agh; do
    case $id in nginx) name=Nginx ;; xray) name=Xray ;; agh) name='AdGuard Home' ;; esac
    marker=$CERT_DIR/.acme/$id.pending
    notify_hash "$CERT_DIR/fullchain.crt" >"$marker"
    if check_acme >"$box/diag" 2>&1; then exit 1; fi
    grep -q "$name 证书回调待重试.*4 → 4 → 2" "$box/diag"
    details='' failed=0 completed=0
    batch_acme
    [[ -s $marker && $failed == 1 && $details == *"$name 证书回调待重试"* ]]
    rm "$marker"
done
check_acme >"$box/diag" 2>&1
grep -q '本机检查通过' "$box/diag"
details='' failed=0 completed=0
batch_acme
[[ $completed == 1 && $failed == 0 ]]
echo 'PASS ACME diagnostics and maintenance both report each unfinished callback without clearing markers'

# 手动续期、站点诊断和巡检必须与定时维护识别相同的待处理回调。
(
    daily_verify() { :; }
    source components/acme.sh
    active_cert_domain() { echo "$DOMAIN"; }
    cert_record_matches() { :; }
    run_acme_checked() {
        echo attempted >>"$box/attempts"
        if [[ $sim == after ]]; then touch "$marker"; fi
        return "$renew_rc"
    }
    for id in nginx xray agh; do
        case $id in nginx) name=Nginx ;; xray) name=Xray ;; agh) name='AdGuard Home' ;; esac
        marker=$CERT_DIR/.acme/$id.pending
        for sim in before after; do
            for renew_rc in 0 2; do
                if [[ $sim == before ]]; then touch "$marker"; fi
                if (cert_renew) >"$box/renew" 2>&1; then echo "unexpected success $id $sim $renew_rc"; exit 1; fi
                grep -q "$name 证书回调待重试.*4 → 4 → 2" "$box/renew"
                [[ -f $marker ]] && ! grep -Eq '续期完成|暂未到' "$box/renew"
                if (cert_delivery_ready) >"$box/ready" 2>&1; then exit 1; fi
                grep -q "$name 证书回调待重试" "$box/ready"
                PATROL_REPORT=''
                patrol_run show >"$box/patrol" 2>&1
                [[ $PATROL_FAILED == 1 && $PATROL_REPORT == *"$name 证书回调待重试"* ]]
                rm "$marker"
            done
        done
    done
    sim=clean
    for renew_rc in 0 2; do (cert_renew) >"$box/renew" 2>&1; done
    grep -q 暂未到续期时间 "$box/renew"
    cert_delivery_ready
    patrol_run show >"$box/patrol" 2>&1
    [[ $PATROL_FAILED == 0 && $PATROL_REPORT != *回调* ]]
)
echo 'PASS 手动续期前后、诊断与巡检核对三类证书回调，跳过和恢复正常分支'

# 保留配置时仍要检查在用站点和证书。缺少卸载标记或残留单元时不可隐瞒故障。
rm "$UNIT"
echo removed >"$STATE_DIR/xray.removed"
site_cert_domain() { echo site.test; }
ui_row() { echo "$*"; }
ui_pad() { echo -n "$1 "; }
ui_color() { echo -n "$2"; }
ui_title() { :; }
ui_backup_brief() { echo 无; }
daily_checked_time() { return 1; }
stack_badges_collect() { OVERVIEW[bark_state]=absent OVERVIEW[bark_version]='' OVERVIEW[ufw_state]=inactive; }
stack_badges() { :; }
ui_entry_status() { echo '0/6 待检查'; }
ui_overview >"$box/home"
grep -q '入口.*Xray 已卸载' "$box/home"
grep -q 'site.test' "$box/home"
if grep -Eq '0/6|old.test' "$box/home"; then exit 1; fi
xm_service_report menu >"$box/menu"
grep -q 'Xray .*已卸载' "$box/menu"
grep -q 'Nginx 正常' "$box/menu"
[[ $(xm_service_report) == 'xray=removed nginx=active listen=nginx cert_disk=valid' ]]
for xr_state in active failed ''; do
    ui_overview >"$box/home"
    grep -q '入口.*Xray 卸载状态异常' "$box/home"
    if grep -q '已卸载' "$box/home"; then exit 1; fi
    if SITE=$box/no-site xm_service_report >"$box/fault"; then exit 1; fi
    grep -q 'listen=failed' "$box/fault"
    verify_reboot os 2 cancel false
    grep -q 'Xray 服务状态与卸载记录冲突' "$box/report"
done
unset xr_state
disabled=xray verify_reboot os 0 submit false
disabled=nginx verify_reboot os 2 cancel false
for fault in nginx cert; do
    if xm_service_report >"$box/fault"; then exit 1; fi
done
fault=''
touch "$UNIT"
if xm_service_report >"$box/fault"; then exit 1; fi
rm "$UNIT" "$STATE_DIR/xray.removed"
if xm_service_report >"$box/fault"; then exit 1; fi
echo 'PASS removed Xray has no stale listeners and does not hide Nginx, certificate or unexpected service failures'

# 使用真实管理锁和校验逻辑。模拟 cron、业务服务和重启，不运行外部程序更新或推送。
(
    source <(sed "s|/run/lock|$box/lock|g" core/lock.sh)
    source <(sed "s|/root/log|$box/log|g;s|/run/lock|$box/lock|g;s|/usr/sbin/reboot|$box/never|g" operations/maintenance.sh)
    source <(sed "s|/root/log|$box/log|g;s|/etc/cron|$box/cron|g" operations/history.sh)
    source <(sed -e '/^@@file tools\/daily_plan.py$/ {r tools/daily_plan.py' -e 'd;}' \
        -e "s|/etc/cron|$box/cron|g;s|/root/config_xray.sh|$box/panel|g" system/scheduler.sh)
    source operations/notification.sh
    source ui/schedule.sh
    ui_warn() { log "$*"; }
    mkdir -p "$box/lock" "$box/cron.d"
    touch "$UNIT"
    saved=$STATE_DIR/daily.last skipped=$LOG_LINK_DIR/daily.skipped
    events=$box/queue-events tab=$box/queue-tab lock=$box/lock/xray-manager.lock
    scenario=normal scheduled=1 pid=91 active=active
    notify_from_cron() { ((scheduled)); }
    notify_scheduled() { printf '%s\n' "$4" >"$box/notice"; printf '服务已受理'; }
    notify_status() { :; }
    notify_services() { echo '测试服务'; }
    crontab() { [[ $1 == -l ]] && cat "$tab"; }
    vps_engine() { [[ $1 == report ]] && python3 -IB -c 'import runpy; runpy.run_path("core/result.py")["render"]()'; }
    cb_scheduled() { echo backup >>"$events"; }
    fake_plan() {
        local DAILY_OS=$1 DAILY_BARK=$2 DAILY_XRAY=${4:-false} DAILY_AGH=false DAILY_ACME=false DAILY_GEO=false
        daily_json >"$STATE_DIR/daily.json"
        daily_render "$3" >"$tab"
    }
    flock() {
        [[ $* == '-w 600 9' ]] || exit 91
        case $scenario in
            time) fake_plan false true 04:00 ;;
            flags) fake_plan true false 03:15 ;;
            unrelated) echo '1 2 * * * /bin/true' >>"$tab" ;;
            remove) rm "$STATE_DIR/daily.json"; : >"$tab" ;;
            newer) echo 'newer receipt' >"$saved"; touch -d '+1 minute' "$saved"; fake_plan true false 03:15 ;;
        esac
        command flock -w 0.05 9
    }
    batch_bark() { echo bark >>"$events"; batch_add '已核对 Bark'; }
    batch_system() { echo system >>"$events"; os_pending=1; batch_add '软件包已变更'; }
    batch_xray_files() { action=core; restart=1; before_pid=$pid; core_state=version; core_delta='1 → 2'; outcome=updated; }
    xm_update_health() { [[ $active == active ]]; }
    patrol_ports() { echo "probe $active" >>"$events"; [[ $active == active ]]; }
    systemctl() {
        case $* in
            'is-enabled xray'|'is-enabled nginx'|'is-enabled cron') echo enabled ;;
            'is-active --quiet cron') [[ $fault != stopped ]] ;;
            'is-active cron'|'is-active crond') echo active ;;
            'is-active xray') echo "$active" ;;
            'is-active --quiet xray') [[ $active == active ]] ;;
            'is-active nginx') echo active ;;
            'show -p MainPID --value xray') echo "$pid" ;;
            'restart xray')
                if [[ $scenario == broken ]]; then active=failed; return 1; fi
                pid=92 ;;
            *) return 93 ;;
        esac
    }
    sleep() { :; }
    os_submit_reboot() { echo reboot >>"$events"; return 1; }
    run_daily() {
        local got
        scenario=$1
        : >"$events"; : >"$box/notice"
        trap - ERR
        set +e
        (set -Eeuo pipefail; batch_run) >"$box/run" 2>&1
        got=$?
        set -e
        trap 'echo "FAIL job-links line $LINENO" >&2' ERR
        if [[ $got != "$2" ]]; then echo "FAIL $scenario got $got expected $2"; exit 1; fi
    }
    (
        crontab() {
            case $1 in
                -l) cat "$tab" ;;
                -) cat >"$tab" ;;
                *) exit 93 ;;
            esac
        }
        fake_plan false true 03:15
        rm "$STATE_DIR/daily.json"
        cp "$tab" "$box/original"
        if daily_disable agh >"$box/blocked" 2>&1; then exit 1; fi
        grep -q -- '--schedule' "$box/blocked"
        for profile in cert proxy full; do
            if daily_ensure '' "$profile" >"$box/blocked" 2>&1; then exit 1; fi
            grep -q -- '--schedule' "$box/blocked"
        done
        run_daily missing 1
        [[ ! -s $events && ! -e $STATE_DIR/daily.json ]]
        cmp "$tab" "$box/original"
        grep -q '每日维护设置缺失' "$box/notice"
        for UI_VIEW in 0 1; do
            if job_status >"$box/status" 2>&1; then exit 1; else [[ $? == 1 ]]; fi
            grep -q -- '--schedule' "$box/status"
            grep -q '设置缺失.*中断' "$box/status"
            if grep -Eq '下次执行|下次计划|系统重启' "$box/status"; then exit 1; fi
        done
        echo 'PASS 计划开关丢失时拒绝擅自启用其他任务，保留原任务和失败回执'
        set_schedule 04:20 os >"$box/repaired" 2>&1
        daily_verify
        [[ $(xm_schedule_time) == 04:20 && $(daily_items) == 系统软件包 ]]
        cp "$tab" "$box/original"
        cp "$STATE_DIR/daily.json" "$box/flags"
        for fault in missing mismatch stopped; do
            case $fault in
                missing) : >"$tab" ;;
                mismatch) sed 's/系统软件包/其他项目/' "$box/original" >"$tab" ;;
                stopped) cp "$box/original" "$tab" ;;
            esac
            cp "$tab" "$box/before"
            for profile in cert proxy full; do
                if daily_ensure '' "$profile" >"$box/blocked" 2>&1; then exit 1; fi
                cmp "$tab" "$box/before"
                cmp "$STATE_DIR/daily.json" "$box/flags"
            done
        done
        fault=''
        daily_verify
        echo 'PASS 证书与整机安装不会重建缺失任务、修正冲突或启动已停用的 cron'
        daily_disable os
        daily_ensure '' cert
        daily_verify
        daily_edit_load
        if daily_enabled || [[ -s $tab ]]; then exit 1; fi
        job_status >"$box/status" 2>&1
        grep -q '已停用' "$box/status"
        rm "$STATE_DIR/daily.json"
        for UI_VIEW in 0 1; do
            job_status >"$box/status" 2>&1
            grep -q '请先在 5 → 3 启用所需项目' "$box/status"
        done
        daily_ensure '' cert
        daily_verify
        [[ $(xm_schedule_time) == 03:15 && $(daily_items) == 'ACME 证书按需续期' ]]
        echo 'PASS 显式重建只开启指定项，保留全关选择，新建证书计划只开启续期'
    )
    fake_plan false true 03:15
    daily_verify
    (
        echo '北京时间 2026-12-17 03:15:03  失败  核对计划与开关 中断' >"$saved"
        echo '2026-12-17T02:15:03+08:00 source=scheduled action=geo update=unchanged restart=none exit=0' >"$STATE_DIR/maintenance.last"
        for fault in duplicate invalid missing disabled orphan legacy stopped mismatch dependency; do
            fake_plan false true 03:15
            case $fault in
                duplicate) daily_render 04:15 >>"$tab"; hint='多个同类任务' ;;
                invalid) echo '{' >"$STATE_DIR/daily.json"; hint='每日维护设置格式错误' ;;
                missing) : >"$tab"; hint='未找到有效' ;;
                disabled) daily_none; daily_json >"$STATE_DIR/daily.json"; hint='所有项目已停用' ;;
                orphan)
                    rm "$STATE_DIR/daily.json"
                    printf '30 2 * * * /bin/bash %s --os-scheduled\n' "$box/panel" >"$tab"
                    hint='未合并' ;;
                legacy)
                    : >"$tab"
                    printf '30 2 * * * root /bin/bash %s --scheduled\n' "$box/panel" >"$DAILY_JOB"
                    hint='旧计划' ;;
                stopped) hint='cron 未运行' ;;
                mismatch) sed -i 's/Bark/其他组件/' "$tab"; hint='不一致' ;;
                dependency) hint='Bark 未安装' ;;
            esac
            for UI_VIEW in 0 1; do
                if job_status >"$box/status" 2>&1; then exit 1; else [[ $? == 1 ]]; fi
                grep -q "$hint" "$box/status"
                grep -q '核对计划与开关 中断' "$box/status"
                grep -q 'GeoIP 和 GeoSite' "$box/status"
                grep -Eq '当前服务|服务状态' "$box/status"
                if grep -Eq '下次执行|下次计划' "$box/status"; then exit 1; fi
            done
            if [[ $fault == legacy ]]; then rm "$DAILY_JOB"; fi
        done
        # 经实际菜单进入只读详情，保留失败历史并隐藏无法安全编辑的选项。
        (
            trap - ERR
            source ui/terminal.sh
            source ui/navigation.sh
            for reason in missing malformed; do
                fake_plan false true 03:15
                if [[ $reason == missing ]]; then rm "$STATE_DIR/daily.json"
                else echo '{' >"$STATE_DIR/daily.json"; fi
                daily_ui >"$box/menu" 2>&1 <<<$'1\n0'
                grep -q '核对计划与开关 中断' "$box/menu"
                grep -q '仅运行健康巡检' "$box/menu"
                if grep -Eq '设置统一维护时间|系统更新及按需重启' "$box/menu"; then exit 1; fi
            done
        )
        rm "$STATE_DIR/maintenance.last"
        fake_plan false true 03:15
    )
    echo 'PASS 计划、cron 或组件异常时任务详情保留非零退出码，开关丢失或损坏仍可从菜单查看历史'
    # cron 已派发任务，脚本开始读取计划前最后一个项目刚好被关闭。
    daily_none
    daily_json >"$STATE_DIR/daily.json"
    : >"$tab"
    run_daily normal 0
    [[ ! -s $events && ! -s $box/notice ]]
    echo 'PASS 每日维护已关闭时，迟到的定时任务不触发备份、更新、巡检或通知'
    fake_plan false true 03:15
    echo '北京时间 2026-12-17 03:15:03  成功  上次维护' >"$saved"
    touch -d '1 minute ago' "$saved"
    exec 7>"$lock"; command flock 7
    run_daily timeout 75
    exec 7>&-
    [[ ! -s $events && $(stat -c %a "$skipped") == 600 && $(ui_last_maintenance) == *失败 ]]
    grep -q '上次维护' "$saved"
    grep -q '管理锁等待超时.*退出码 75.*服务已受理' "$skipped"
    touch "$BARK_BIN" "$BARK_UNIT"; chmod 700 "$BARK_BIN"
    for UI_VIEW in 0 1; do job_status >"$box/status" 2>&1; grep -q 管理锁等待超时 "$box/status"; done
    rm "$BARK_BIN" "$BARK_UNIT"
    run_daily unrelated 0
    [[ $(ui_last_maintenance) == *成功 && $(daily_result_file) == "$saved" ]]
    grep -qx bark "$events"
    echo 'PASS 定时等锁超时以 75 退出，首页和任务页显示超时，下一轮成功自然取代'
    for op in time flags newer remove; do
        fake_plan false true 03:15
        rm -f -- "$skipped"
        run_daily "$op" 1
        [[ ! -s $events ]]
        grep -q '等待管理锁期间计划已变化' "$box/notice"
        case $op in
            time|flags) grep -q '计划已变化' "$skipped" ;;
            newer) [[ ! -e $skipped && $(<"$saved") == 'newer receipt' ]]; rm "$saved" ;;
            remove) [[ ! -e $skipped && ! -e $saved && ! -e $STATE_DIR/daily.json ]] ;;
        esac
    done
    echo 'PASS 等待时改时间或改项目均取消旧任务，不覆盖新结果，不重建已卸载的计划'
    for op in broken normal; do
        fake_plan true false 03:15 true
        run_daily "$op" 2
        [[ $(grep -c '^probe ' "$events") == 2 ]]
        grep -q '整机重启请求失败' "$box/notice"
        if [[ $op == broken ]]; then
            grep -q 'Xray 重启失败' "$box/notice"
            grep -q '3/4 通过' "$box/notice"
            grep -q '巡检 3/4 通过' "$saved"
        else
            grep -q '已重启 Xray' "$box/notice"
            grep -q '4/4 通过' "$box/notice"
        fi
    done
    echo 'PASS 整机重启被拒后，Xray 补应用成功与失败的通知及最近结果均使用最新巡检'
)
