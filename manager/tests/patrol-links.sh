#!/usr/bin/env bash
# 模拟分项卸载后的组件状态，核对健康巡检与重启前检查。
# shellcheck disable=SC2034,SC1091,SC2317
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
source core/settings.sh
box=$(mktemp -d "${TMPDIR:-/tmp}/patrol-links.XXXXXXXX")
trap 'rm -rf -- "$box"' EXIT
source components/releases.sh
source components/bark.sh
source components/reverse_proxy.sh
source system/units.sh
source <(sed -e '/^@@file tools\/daily_plan.py$/ {r tools/daily_plan.py' -e 'd;}' \
    -e "s|/etc/cron|$box/cron|g;s|/root/config_xray.sh|$box/panel|g" system/scheduler.sh)
source operations/apply_state.sh
source operations/diagnostics.sh
source operations/patrol.sh
source operations/maintenance.sh

STATE_DIR=$box UNIT=$box/xray.service XRAY=$box/xray CONF=$box/config CERT_DIR=$box/cert
WORK=$box
crontab() { [[ $1 == -l ]] && cat "$box/tab"; }
: >"$box/tab"
SITE=$box/site NG_MAIN=$box/nginx ACME=$box/acme BARK_SITE=$box/bark.conf
AGH_BIN=$box/agh AGH_UNIT=$box/agh.service AGH_CONF=$box/agh.yaml
BARK_BIN=$box/bark BARK_UNIT=$box/bark.service BARK_DATA=$box/data
echo removed >"$STATE_DIR/xray.removed"
paused='' xray_state=inactive
lock_manager() { :; }
ui_title() { :; }
ui_row() { echo "$*"; }
log() { echo "$*"; }
die() { exit 1; }
guard_present() { return 1; }
cb_engine() { echo '0|0|0|0|7|5GiB|0|-|0|0'; }
service_paused() { [[ $1 == "$paused" ]]; }
systemctl() {
    case "$*" in
        'is-enabled nginx'|'is-enabled AdGuardHome'|'is-enabled bark-server') echo enabled ;;
        'is-enabled cron') echo "${cron_enabled:-enabled}" ;;
        'is-active --quiet cron') [[ ${cron_active:-yes} == yes ]] ;;
        'is-active xray') echo "$xray_state"; [[ $xray_state == active ]] || return 3 ;;
        'is-active --quiet nginx') return 0 ;;
        'is-active --quiet AdGuardHome') [[ $paused != AdGuardHome ]] ;;
        *) return 1 ;;
    esac
}
agh_guard_unit() { [[ -f $AGH_UNIT ]]; }
agh_cert_users() { :; }
agh_runtime_check() { [[ -x $AGH_BIN ]]; }
agh_admin_data() { echo panel.example; }
agh_health() { [[ $DOMAIN == panel.example ]]; }
agh_check_as_user() { [[ -s $AGH_CONF ]]; }
nginx_check() { :; }
site_h3() { return 1; }
site_cert_domain() { echo panel.example; }
managed_bark() { [[ -f $BARK_SITE ]]; }
bark_managed() { [[ -x $BARK_BIN && -f $BARK_UNIT ]]; }
bark_version() { [[ -x $BARK_BIN ]]; }
bark_health() { [[ $paused != "$BARK_SERVICE" ]]; }
check_bark_listener() { :; }
curl() { echo '{"code":200,"message":"pong"}'; }
cert_served() { :; }

check() {
    local failed=$1 label=$2 rc
    # 不将巡检放入 if 或 ||，避免 Bash 忽略探针内部的 errexit。
    set +e
    (set -e; patrol_cli) >"$box/result" 2>&1
    rc=$?
    set -e
    patrol_run reboot >"$box/reboot" 2>&1
    if ((rc!=failed*3 || PATROL_CRITICAL!=failed || PATROL_FAILED!=failed)) ||
       [[ $failed == 1 && $PATROL_REPORT != *"$label"* ]] ||
       ! grep -Fq "$label" "$box/result"; then
        cat "$box/result" "$box/reboot" >&2
        echo "FAIL $label health=$rc reboot=$PATROL_REPORT critical=$PATROL_CRITICAL" >&2
        exit 1
    fi
}
check_bark_batch() {
    local failed=0 completed=0 details=''
    local -a batch_components=() batch_kinds=() batch_values=()
    [[ $(bark_status) == *"$2"* ]]
    batch_bark
    if ((failed!=$1 || completed!=1-$1)) || [[ $details != *"$2"* ]]; then
        echo "FAIL Bark 维护 failed=$failed completed=$completed $details" >&2
        exit 1
    fi
}

check 0 '1/1 通过'
(
    echo '{}' >"$STATE_DIR/settings.json"
    echo '{}' >"$STATE_DIR/initial.pending.json"
    check 1 '初装未完成'
    rm "$STATE_DIR/initial.pending.json" "$STATE_DIR/settings.json"
    check 0 '1/1 通过'
)
echo 'PASS 独立巡检和重启前检查均能发现仅剩的初装进度'
(
    daily_os_only
    daily_json >"$STATE_DIR/daily.json"
    daily_render 03:15 >"$box/tab"
    check_health() {
        local rc=0
        set +e
        (set -e; patrol_cli) >"$box/result" 2>&1
        rc=$?
        set -e
        [[ $rc == "$1" ]] && grep -q '每日维护计划' "$box/result" || { cat "$box/result"; exit 1; }
    }
    check_health 0
    cron_active=no check_health 3
    cron_enabled=enabled-runtime check_health 3
    sed -i 's/系统软件包/其他项目/' "$box/tab"
    check_health 3
    : >"$box/tab"
    check_health 3
    daily_none
    daily_json >"$STATE_DIR/daily.json"
    cron_active=no cron_enabled=disabled check_health 0
    daily_os_only
    daily_render 03:15 >"$box/tab"
    check_health 3
    rm "$STATE_DIR/daily.json"
    check_health 3
    for job in '--os-scheduled' '--acme-scheduled' '--scheduled'; do
        printf '00 3 * * * /bin/bash %s %s\n' "$box/panel" "$job" >"$box/tab"
        check_health 3
    done
    echo '15 4 * * * /bin/bash /root/auto_update.sh' >"$box/tab"
    check_health 3
    echo '15 4 * * * /bin/true' >"$box/tab"
    mkdir "$box/cron.d"
    echo '15 4 * * * root /bin/bash /root/auto_update.sh' >"$box/cron.d/old"
    check_health 3
    rm "$box/cron.d/old"
    check 0 '1/1 通过'
    mkdir -p "$CERT_DIR/.acme"
    echo sample >"$CERT_DIR/.acme/active"
    check_health 3
    grep -q '无法确认 ACME 自动续期' "$box/result"
    if (diagnose_jobs) >"$box/result" 2>&1; then exit 1; fi
    grep -q '无法确认 ACME 自动续期' "$box/result"
    daily_none
    daily_json >"$STATE_DIR/daily.json"
    check_health 0
    [[ $(diagnose_jobs) == *自动续期已关闭* ]]
    rm "$CERT_DIR/.acme/active" "$STATE_DIR/daily.json"
    echo 'PASS 受管证书缺少计划与开关时报错，明确停用续期和未接管时不误报'
    for item in XRAY GEO AGH BARK ACME; do
        daily_os_only
        printf -v "DAILY_$item" %s true
        daily_json >"$STATE_DIR/daily.json"
        daily_render 03:15 >"$box/tab"
        # 单个项目缺失不能阻断批处理对其他项目的核对。
        daily_verify
        check_health 3
        grep -q '未安装或安装不完整' "$box/result"
    done
    DAILY_XRAY=true DAILY_GEO=true DAILY_AGH=true DAILY_BARK=true
    daily_json >"$STATE_DIR/daily.json"
    daily_render 03:15 >"$box/tab"
    check_health 3
    [[ $(grep -c '未安装或安装不完整' "$box/result") == 4 ]]
    rm "$STATE_DIR/daily.json"
    : >"$box/tab"
)
echo 'PASS 巡检核对 cron、遗留任务和各项依赖，未配置或全关时无需启动 cron'
for xray_state in active failed activating ''; do
    check 1 'Xray 服务状态与卸载记录冲突'
done
xray_state=inactive
echo 'PASS Xray 卸载记录与服务状态冲突时，健康巡检失败并阻止更新后自动重启'
check_bark_batch 1 '未安装'
touch "$AGH_BIN"
chmod 700 "$AGH_BIN"
echo fixture >"$AGH_CONF"
check 1 'AdGuard Home'
touch "$AGH_UNIT"
check 0 'AdGuard Home 服务与解析'
paused=AdGuardHome check 0 'AdGuard Home 离线配置'
(
    source system/delivery.sh
    agh_cert_access_ready() { :; }
    cert_live_check() { :; } # 线上和磁盘指纹相同。
    cert_covers() { [[ $1 == "$CERT_DIR/fullchain.crt" && $2 == panel.example ]]; }
    for host in panel.example dns.example ''; do
        cat >"$AGH_CONF" <<EOF
tls:
  enabled: true
  server_name: "$host"
  certificate_path: $CERT_DIR/fullchain.crt
  private_key_path: $CERT_DIR/private.key
  port_dns_over_tls: 853
EOF
        users=$(agh_cert_users)
        if [[ $host == dns.example ]]; then
            check 1 'AdGuard Home 服务与解析'
            paused=AdGuardHome check 1 'AdGuard Home 离线配置'
            if (check_cert_names "$CERT_DIR/fullchain.crt" "$users"); then exit 1; fi
        else
            check 0 'AdGuard Home 服务与解析'
            paused=AdGuardHome check 0 'AdGuard Home 离线配置'
            check_cert_names "$CERT_DIR/fullchain.crt" "$users"
        fi
    done
)
echo 'PASS AGH 证书须覆盖显式服务域名，暂停时仍检查，不把回退探针当作 TLS 域名'
touch "$BARK_SITE"
check 1 'Bark'
check_bark_batch 1 '后端缺失'
echo '{"bark":false}' >"$STATE_DIR/stack.json"
check 1 'Bark'
check_bark_batch 1 '后端缺失'
rm "$BARK_SITE"
check 0 '2/2 通过'
check_bark_batch 1 '未安装'
echo '{"bark":true}' >"$STATE_DIR/stack.json"
check 1 'Bark'
check_bark_batch 1 '后端缺失'
rm "$STATE_DIR/stack.json"
touch "$BARK_BIN" "$BARK_UNIT"
chmod 700 "$BARK_BIN"
echo removed >"$STATE_DIR/bark-site.removed"
check 0 'Bark 本机后端'
rm "$STATE_DIR/bark-site.removed"
touch "$BARK_SITE"
check 0 'Bark 后端与反代'
paused=$BARK_SERVICE check 0 'Bark 离线配置'
echo 'PASS 健康巡检、重启前检查和每日维护能区分服务缺失、未安装、主动暂停和仅移除反代'
