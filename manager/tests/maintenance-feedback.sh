#!/usr/bin/env bash
# 只用本地临时目录和替身。无网络、无 systemd 变更、无实际签发或内核写入。
# shellcheck disable=SC2034,SC1090,SC1091,SC2317
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d /tmp/maintenance-feedback.XXXXXXXX)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL maintenance-feedback line $LINENO" >&2' ERR
python3 -B build.py -o "$box/panel" >/dev/null
source <(sed -e '/^main "\$@"/d; /^SELF=/d' \
    -e "s|/root/config_xray.sh|$box/panel|g;s|/root/log|$box/log|g;s|/run/lock|$box/lock|g;s|/etc/cron|$box/etc/cron|g" \
    -e "s|/proc/\\\$pid/|$box/proc/\\\$pid/|g;s|/sys/fs/cgroup|$box/cgroup|g" "$box/panel")
WORK=$box STATE_DIR=$box/state CERT_DIR=$box/cert UI_NOTICE=$box/notice
mkdir -p "$STATE_DIR" "$LOG_LINK_DIR" "$box/lock"
SELF=$box/panel
systemctl() { return 90; }
curl() { return 91; }
cb_before() { :; }
logger() { :; }
(
    mkdir -p "$box/etc/sysctl.d"
    tuning_root() { printf '%s/' "$box"; }
    tuning_can_write() { :; }
    tuning_snapshot() {
        if [[ $tune_case == snapshot ]]; then return 1; fi
        if [[ $tune_case == changed && -e $box/locked ]]; then echo '1024 1'; else echo '2048 2'; fi
    }
    lock_manager() { if [[ $tune_case == busy ]]; then die '管理任务正在执行'; fi; touch "$box/locked"; }
    cb_before() { [[ $tune_case != backup ]]; }
    tuning_base_apply() { echo base >>"$box/writes"; [[ $tune_case != base ]]; }
    tuning_tcp_apply() { echo tcp >>"$box/writes"; [[ $tune_case != tcp ]]; }
    for tune_case in busy backup changed snapshot base tcp pass; do
        : >"$box/writes"
        rm -f -- "$box/locked" "$UI_NOTICE"
        rc=0
        tuning_prompt <<<y >"$box/out" 2>&1 || rc=$?
        if [[ $tune_case == pass ]]; then [[ $rc == 0 ]]; else [[ $rc != 0 ]]; fi
        case $tune_case in
            base|tcp|pass) [[ -f $UI_NOTICE && $(<"$box/writes") == $'base\ntcp' ]] ;;
            *) [[ ! -s $box/writes ]] ;;
        esac
        if [[ $tune_case == busy ]]; then grep -q '管理任务正在执行' "$box/out"; fi
        if grep -q '服务安装继续' "$box/out"; then exit 1; fi
    done
    tune_case=backup
    tuning_prompt auto >"$box/out" 2>&1
    grep -q '服务安装继续' "$box/out"
    rm -f -- "$UI_NOTICE"
    tuning_prompt <<<n >"$box/out" 2>&1
    [[ ! -f $UI_NOTICE ]]
    grep -q '已取消' "$box/out"
)
echo 'PASS 调优锁忙、快照失败、确认期间变化、备份失败、分项失败、成功、取消与安装容错'
(
    lock_manager() { echo "${1:-write}" >>"$box/waits"; return 75; }
    batch_notice() { :; }
    notify_from_cron() { return 1; }
    rc=0; batch_run os menu >"$box/out" 2>&1 || rc=$?
    [[ $rc != 0 && $(<"$box/waits") == write && ! -e $LOG_LINK_DIR/update.log && -f $UI_NOTICE ]]
    for mode in daily os; do
        rc=0; batch_run "$mode" >"$box/out" 2>&1 || rc=$?
        [[ $rc == 75 ]]
    done
    [[ $(<"$box/waits") == $'write\n600\n600' ]]
)
echo 'PASS 菜单更新立即返回，不触发命令行和定时更新的 600 秒等待'
(
    os_kernel_check() { :; }
    host_plan() { :; }
    audit_path() { :; }
    ROTATE=$box/rotation
    # 模板由 audit_install 核对，主机状态只检查运行结果。
    render_job_rotation() { exit 90; }
    systemctl() {
        case $* in
            'is-active --quiet logrotate.timer') return 0 ;;
            'is-enabled logrotate.timer') echo enabled ;;
            'show -p Result --value logrotate.service') echo success ;;
            'show -p LastTriggerUSec --value logrotate.timer') date -u '+%a %F %T UTC' ;;
            *) return 1 ;;
        esac
    }
    note() { echo "$*"; }
    issue() { exit 2; }
    old=$STATE_DIR/daily.last new=$LOG_LINK_DIR/daily.skipped
    echo 'Bark 通知 发送失败，未确认受理' >"$old"
    touch -d '2 hours ago' "$old"
    [[ $(host_audit 0) == *上次定时通知未成功* ]]
    echo 'Bark 通知 服务已受理' >"$new"
    [[ $(host_audit 0) != *上次定时通知未成功* ]]
    echo 'Bark 通知 发送异常' >"$new"
    [[ $(host_audit 0) == *上次定时通知未成功* ]]
    touch -d '1 hour ago' "$new"
    touch "$LOG_LINK_DIR/daily.last.failed"
    [[ $(host_audit 0) == *通知回执保存失败* ]]
)
echo 'PASS 主机自检与任务历史共用最新结果，区分通知投递失败和回执保存失败'
(
    AGH_BIN=$box/agh AGH_UNIT=$box/agh.service BARK_BIN=$box/bark BARK_UNIT=$box/bark.service BARK_SITE=$box/notify.conf
    systemctl() {
        case $* in
            'is-active xray'|'is-active nginx') echo active ;;
            'is-active AdGuardHome'|'is-active bark-server') echo inactive; return 3 ;;
            *) return 1 ;;
        esac
    }
    service_paused() { [[ $1 == AdGuardHome && -f $AGH_UNIT ]]; }
    [[ $(notify_services) == '2 项服务运行中' ]]
    touch "$AGH_UNIT" "$BARK_SITE"
    [[ $(notify_services) == 'AdGuard Home 临时停止、Bark 未运行' ]]
    service_paused() { return 1; }
    [[ $(notify_services) == 'AdGuard Home 未运行、Bark 未运行' ]]
    xray_absent_for_apps() { :; }
    SITE=$box/notify.site NG_MAIN=$box/notify.nginx
    systemctl() { [[ $1 == is-active ]] || return 1; echo inactive; return 3; }
    [[ $(notify_services) == 'Nginx 未运行、AdGuard Home 未运行、Bark 未运行' ]]
    BARK_SITE=$box/absent
    [[ $(notify_services) == 'AdGuard Home 未运行' ]]
)
echo 'PASS 维护通知区分未安装、主动暂停和应运行却停止的可选服务'
(
    BARK_SERVICE=bark-server
    fixture_group=/system.slice/bark-server.service
    mkdir -p "$box/proc/9881" "$box/cgroup$fixture_group"
    echo 9881 >"$box/cgroup$fixture_group/cgroup.procs"
    echo bark-server >"$box/proc/9881/comm"
    echo '{"enabled":true,"token":"FakeTestKey123"}' >"$STATE_DIR/notify.json"
    systemctl() {
        case $* in
            'show -p MainPID --value bark-server') echo 9881 ;;
            'show -p ControlGroup --value bark-server') echo "$fixture_group" ;;
            'is-active --quiet bark-server') [[ $fault != stopped ]] ;;
            'start bark-server'|'restart bark-server') return 0 ;;
            *) return 90 ;;
        esac
    }
    id() { [[ $* == '-u bark-server' ]] && echo 988; }
    stat() { if [[ $* == *'/proc/9881' ]]; then echo bark-server; else command stat "$@"; fi; }
    readlink() {
        case $fault in
            direct|wrongpid|duplicate) echo "$BARK_BIN" ;;
            wrongexe) echo /usr/bin/other ;;
            *) return 1 ;;
        esac
    }
    ss() {
        local row='LISTEN 0 32768 127.0.0.1:8111 0.0.0.0:*'
        case $fault in
            direct) echo "$row users:((\"bark-server\",pid=9881,fd=8))" ;;
            wrongpid) echo "$row users:((\"bark-server\",pid=98810,fd=8))" ;;
            duplicate) printf '%s users:((pid=9881,fd=8))\n' "$row" "$row" ;;
            wronguid) echo "$row uid:9880 cgroup:$fixture_group" ;;
            wronggroup) echo "$row uid:988 cgroup:$fixture_group.other" ;;
            noowner) echo "$row" ;;
            restricted) echo "$row uid:988 ino:123 sk:ab cgroup:$fixture_group <-> cgroup:$fixture_group" ;;
            *) return 94 ;;
        esac
    }
    notify_from_cron() { :; }
    notify_services() { echo fake; }
    service_paused() { [[ $fault == paused ]]; }
    bark_exists() { [[ $fault != missing ]]; }
    bark_managed() { [[ $fault != missing ]]; }
    curl() {
        echo called >>"$box/push"
        jq -e '.device_key=="FakeTestKey123"' >/dev/null || return 90
        printf '{"code":200}\n200'
    }
    for fault in missing stopped wrongexe wrongpid duplicate wronguid wronggroup noowner restricted direct paused; do
        : >"$box/push"
        rm -f -- "$UI_NOTICE"
        m=0 g=0
        notify_action 3 <<<y >"$box/result" 2>&1 || m=$?
        v=$(notify_scheduled daily ok report test)
        guard_notify <<<'{"title":"test","body":"notice"}' || g=$?
        case $fault in
            direct|restricted) [[ $m == 0 && $g == 0 && $v == 服务已受理 && $(wc -l <"$box/push") == 3 && -f $UI_NOTICE ]] ;;
            paused) [[ $m == 0 && $g == 75 && $v == *暂停* && ! -s $box/push && ! -f $UI_NOTICE ]] ;;
            *) [[ $m != 0 && $g != 0 && $v == *发送失败* && ! -s $box/push ]] ;;
        esac
    done
    fault=restricted
    printf '9881\n9882\n' >"$box/cgroup$fixture_group/cgroup.procs"
    if bark_listener notify; then exit 1; fi
    service_pause_record() { :; }
    bark_wait() { [[ $fault != badhealth ]]; }
    bark_start 2>"$box/out"; grep -q '已启动' "$box/out"
    bark_restart 2>"$box/out"; grep -q '已重启' "$box/out"
    fault=badhealth
    if bark_restart 2>"$box/out" || [[ -s $box/out ]]; then exit 1; fi
)
echo 'PASS Bark 三种通知共用受管服务和监听归属检查，停用、假监听及健康失败不会报告成功'
(
    DOMAIN=test.invalid ACME=$box/acme/acme.sh WEB_DIR=$box/web BARK_SITE=$box/bark.conf P_TLS=0
    pending=$CERT_DIR/.acme/$DOMAIN record=$box/acme/${DOMAIN}_ecc
    mkdir -p "$record" "$pending" "$WEB_DIR/.well-known/acme-challenge"
    touch "$ACME" "$CERT_DIR/.acme/reload.lock" "$record/$DOMAIN.key"
    chmod 700 "$ACME"
    echo fake >"$CERT_DIR/fullchain.crt"
    cp "$CERT_DIR/fullchain.crt" "$record/fullchain.cer"
    nginx_check() { :; }
    cert_curve() { echo secp384r1; }
    cert_ready() { :; }
    verify_cert_pair() { :; }
    resume_cert_record() { :; }
    cert_archive_valid() { :; }
    run_checked() { :; }
    mark_cert_active() { :; }
    require_v2() { :; }
    cert_callbacks_ready() { :; }
    active_cert_domain() { echo "$DOMAIN"; }
    cert_record_matches() { :; }
    acme_field() {
        case $2 in
            Le_RealFullChainPath) echo "$pending/fullchain.crt" ;;
            Le_RealKeyPath) echo "$pending/private.key" ;;
            Le_ReloadCmd) echo "XRAY_CERT_DOMAIN=$DOMAIN /bin/bash $SELF --reload-cert" ;;
        esac
    }
    cert_expiry_text() { echo test; }
    cert_renew_epoch() { echo 1900000000; }
    nginx_cert_users() { echo @nginx; }
    agh_cert_users() { :; }
    check_cert_names() { :; }
    cert_served() { :; }
    acme_http_check() { :; }
    retained_http_only() { return 1; }
    managed_bark() { return 1; }
    systemctl() {
        if [[ $* == *cron* ]]; then echo "$*" >>"$box/cron"; return 1; fi
        [[ $* == 'is-active --quiet nginx' ]]
    }
    daily_none
    daily_json >"$STATE_DIR/daily.json"
    daily_commit() { if daily_enabled; then return 1; fi; }
    # 模拟尚无个人任务的 root，保留真实维护计划校验，不读取运行测试的用户任务。
    crontab() {
        [[ $* == -l ]] || return 90
        echo 'no crontab for root' >&2
        return 1
    }
    for DAILY_DEFER in 0 1; do
        issue_cert >"$box/result" 2>&1
        check_acme passive >"$box/result" 2>&1
        check_acme >"$box/result" 2>&1
        grep -q '已关闭 ACME 自动续期' "$box/result"
        [[ ! -e $box/cron ]]
    done
    DAILY_ACME=true
    daily_json >"$STATE_DIR/daily.json"
    if check_acme passive >"$box/result" 2>&1; then exit 1; fi
    grep -q '定时服务未运行' "$box/result"
    rm "$STATE_DIR/daily.json"
    systemctl() { [[ $* == 'is-active --quiet cron' || $* == 'is-active --quiet nginx' ]]; }
    for mode in passive direct; do
        if check_acme "$mode" >"$box/result" 2>&1; then exit 1; fi
        grep -q '无法确认 ACME 自动续期' "$box/result"
    done
    [[ ! -e $STATE_DIR/daily.json ]]
    echo 'PASS cron 运行但开关与任务同时缺失时，证书自检和独立检查均拒绝按默认值通过'
)
echo 'PASS 全部停用及延迟建计划时复用证书不启动 cron，启用续期后仍检测 cron'
