#!/usr/bin/env bash
# 使用临时发行文件验证 Bash 调度。固定路径全部重定向，防护引擎和系统服务使用替身。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d /tmp/guard-integration.XXXXXXXX)
trap 'rm -rf -- "$box"' EXIT
mkdir "$box/root"
python3 -B build.py -o "$box/release" >/dev/null
sed -e '/^SELF=/d' -e '/^main "\$@"$/d' -e "s|/root/|$box/root/|g; s|/etc/|$box/etc/|g; s|/var/|$box/var/|g" \
    "$box/release" >"$box/test.sh"
# shellcheck source=/dev/null
source "$box/test.sh"
# shellcheck disable=SC2034  # 供上面加载的受测函数读取。
SELF=$box/test.sh WORK=$box
pinned=$box/root/config_xray.sh
[[ $STATE_DIR == "$box/etc/xray/manager" ]]
mkdir -p "$STATE_DIR"
cli_root() { :; }
cli_work() { :; }
lock_manager() { :; }
vps_engine() {
    if [[ $2 == preview && ${skip_preview:-} != 1 ]]; then echo change; return 0; fi
    printf '%s\n' "$*" >>"$box/engine"; }
cb_before() { printf '%s\n' "$*" >>"$box/backups"; }
stat() {
    if [[ $1 == -c && $2 == %u && $3 == "$pinned" ]]; then echo 0
    elif [[ $1 == -c && $2 == '%a %U:%G' && $3 == "$CONF" ]]; then echo '750 root:xray'
    elif [[ $1 == -c && $2 == '%a %U:%G' && $3 == "$STATE_DIR" ]]; then echo '700 root:root'
    elif [[ $1 == -c && $2 == '%a %U:%G' && $3 == "$STATE_DIR/settings.json" ]]; then echo '600 root:root'
    else command stat "$@"; fi
}
run_guard() {
    : >"$box/engine"
    local skip_preview=0
    if [[ $1 == preview ]]; then skip_preview=1; fi
    (main --guard "$@") >"$box/result" 2>&1
    [[ $(cat "$box/engine") == "guard $*" ]]
}
cb_before_setup system
[[ ! -e $box/backups ]]
run_guard sync
printf '{"installed":false}\n' >"$STATE_DIR/security.json"
cb_before_setup system
[[ $(cat "$box/backups") == 'install system' ]]
run_guard sync
[[ ! -e $pinned ]]
echo 'PASS standalone saved policy triggers setup backup, uninstalled sync does not pin'
printf '{"installed":true}\n' >"$STATE_DIR/security.json"
run_guard status --json
run_guard check
run_guard observe extra
[[ ! -e $pinned ]]
for op in observe enable install sync; do
    run_guard preview "$op"
    [[ ! -e $pinned ]]
    run_guard "$op"
    cmp -s "$SELF" "$pinned"
    [[ $(stat -c %a "$pinned") == 700 ]]
    chmod 0600 "$pinned"
    run_guard preview "$op"
    [[ $(stat -c %a "$pinned") == 600 ]]
    run_guard "$op"
    [[ $(stat -c %a "$pinned") == 700 ]]
    rm "$pinned"
done
echo 'PASS standalone guard CLI pins exact release, preview leaves files and permissions alone'
conflict() {
    : >"$box/engine"
    if (main --guard "$@") >"$box/result" 2>&1; then echo "unexpected success $*"; exit 1; fi
    [[ ! -s $box/engine ]]
}
echo 'older release' >"$pinned"
conflict preview observe
conflict enable
conflict sync
run_guard off
run_guard uninstall
[[ $(cat "$pinned") == 'older release' ]]
guard_call() { [[ $1 == validate ]]; }
if (guard_validate "$STATE_DIR/security.json") >"$box/result" 2>&1; then exit 1; fi
rm "$pinned"
ln -s "$SELF" "$pinned"
conflict install
[[ -L $pinned ]]
rm "$pinned"
mkdir "$pinned"
conflict observe
echo 'PASS conflicting version, link and directory rejected before changes, emergency disable stays usable'

# 保留真实诊断统计与菜单调度，只替换无关组件和依赖探测。
mkdir -p "$CONF" "${UNIT%/*}/nginx.service.d" "${SITE%/*}" "$WEB_DIR" "${ROTATE%/*}"
touch "$SITE" "$UNIT" "$ROTATE" "$NG_MAIN" "$WEB_DIR/index.html" \
    "${UNIT%/*}/nginx.service.d/override.conf" "${ROTATE%/*}/nginx" "${ROTATE%/*}/xray_manager_jobs"
echo '{}' >"$STATE_DIR/settings.json"
# shellcheck disable=SC2034  # 供上面加载的受测函数读取。
DOMAIN_STRATEGY=ForceIPv4 P_VIS=7413 P_TLS=7411 P_REAL=7412 BARK_SERVICE=bark-server
for fn in require_v2 xray_check nginx_check diagnose_inbounds logrotate_check job_rotation_status diagnose_jobs \
    cert_expiry_text cert_ready stack_fw_check health audit_structure host_audit daily_verify \
    daily_summary audit_job_defaults tuning_audit logrotate defaults stage_services \
    render_bark_site render_home render_ng_main render_ng_limit render_ng_rotate render_job_rotation; do
    eval "$fn() { :; }"
done
systemctl() { if [[ $1 == is-enabled && $2 != --quiet ]]; then echo enabled; fi; }
service_paused() { return 1; }
bark_site_removed() { return 1; }
bark_exists() { return 1; }
bark_managed() { return 1; }
managed_bark() { return 1; }
nginx() { echo "configuration file $SITE:"; }
save_state() { echo '{}' >"$1"; }
render_all() {
    save_state "$STAGE/settings.json"
    touch "$STAGE/unit" "$STAGE/rotate" "$STAGE/site.conf"
}
guard_call() { echo "$*" >>"$box/checks"; return "$guard_rc"; }
check_status() {
    local want=$1 count=$2 rc=0
    shift 2
    : >"$box/checks"
    ("$@") >"$box/result" 2>&1 || rc=$?
    [[ $rc == "$want" && $(wc -l <"$box/checks") == "$count" ]] ||
        { echo "$* expected $want/$count, got $rc/$(wc -l <"$box/checks")"; exit 1; }
    if ((count)); then grep -qx check "$box/checks"; grep -q 安全防护 "$box/result"; fi
}
rm "$STATE_DIR/security.json"
for mode in absent healthy failed; do
    want=0 count=1 guard_rc=0
    case $mode in
        absent) count=0 ;;
        healthy) echo '{"installed":true}' >"$STATE_DIR/security.json" ;;
        failed) guard_rc=1 want=3 ;;
    esac
    check_status "$want" "$count" service_action diagnose
    check_status "$want" "$count" service_action audit
    check_status "$want" "$count" main --check
    check_status "$want" "$count" main --audit
done
echo 'PASS menu and CLI diagnostics agree on absent, healthy and broken guard'
(
    guard_rc=0
    echo '{}' >"$STATE_DIR/initial.pending.json"
    [[ ! -e $STATE_DIR/config.pending-apply ]]
    for opt in --check --audit; do
        check_status 3 1 main "$opt"
        grep -q '初装未完成' "$box/result"
    done
    rm "$STATE_DIR/initial.pending.json"
    check_status 0 1 main --check
    check_status 0 1 main --audit
)
echo 'PASS 诊断和安装自检独立报告未完成初装，续装后恢复正常'

guard_call() {
    case $1 in
        preview) echo "${result_kind:-change}" ;;
        check) printf '%s\n' '暂未解析白名单域名  my-home.invalid' '安全防护配置核对通过' ;;
        status) echo '{"config":{"permanent":{"192.0.2.40":{}}}}' ;;
        *) printf 'commit %s\n' "$*" >>"$box/ops" ;;
    esac
}
guard_dispatch() { guard_call "$@"; }
cb_before() { printf 'save %s\n' "$*" >>"$box/ops"; [[ ${reject:-0} == 0 ]]; }
: >"$box/ops"
main --guard set notify interval 15m
main --guard allow add 192.0.2.2
main --guard ban ::ffff:192.0.2.40 5m
main --guard ban 192.0.2.41 5m
main --guard ban 192.0.2.42 permanent
result_kind=same main --guard set ssh limit 5 >/dev/null 2>&1
diff -u <(cat <<'EXPECTED'
save edit system
commit set notify interval 15m
save edit system
commit allow add 192.0.2.2
save edit system
commit ban ::ffff:192.0.2.40 5m
commit ban 192.0.2.41 5m
save edit system
commit ban 192.0.2.42 permanent
EXPECTED
) "$box/ops"
: >"$box/ops"
if reject=1 main --guard set notify login on; then exit 1; fi
[[ $(cat "$box/ops") == 'save edit system' ]]
reject=1 main --guard unban 192.0.2.40 2>"$box/warn"
grep -qx 'commit unban 192.0.2.40' "$box/ops"
reject=1 main --guard off 2>>"$box/warn"
grep -qx 'commit off' "$box/ops"
echo 'PASS CLI and menu backup scope, no-op, failure and emergency operations'

patrol_ports(){ :; }
patrol_xray(){ :; }
patrol_tls(){ :; }
patrol_space(){ :; }
patrol_run batch
[[ $PATROL_FAILED == 0 && $PATROL_REPORT == *白名单域名解析异常* && $PATROL_REPORT != *my-home.invalid* ]]
(main --check) >"$box/diagnose" 2>&1
(main --audit) >"$box/audit" 2>&1
grep -q '白名单域名解析异常' "$box/diagnose"
grep -q '白名单域名解析异常' "$box/audit"
echo 'PASS domain warning survives health, diagnostics and audit without leaking host names'
