#!/usr/bin/env bash
# 只测试维护收据和通知。服务、证书和程序更新均为替身，不连接外部服务。
# shellcheck disable=SC2034
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
source core/settings.sh
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL maintenance line $LINENO" >&2' ERR
for f in operations/history.sh operations/maintenance.sh; do
    # shellcheck source=/dev/null
    source "$f"
done
WORK=$box STATE_DIR=$box CONF=$box CERT_DIR=$box BARK_SERVICE=bark-server
mkdir "$box/.acme"
echo '{"DOMAIN":"example.test"}' >"$box/settings.json"
touch "$box/01_reality_vision_443.json"
vps_engine() {
    [[ $1 == report ]] || return 1
    python3 -IB -c 'import runpy; runpy.run_path("core/result.py")["render"]()'
}
log() { echo "$*" >>"$box/log"; }
xm_result_store() { ((store_ok)); }
xm_update_health() { ((health_ok)); }
cert_ready() { ((cert_ok)); }
xm_process_changed() { ((changed)); }
sleep() { :; }
systemctl() {
    case "$*" in
        'is-active --quiet xray') [[ $mock_xr == active ]] ;;
        'is-active xray') echo "$mock_xr" ;;
        'is-active nginx') echo active ;;
        'restart xray') ((restart_ok)) ;;
        'is-active bark-server') echo "$bark_state" ;;
        *) return 90 ;;
    esac
}
reset_case() {
    batch_components=() batch_kinds=() batch_values=() details='' batch_versions='' batch_start=$SECONDS
    batch_origin=定时 completed=0 failed=0 action=all outcome=partial DAILY_XRAY=true DAILY_GEO=true
    XM_CORE_RESULT='已更新 1 → 2' XM_GEO_RESULT=失败 core_state=version core_delta='1 → 2' geo_state=failed geo_delta=''
    pending_error='' pending_retry=0 cert_restarted=0 os_pending=0 restart=1 before_id='' update_rc=1
    mock_xr=active restart_ok=1 changed=0 health_ok=1 cert_ok=1 store_ok=1
}
apply_check() {
    batch_xray_apply "${1:-daily}"
    body=$(batch_summary push "$details")
    [[ $failed == 1 && $body == *'【异常详情】'* ]]
}
expect_failure() {
    [[ $details == *"$1"* ]]
    grep -Fxq "$1" <<<"$body"
}
no_restart_claim() {
    [[ $details$body != *'已重启 Xray'* && $details$body != *'Xray 已重启'* ]]
}

# 任一发布源失败，不能遮住另一项的重启后核验错误。证书与记录写入可独立失败。
for source in xray geo; do
    for cert in 0 1; do
        for store in 0 1; do
            reset_case
            if [[ $source == xray ]]; then
                core_state=failed XM_CORE_RESULT=失败 geo_state=version geo_delta='3 → 4' XM_GEO_RESULT='已更新 3 → 4'
            fi
            cert_ok=$cert store_ok=$store health_ok=0
            apply_check
            no_restart_claim
            expect_failure 'Xray 重启后核验异常'
            if [[ $source == xray ]]; then [[ $body == *'Xray 更新失败'* && $body == *'Geo　3 → 4'* ]]
            else [[ $body == *'Geo 更新失败'* && $body == *'Xray　1 → 2'* ]]; fi
            if ((!cert)); then expect_failure '部署证书无效'; else [[ $body != *'部署证书无效'* ]]; fi
            if ((!store)); then expect_failure 'Xray 维护结果保存失败'; else [[ $body != *'维护结果保存失败'* ]]; fi
        done
    done
done
reset_case; apply_check
[[ $body == *'Geo 更新失败'* && $body == *'服务　已重启 Xray'* && $body != *核验异常* ]]
(
    reset_case
    unset batch_origin
    cert_ok=0
    : >"$box/log"
    if batch_xray_apply manual; then exit 1; else [[ $? == 2 ]]; fi
    [[ $(<"$box/log") == *'部署证书无效，已重启 Xray'* && $(<"$box/log") != *'source='* ]]
    [[ $(<"$box/last") == *'source=manual'*'restart=ok'*'listen=ok cert_disk=invalid exit=2'* ]]
)
reset_case; changed=1 health_ok=0; apply_check
expect_failure 'Xray 重启后核验异常'; no_restart_claim
reset_case; restart=0 cert_restarted=1 health_ok=0; apply_check
expect_failure 'Xray 重启后核验异常'; no_restart_claim
reset_case; restart=0 outcome=failed core_state=failed XM_CORE_RESULT=失败 health_ok=0; apply_check
expect_failure '服务核验异常'
[[ $body == *'Geo 更新失败'* && $body == *'Xray 更新失败'* ]]
echo 'PASS release failures, restart verification, certificate and receipt errors'

reset_case; restart_ok=0; apply_check
expect_failure 'Xray 重启失败，更新待应用'; no_restart_claim
reset_case; mock_xr=inactive; apply_check
expect_failure 'Xray 服务未运行'; no_restart_claim
reset_case; apply_check hold
expect_failure '巡检未通过，Xray 更新待应用'; no_restart_claim
reset_case; touch "$box/.acme/xray.pending"; apply_check; rm "$box/.acme/xray.pending"
expect_failure 'Xray 证书回调待重试'; no_restart_claim
reset_case; pending_error='待应用记录异常'; apply_check
expect_failure '待应用记录异常'; no_restart_claim
reset_case; os_pending=1; apply_check
[[ $body == *'Xray 随整机重启生效'* ]]; no_restart_claim
echo 'PASS stopped, pending, failed and deferred application'

bark_exists() { :; }
bark_managed() { :; }
bark_running() { [[ $bark_state == active ]]; }
bark_health() { :; }
bark_version() { cat "$box/bark"; }
bark_update() { echo "$candidate" >"$box/bark"; }
for bark_state in active inactive; do
    reset_case
    echo v1 >"$box/bark"
    candidate=v1
    batch_bark
    batch_summary unchanged "$details"
    [[ $(batch_summary push "$details") == *'无变化　Bark'* ]]
    if [[ $bark_state == inactive ]]; then [[ $details == *保持停止* ]]; fi
done
reset_case; bark_state=inactive candidate=v2; batch_bark
if batch_summary unchanged "$details"; then exit 1; fi
[[ $(batch_summary push "$details") == *'Bark　v1 → v2，保持停止'* ]]
echo 'PASS inactive Bark counts as unchanged only if no upgrade occurred'
[[ $(batch_summary push "$details") != *'【健康巡检】'* ]]
PATROL_REPORT='3/4 通过 · 异常 服务 · 策略 只读'
[[ $(batch_summary push "$details") == *$' 秒\n\n【健康巡检】\n巡检　3/4 通过\n未通过　服务' ]]
echo 'PASS 巡检标题、间隔和异常条目仅在有巡检结果时显示'
