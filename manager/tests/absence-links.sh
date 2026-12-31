#!/usr/bin/env bash
# 真实渲染配置并模拟分项卸载。所有程序、证书和 systemd 检查均在测试目录内替代。
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d /tmp/absence-links.XXXXXXXX)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL absence-links line $LINENO" >&2' ERR
python3 -B build.py -o "$box/candidate" >/dev/null
# shellcheck source=/dev/null
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/run/lock/xray-manager.lock|$box/manager.lock|g" \
    -e "s|/etc/default/ufw|$box/ufw-defaults|g" "$box/candidate")
WORK=$box STATE_DIR=$box/state CONF=$box/config UNIT=$box/unit XRAY=$box/xray
SITE=$box/site NG_MAIN=$box/nginx.conf CERT_DIR=$box/cert WEB_DIR=$box/www
ACME=$box/acme BARK_SITE=$box/bark AGH_CONF=$box/agh.yaml AGH_BIN=$box/agh
AGH_UNIT=$box/agh.service BARK_BIN=$box/bark-server BARK_UNIT=$box/bark.service
ROTATE=$box/logrotate.d/xray STAGE=$box
mkdir -p "$STATE_DIR" "$CONF" "$CERT_DIR/.acme" "$WEB_DIR" "${ROTATE%/*}"
render_home | cmp - templates/render_home.html
fixture_defaults() {
    defaults full 7413 7412 7411 /one /two/
    DOMAIN=panel.example ID=${fixture_id:-00000000-0000-4000-8000-000000000001} SID=aa
    PRIV=$(printf 'p%.0s' {1..43}) PUB=$(printf 'k%.0s' {1..43})
}
fixture_defaults
save_state "$STAGE/settings.json"
cp "$STAGE/settings.json" "$STATE_DIR/settings.json"
render_inbounds
render_outbound >"$CONF/z_direct_outbound.json"
echo "$PUB" >"$CONF/pubkey.txt"
render_site >"$SITE"
echo "$DOMAIN" >"$CERT_DIR/.acme/active"
# 这里模拟已接管且计划正常的证书，开关文件与下方 daily_load 替身保持一致。
daily_none
DAILY_ACME=true
daily_json >"$STATE_DIR/daily.json"
printf 'tls:\n  enabled: false\n  server_name: ""\n' >"$AGH_CONF"
touch "$ACME" "$AGH_BIN" "$BARK_BIN" "$AGH_UNIT" "$BARK_UNIT" "$BARK_SITE" "$NG_MAIN" "$UNIT" "$XRAY"
chmod 700 "$ACME" "$AGH_BIN" "$XRAY" "$BARK_BIN"
fault='' paused='' xr=active
lock_manager() { :; }
guard_present() { return 0; }
guard_health() { [[ $fault != guard ]]; }
logrotate_check() { [[ $fault != rotation ]]; }
job_rotation_status() { logrotate_check; }
daily_present() { return 0; }
daily_verify() { [[ $fault != jobs ]]; }
daily_load() { DAILY_ACME=true; }
svc_probe() { [[ $fault != "$1" ]]; }
service_paused() { [[ $paused == "$1" ]]; }
agh_cert_users() { :; }
agh_guard_unit() { [[ -f $AGH_UNIT ]]; }
agh_runtime_check() { svc_probe agh; }
agh_check_as_user() { svc_probe agh; }
agh_health() { [[ $DOMAIN == "${probe_domain:-panel.example}" ]] && svc_probe agh; }
bark_exists() { [[ -f $BARK_BIN ]]; }
bark_site_removed() { return 1; }
bark_diagnose() { [[ $DOMAIN == panel.example ]] && svc_probe bark; }
bark_version() { echo 1; }
managed_bark() { return 0; }
stack_fw_check() { svc_probe ufw; }
ufw() { exit 92; }
cert_expiry_text() { echo '剩余 60 天'; }
cert_ready() { [[ ${DOMAIN:-} == panel.example && $fault != cert ]]; }
cert_served() { svc_probe live; }
h3_socket() { [[ $1 == 443 && $2 == nginx ]] && svc_probe h3; }
ss() { if [[ $fault != socket ]]; then echo '"nginx"'; fi; }
nginx_check() { svc_probe nginx; }
systemctl() {
    case "$*" in
        'is-enabled nginx'|'is-enabled xray'|'is-enabled AdGuardHome'|'is-enabled bark-server'|'is-enabled cron') echo enabled ;;
        'show -p LoadState --value xray') echo "${load_state:-not-found}" ;;
        'show -p ActiveState --value xray') echo "$xr" ;;
        'show -p DropInPaths --value xray') echo "${overrides:-}" ;;
        'is-active xray') echo "$xr"; [[ $xr == active ]] ;;
        'is-active --quiet nginx') svc_probe nginx ;;
        'is-active --quiet cron') svc_probe jobs ;;
        'show -p NeedDaemonReload --value nginx') echo no ;;
        'is-active --quiet AdGuardHome') svc_probe agh ;;
        *) exit 92 ;;
    esac
}
xray_check() { [[ -x $1 && -f $UNIT ]]; }
health() { [[ $xr == active && -x $XRAY && -f $UNIT ]]; }
keypair() { [[ -x $XRAY ]]; }
node() { echo EXPORTED; }
qrencode() { :; }
check() {
    local wanted=$1 rc
    shift
    trap - ERR
    set +e
    (set -Eeuo pipefail; "$@") >"$box/result" 2>&1
    rc=$?
    set -e
    trap 'echo "FAIL absence-links line $LINENO" >&2' ERR
    if [[ ( $wanted == ok && $rc != 0 ) || ( $wanted == fail && $rc == 0 ) || $rc == 92 ]]; then
        echo "FAIL $* 期望 $wanted 返回 $rc" >&2
        tail -10 "$box/result" >&2
        exit 1
    fi
}
check_agh_domain() (
    local expected=$1
    unset DOMAIN
    xray_compare() { :; }
    cb_engine() { echo '0|0|0|0|7|5GiB|0|-|0|0'; }
    agh_health() { echo "$DOMAIN" >>"$box/queries"; [[ $DOMAIN == "$expected" ]]; }
    : >"$box/queries"
    check ok patrol_cli
    patrol_run reboot
    [[ $PATROL_FAILED == 0 && $PATROL_CRITICAL == 0 ]]
    check ok diagnose
    [[ $(<"$box/queries") == "$expected"$'\n'"$expected"$'\n'"$expected" ]]
    check_agh_actions "$expected"
)
check_agh_actions() (
    local expected=$1 DOMAIN=stale.example
    local -A CB_SVC=([cb_service_scope]=' agh ' [AdGuardHome]=pause)
    local -a CB_SVC_PARAMS=()
    systemctl() { [[ $* == 'is-active --quiet AdGuardHome' || $* == 'start AdGuardHome' || $* == 'restart AdGuardHome' ]]; }
    ui_report() { :; }
    ui_pause() { :; }
    yesno() { return 0; }
    service_pause_record() { :; }
    firewall_sync() { :; }
    agh_fix_permissions() { :; }
    agh_release_cert_access() { echo released >>"$box/actions"; }
    agh_ensure_cert_access() { exit 92; }
    cert_stamps() { exit 92; }
    agh_lookup() { echo "$1" >>"$box/actions"; }
    agh_health() { agh_lookup "$DOMAIN"; }
    : >"$box/actions"
    agh_admin_show 2 <<<'' >/dev/null
    agh_admin_show 3 >/dev/null
    agh_action service-1 2>/dev/null
    agh_action service-3 2>/dev/null
    cb_activate agh
    # 没有 TLS 证书使用者时仍核对恢复后的探针，不授予权限或写入证书交付记录。
    [[ $(<"$box/actions") == "$(printf '%s\n' "$expected" "$expected" "$expected" "$expected" released "$expected")" ]]
)
audit_fixture() {
    local AGH_BIN=$box/missing AGH_UNIT=$box/missing.service
    audit_path() { :; }
    audit_apps() { if ! svc_probe apps; then issue '保留应用异常'; fi; }
    ufw_audit() { :; }
    host_audit() { :; }
    daily_summary() { :; }
    audit_job_defaults() { :; }
    tuning_audit() { :; }
    logrotate() { :; }
    nginx() { printf '# configuration file %s:\n' "$SITE" "$BARK_SITE"; }
    cert_stamps() { :; }
    cert_curve() { echo secp384r1; }
    active_cert_domain() { echo panel.example; }
    check_acme() { [[ $P_TLS == 0 && $1 == passive ]] && cert_callbacks_ready && svc_probe acme; }
    audit_install
}
mkdir -p "$box/nginx.service.d"
render_ng_limit >"$box/nginx.service.d/override.conf"
render_ng_rotate >"${ROTATE%/*}/nginx"
render_job_rotation >"${ROTATE%/*}/xray_manager_jobs"
render_home >"$WEB_DIR/index.html"
render_ng_main >"$NG_MAIN"
render_bark_site >"$BARK_SITE"
# 独立启动的巡检、重启预检和诊断均应优先使用 AGH 自身域名，其次为当前站点。
check_agh_domain panel.example
grep -q 'Xray 配置' "$box/result"
printf 'tls:\n  enabled: false\n  server_name: resolver.example\n' >"$box/explicit.yaml"
AGH_CONF=$box/explicit.yaml check_agh_domain resolver.example
echo 'PASS AGH 巡检、菜单、启动、重启与恢复均优先使用自身域名，未指定时使用当前管理参数'
(
    # 重新勾选 Xray 走完整组件预览和提交，保留真实的反代渲染，外部安装与服务操作使用替身。
    source <(sed -n '/^bark_site_removed() {/,/^}/p' "$box/candidate")
    cp -r "$STATE_DIR" "$box/redeploy"
    STATE_DIR=$box/redeploy XRAY=$box/redeploy/xray UNIT=$box/redeploy/xray.service BARK_SITE=$box/redeploy/bark.conf
    install_read_components() { available=(0 0 1 1 1 "$has_backend"); ownership=$owner; }
    stack_plan_exists() { return 0; }
    install_candidate_check() { :; }
    check_domain_change() { :; }
    cb_before_setup() { touch "$box/backed-up"; }
    install_bark_ready() { :; }
    stack_pin() { :; }
    bootstrap() { :; }
    ensure_service_account() { :; }
    render_all() { :; }
    prepare_web() { :; }
    xray_check() { :; }
    ss() { :; }
    commit_config() {
        [[ -s $STAGE/unit ]] || exit 92
        if [[ -s $STAGE/bark.conf ]]; then cp "$STAGE/bark.conf" "$BARK_SITE"; fi
        touch "$box/committed"
    }
    ensure_log_links() { :; }
    job_rotation() { :; }
    issue_cert() { echo issue >"$box/cert-events"; cert_ready; }
    cert_ready() { echo ready >>"$box/cert-events"; [[ ${DOMAIN:-} == panel.example && $fault != cert ]]; }
    bark_install() { touch "$box/backend-installed"; }
    stack_flags() { :; }
    firewall_sync() { :; }
    config_apply_finish() { :; }
    yesno() {
        case $scenario in
            changed) echo removed >"$STATE_DIR/bark-site.removed" ;;
            reset) rm "$STATE_DIR/bark-site.removed" ;;
        esac
        return 0
    }
    for scenario in missing removed changed reset external add; do
        rm -f "$BARK_SITE" "$STATE_DIR/bark-site.removed" "$box/backed-up" "$box/committed" "$box/backend-installed"
        echo removed >"$STATE_DIR/xray.removed"
        has_backend=1 owner=managed choices=$'1\n9'
        if [[ $scenario == removed || $scenario == add || $scenario == reset ]]; then echo removed >"$STATE_DIR/bark-site.removed"; fi
        if [[ $scenario == external ]]; then owner=external; fi
        if [[ $scenario == add ]]; then has_backend=0 owner=none choices=$'1\n5\n9'; fi
        if [[ $scenario == changed || $scenario == reset ]]; then
            check fail install_flow components <<<"$choices"
            grep -q '编辑期间配置已变化' "$box/result"
            [[ ! -e $box/backed-up && ! -e $box/committed && ! -e $BARK_SITE ]]
            continue
        fi
        check ok install_flow components <<<"$choices"
        [[ -f $box/committed ]]
        if [[ $scenario == missing || $scenario == add ]]; then
            grep -q '补齐反向代理站点' "$box/result"
            cmp "$BARK_SITE" <(render_bark_site)
        else
            [[ ! -e $BARK_SITE ]]
            if grep -q '补齐反向代理站点' "$box/result"; then exit 1; fi
        fi
        if [[ $scenario == add ]]; then
            [[ -f $box/backend-installed && $(<"$box/cert-events") == $'issue\nready' ]]
        fi
    done
)
echo 'PASS 补装 Xray 时恢复意外丢失的受管 Bark 反代，保留主动移除和非受管后端，显式补装 Bark 仍可恢复反代'
rm "$AGH_UNIT"
check fail diagnose
grep -q '✗ AdGuard Home' "$box/result"
touch "$AGH_UNIT"
touch "$CERT_DIR/.acme/xray.pending"
check fail diagnose
grep -q 'Xray 证书回调待重试' "$box/result"
rm "$CERT_DIR/.acme/xray.pending"
check ok clients <<<$'5\n8\n1\n0'
[[ $(grep -c EXPORTED "$box/result") == 8 ]]
echo 'PASS 正常部署诊断和独立、共享、批量导出均可用'
(
    STATE_DIR=$box/flags AGH_BIN=$box/flags/agh AGH_UNIT=$box/flags/agh.service
    BARK_BIN=$box/flags/bark BARK_SITE=$box/flags/site
    mkdir "$STATE_DIR"
    flags=$STATE_DIR/stack.json
    ui_action_confirm() { :; }
    ui_report() { :; }
    bark_managed() { :; }
    bark_start() { echo start >>"$box/routes"; }
    bark_stop() { echo stop >>"$box/routes"; }
    bark_restart() { echo restart >>"$box/routes"; }
    bark_update() { echo update >>"$box/routes"; }
    bark_repair() { :; }
    bark_uninstall() { rm "$BARK_BIN"; }
    component_agh_managed() { :; }
    dns_agh_preflight() { :; }
    agh_remove() { rm "$AGH_BIN"; }
    cb_before() { :; }
    daily_disable() { :; }
    firewall_sync() { :; }
    touch "$BARK_BIN"
    echo '{"agh":true,"bark":false}' >"$flags"
    # AGH 意外丢失，Bark 启停和更新不应改写任一安装标记，修复仅更新 Bark。
    (
        bark_backend_brief() { :; }
        require_v2() { :; }
        cert_retry() { echo retry >>"$box/routes"; }
        check_acme() { echo inspect >>"$box/routes"; }
        cert_renew() { echo renew >>"$box/routes"; }
        agh_action() { echo "agh-$1" >>"$box/routes"; }
        check ok website_ui <<<$'5\n5\n6\n7\n8\n0\n4\n2\n3\n0\n0'
        check ok updates_manual_ui <<<$'4\n5\n6\n0'
        [[ $(paste -sd, "$box/routes") == start,stop,restart,update,retry,inspect,agh-update,update,renew ]]
    )
    echo 'PASS 站点管理、Bark 启停更新、ACME 回调诊断和手动更新按当前菜单直达'
    jq -e '.agh and (.bark|not)' "$flags" >/dev/null
    check ok stack_manage bark-4
    jq -e '.agh and .bark' "$flags" >/dev/null
    patrol_agh_expected
    check ok stack_uninstall_apps 0 1 0 0 <<<REMOVE
    jq -e '.agh and (.bark|not)' "$flags" >/dev/null
    # 反向检查：只操作 AGH，未选择的 Bark 即使程序和反代同时缺失也保留原记录。
    echo '{"agh":false,"bark":true}' >"$flags"
    touch "$AGH_BIN"; chmod 700 "$AGH_BIN"
    stack_flags 1 0
    jq -e '.agh and .bark' "$flags" >/dev/null
    check ok stack_uninstall_apps 1 0 0 0 <<<REMOVE
    jq -e '(.agh|not) and .bark' "$flags" >/dev/null
    bark_backend_required
    stack_flags 0 0
    bark_backend_required
    echo invalid >"$flags"
    check fail stack_flags 0 1
    [[ $(<"$flags") == invalid ]]
    rm "$flags"
    touch "$BARK_BIN"
    stack_flags 1 0
    jq -e '(.agh|not) and .bark' "$flags" >/dev/null
    stack_flags
    jq -e '(.agh|not) and .bark' "$flags" >/dev/null
    # 模拟预览后、拿锁时清单变坏。任何反代变更、修复、任务和备份都不能先执行。
    lock_manager() { echo '{"bark":true}' >"$flags"; }
    sync_bark() { exit 92; }
    bark_repair() { exit 92; }
    daily_disable() { exit 92; }
    cb_before() { exit 92; }
    cb_before_setup() { exit 92; }
    check_invalid_flags() {
        echo '{"agh":true,"bark":true}' >"$flags"
        check fail "$@" <<<REMOVE
        grep -q '组件清单异常' "$box/result"
        [[ $(<"$flags") == '{"bark":true}' ]]
    }
    touch "$AGH_BIN"
    check_invalid_flags stack_uninstall_apps 1 0 0 0
    check_invalid_flags stack_uninstall_apps 0 1 0 0
    [[ -f $BARK_BIN && -f $AGH_BIN ]]
    check_invalid_flags stack_manage bark-4
    rm "$BARK_BIN"
    check_invalid_flags stack_manage bark-4
    setup=0 any_add=1 any_remove=0 STAGE=''
    add=(0 0 0 0 0 1) drop=(0 0 0 0 0 0)
    begin_edit
    check_invalid_flags install_apply_plan
    any_add=0 any_remove=1 add[5]=0 drop[4]=1
    check_invalid_flags install_apply_plan
    # 同时核对两个组件时仍可重建异常清单，预检本身不写入。
    stack_flags 1 1 preflight
    [[ $(<"$flags") == '{"bark":true}' ]]
    stack_flags
    jq -e '(.agh|not) and (.bark|not)' "$flags" >/dev/null
)
echo 'PASS 附加组件日常启停、更新不改清单，单项安装卸载保留另一组件的缺失记录'
echo 'PASS 附加组件安装、修复、独立和组合卸载均在锁内变更前核对需保留的组件清单'
(
    STATE_DIR=$box/pending XRAY=$box/pending/xray UNIT=$box/pending/unit ROTATE=$box/pending/rotation
    mkdir "$STATE_DIR"
    pending=$STATE_DIR/config.pending-apply
    # 普通用户只模拟测试夹具的 root 归属，模式、链接计数和格式仍由实际逻辑检查。
    stat() {
        if [[ $* == "-c %a:%u:%h $pending" ]]; then command stat -c '%a:0:%h' "$pending"
        else command stat "$@"; fi
    }
    begin_edit() { :; }
    lock_edit() { :; }
    ui_report() { :; }
    cb_before() { :; }
    daily_present() { return 1; }
    daily_disable() { :; }
    xray_guard_remove() { :; }
    # 运行真实 firewall_sync，仅替代 UFW 命令及监听、端口和旧规则移除。
    printf '#!/bin/sh\nexit 92\n' >"$box/ufw"
    chmod 700 "$box/ufw"
    PATH=$box:$PATH
    ufw() {
        case $* in
            status)
                echo sync >>"$box/ufw-events"
                [[ $fault != ufw ]] || return 1
                if [[ $fault == inactive ]]; then echo 'Status: inactive'; else echo 'Status: active'; fi ;;
            'status numbered') printf 'Status: active\n[ 1] 7413/tcp ALLOW IN Anywhere # xray-manager-7413\n' ;;
            *) exit 92 ;;
        esac
    }
    ufw_ssh_ports() { if [[ $fault != no-ssh ]]; then echo 22; fi; }
    ufw_wanted() { :; }
    ufw_service_wanted() { [[ $1 == xray && $fault == no-settings ]]; }
    ufw_remove() { echo "$1" >>"$box/ufw-removed"; }
    systemctl() {
        case $* in
            'disable --now xray'|'daemon-reload') [[ ! -e $box/stop-failed ]] ;;
            'is-active xray') echo inactive; return 3 ;;
            'is-enabled nginx'|'is-enabled AdGuardHome'|'is-enabled bark-server') echo enabled ;;
            *) exit 92 ;;
        esac
    }
    patrol_ports() { :; }
    patrol_tls() { :; }
    patrol_bark() { :; }
    patrol_agh() { :; }
    remove_xray() {
        touch "$XRAY" "$UNIT" "$ROTATE"
        check "$1" uninstall_menu 1 0 0 1 0 0 0 0 0 0 0 <<<REMOVE
    }
    echo 'v1 0 restart keep none' >"$pending"
    touch "$box/stop-failed"
    remove_xray fail
    [[ $(<"$pending") == 'v1 0 restart keep none' ]]
    rm "$box/stop-failed"
    remove_xray ok
    [[ ! -e $pending ]]
    echo 'v1 0 restart keep existing' >"$pending"
    fault=ufw remove_xray fail
    [[ $(<"$pending") == 'v1 0 keep keep existing' ]]
    : >"$box/ufw-removed"
    for skip in no-ssh no-settings; do
        echo 'v1 0 restart keep existing' >"$pending"
        fault=$skip remove_xray ok
        [[ $(<"$pending") == 'v1 0 keep keep existing' && ! -s $box/ufw-removed ]]
    done
    echo 'v1 0 restart keep existing' >"$pending"
    fault=inactive remove_xray ok
    [[ ! -e $pending && ! -s $box/ufw-removed ]]
    echo 'v1 0 restart keep existing' >"$pending"
    remove_xray ok
    [[ ! -e $pending && $(<"$box/ufw-removed") == 7413/tcp ]]
    patrol_run reboot
    [[ $PATROL_CRITICAL == 0 && $PATROL_FAILED == 0 ]]
    echo 'v1 1 start reload full' >"$pending"
    remove_xray ok
    [[ $(<"$pending") == 'v1 1 keep reload full' ]]
    echo 'v1 0 keep restart existing' >"$pending"
    remove_xray ok
    [[ $(<"$pending") == 'v1 0 keep restart none' ]]
    echo 'v1 1 start reload existing' >"$pending"
    remove_xray ok
    [[ $(<"$pending") == 'v1 1 keep reload none' ]]
    echo 'v1 0 keep keep none' >"$pending"
    remove_xray ok
    [[ $(<"$pending") == 'v1 0 keep keep none' ]]
    echo invalid >"$pending"
    remove_xray ok
    [[ $(<"$pending") == invalid ]]
    # 组合卸载有未完成配置时仍拒绝，正常提交仅由外层同步一次。
    lock_edit() { exec 9>"$box/manager.lock"; flock -n 9; }
    cb_before_setup() { :; }
    STAGE='' setup=0 change=0 with_jobs=0 with_fw=0 with_tuning=0 has_saved=1
    any_remove=1 any_add=0 any_replace=0 include_site=0 remove_site=0 new_acme=0
    add=(0 0 0 0 0 0) drop=(0 1 0 0 0 0) replace=(0 0 0 0 0 0)
    plan_want=(0 0 1 1 1 1) remove_args=(core cron)
    check_domain_change() { :; }
    touch "$XRAY" "$UNIT" "$ROTATE"
    echo 'v1 0 restart keep existing' >"$pending"
    : >"$box/ufw-events"
    check fail install_apply_plan
    [[ $(<"$pending") == 'v1 0 restart keep existing' && -f $XRAY && ! -s $box/ufw-events ]]
    rm "$pending"
    echo '{"agh":true,"bark":true}' >"$STATE_DIR/stack.json"
    check ok install_apply_plan
    [[ ! -e $XRAY && $(<"$box/ufw-events") == sync ]]
)
echo 'PASS 分项卸载按实际进度取消 Xray 和已同步的 UFW 待办，保留其他动作、异常记录和组合卸载保护'
rm "$XRAY" "$UNIT"
xr=inactive
echo removed >"$STATE_DIR/xray.removed"
(
    STATE_DIR=$box/retained
    mkdir "$STATE_DIR"
    echo removed >"$STATE_DIR/xray.removed"
    jq '.DOMAIN="retired.example"' "$box/state/settings.json" >"$STATE_DIR/settings.json"
    check_agh_actions panel.example
    check ok audit_fixture
    grep -q '异常 0 项' "$box/result"
    cert_covers() { [[ $2 == panel.example || $2 == dns.example ]]; }
    check ok check_cert_names candidate $'@nginx\npanel.example\n@agh\ndns.example'
    check fail check_cert_names candidate $'@agh\nother.example'
    SITE=$box/no-site check ok check_cert_names candidate ''
    SITE=$box/no-site CERT_DIR=$box/no-cert check fail check_cert_names candidate ''
    cert_covers() { [[ $2 == retired.example ]]; }
    check fail check_cert_names candidate ''
    touch "$XRAY"
    check ok check_cert_names candidate ''
    rm "$XRAY"
)
echo 'PASS 证书核验使用保留站点或 ACME 域名，仍要求覆盖共享服务与未卸载的 Xray'
check ok service_action diagnose
grep -q 'Xray 已卸载' "$box/result"
grep -q 'Nginx' "$box/result"
grep -q '安全防护' "$box/result"
echo 'PASS 分项卸载 Xray 后保留配置，5 → 1 继续检查其余服务'
check ok audit_fixture
grep -q '异常 0 项' "$box/result"
check ok nodes_ui <<<$'0'
grep -q 'Xray 已卸载' "$box/result"
if grep -Eq '共享端口|二维码|重启 Xray|修改配置' "$box/result"; then exit 1; fi
xr=active check ok nodes_ui <<<$'0'
grep -q 'Xray 卸载状态异常' "$box/result"
for op in 1 2 3 4 5 6 7 8; do
    check fail export_clients "$op"
    grep -q '已卸载' "$box/result"
    if grep -q EXPORTED "$box/result"; then exit 1; fi
done
echo 'PASS 主动卸载后不显示活动入口或导出链接和二维码'
all_check() {
    local -A remove=([core]=1)
    local SHARE=$box/share BASE=$box
    ufw_ssh_ports(){ echo 22; }
    components_all_preflight
    [[ ${remove[core]} == 0 ]]
}
check ok all_check
xr=active check fail all_check
load_state=loaded check fail all_check
overrides='test' check fail all_check
for path in "$UNIT" "$ROTATE" "$XRAY"; do touch "$path"; check fail all_check; rm "$path"; done
mv "$STATE_DIR/xray.removed" "$box/missing"
check fail all_check
mv "$box/missing" "$STATE_DIR/xray.removed"
echo 'PASS 保留配置后继续整机卸载，仅跳过明确已移除且无残留的 Xray'
rm "$STATE_DIR/settings.json" "$CONF"/*.json
check fail all_check
unset DOMAIN TLS_PATH
check_agh_domain panel.example
SITE=$box/no-site CERT_DIR=$box/no-cert probe_domain=example.com check ok patrol_agh
SITE=$box/no-site CERT_DIR=$box/no-cert check_agh_actions example.com
echo 'PASS 移除 Xray 管理参数后 AGH 使用保留站点域名，无站点时用 example.com 检查 DNS'
(
    SITE=$box/retained-site CONF=$box/no-config
    nginx() { :; }
    nginx_preflight() { :; }
    for layout in h3 h2; do
        DOMAIN=panel.example TLS_PATH=/custom/path/ render_site "$layout" >"$SITE"
        check ok audit_fixture
        check ok uninstall_menu --preview site
        sed -i 's/18082/18099/g' "$SITE"
        check fail uninstall_menu --preview site
        grep -q '受管站点已自定义' "$box/result"
    done
    sed -n '1,/^}/p' "$SITE" | sed 's@return 301 [^;]*;@return 404;@' >"$box/http-only"
    SITE=$box/http-only check ok uninstall_menu --preview site
    echo 'server { }' >>"$box/http-only"
    SITE=$box/http-only check fail uninstall_menu --preview site
)
echo 'PASS 管理参数已移除后按原域名和路径核对 H2、H3 和 HTTP-01 站点，拒绝移除改过的模板'
check ok audit_fixture
for fault in apps jobs acme guard; do check fail audit_fixture; done
fault=''
cp "$SITE" "$box/site.saved"
sed -i 's/18082/18099/g' "$SITE"
check fail audit_fixture
grep -q '缺失或与生成结果不同' "$box/result"
sed -n '1,/^}/p' "$box/site.saved" | sed 's@return 301 [^;]*;@return 404;@' >"$SITE"
check ok audit_fixture
mv "$box/site.saved" "$SITE"
echo 'PASS 分项卸载安装自检保留站点模板、HTTP-01、应用、计划任务和证书检查'
(
    # 旧版一次卸载无标记，仅在受管后端和空闲系统状态均可确认时走保留组件检查。
    STATE_DIR=$box/legacy CONF=$box/no-conf SITE=$box/no-site BARK_SITE=$box/no-bark-site
    NG_MAIN=$box/no-nginx ACME=$box/no-acme
    mkdir "$STATE_DIR"
    bark_managed() { return 0; }
    check ok audit_fixture
    grep -q '核对保留组件' "$box/result"
    check fail xray_intentionally_absent
    check fail cb_xray_removed ''
    xr=active check fail audit_fixture
    load_state=loaded check fail audit_fixture
    bark_managed() { return 1; }
    check fail audit_fixture
)
echo 'PASS 旧版无标记受管后端可自检，未放宽恢复、单元冲突和非受管程序判定'
touch "$CERT_DIR/.acme/nginx.pending"
check fail diagnose
grep -q 'Nginx 证书回调待重试' "$box/result"
rm "$CERT_DIR/.acme/nginx.pending"
check ok diagnose
grep -q 'AdGuard Home' "$box/result"
grep -q 'Bark' "$box/result"
for paused in AdGuardHome bark-server; do check ok diagnose; grep -q '临时停止' "$box/result"; done
paused=''
for fault in nginx h3 socket cert live agh bark jobs rotation ufw guard; do check fail diagnose; done
fault=''
xr=active check fail diagnose
echo 'PASS 无分片或管理参数仍核对站点、证书和其余服务，区分临时停止及故障'
mv "$STATE_DIR/xray.removed" "$box/removed"
check fail diagnose
ln -s "$box/removed" "$STATE_DIR/xray.removed"
check fail diagnose
rm "$STATE_DIR/xray.removed"
echo invalid >"$STATE_DIR/xray.removed"
check fail diagnose
echo removed >"$STATE_DIR/xray.removed"
touch "$UNIT"
check fail diagnose
echo 'PASS 缺失或异常标记、残留服务单元不按主动卸载处理'

touch "$STATE_DIR/uninstalled.json"
finish_redeployment
[[ ! -e $STATE_DIR/uninstalled.json ]]
ln -s "$box/missing" "$STATE_DIR/uninstalled.json"
check fail finish_redeployment
[[ -L $STATE_DIR/uninstalled.json ]]
echo 'PASS 重装核验后清除整机卸载清单，路径异常时拒绝清除'
