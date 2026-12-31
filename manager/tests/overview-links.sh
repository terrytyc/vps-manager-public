#!/usr/bin/env bash
# 用离线样例核对首页、--status、组件菜单和维护历史。
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source core/settings.sh
source system/listeners.sh
source system/units.sh
source ui/overview.sh
SCRIPT_VERSION=v3-000000000000
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
SITE=$box/site CONF=$box
inbound=$CONF/06_tls_xhttp_standalone.json
settings=$box/settings.json

ss() {
    [[ $* == '-H -lntup' ]] || return 1
    printf x >>"$box/calls"
    local entry owner port proto
    for entry in xray:443 nginx:8444 xray:18081 xray:18082 nginx:8443 xray:23001 xray:23002 "${extra[@]}"; do
        IFS=: read -r owner port proto <<<"$entry"
        if [[ $proto == udp ]]; then printf 'udp UNCONN'; else printf 'tcp LISTEN'; fi
        printf ' 0 128 *:%s *:* users:(("%s",pid=1,fd=2))\n' "$port" "$owner"
    done
}
check() {
    local got ports
    local -a extra=("${@:2}")
    : >"$box/calls"
    read -r _ _ _ ports <<<"$(overview_settings "$settings")"
    got=$(ui_entry_status "$ports")
    [[ $got == "$1" && $(<"$box/calls") == x ]] || { echo "FAIL $* got $got"; exit 1; }
}

echo '{"P_VIS":"23001","P_REAL":"23002","P_TLS":"23003"}' >"$settings"
printf 'listen 23003 ssl;\ngrpc_pass grpc://127.0.0.1:18083;\n' >"$SITE"
echo '{"inbounds":[{"port":18083,"listen":"127.0.0.1","streamSettings":{"security":"none"}}]}' >"$inbound"
check '6/6 已监听' nginx:23003 xray:18083
check '5/6 待检查' nginx:23003
check '5/6 待检查' xray:18083
check '5/6 待检查' xray:23003 xray:18083

: >"$SITE"
echo '{"inbounds":[{"port":23003,"streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"alpn":["h2"]}}}]}' >"$inbound"
check '6/6 已监听' xray:23003
check '5/6 待检查' nginx:23003 xray:18083
echo 'listen 443 quic;' >"$SITE"
sed -i 's/"h2"/"h3"/' "$inbound"
check '4/6 待检查' xray:23003
check '6/6 已监听' xray:23003 xray:23003:udp nginx:443:udp
echo '{"P_VIS":0,"P_REAL":0,"P_TLS":0}' >"$settings"
check '3/3 已监听' nginx:443:udp
# 配置损坏时只降级对应字段，轻量模式不被误判为完整安装。
echo '{"version":2,"MODE":"light","DOMAIN":"target.example","SERVER_IP":"192.0.2.3","P_VIS":"0","P_REAL":"bad","P_TLS":"0"}' >"$settings"
read -r light host ip ports <<<"$(overview_settings "$settings")"
[[ $light == 1 && $host == target.example && $ip == 192.0.2.3 && -z $ports ]]
echo '{"DOMAIN":"two words","P_VIS":0,"P_REAL":"12345","P_TLS":0}' >"$settings"
read -r light host ip ports <<<"$(overview_settings "$settings")"
[[ $light == 0 && $host == 读取失败 && $ports == '0 12345 0' ]]
echo 'PASS 概览只降级损坏的端口或域名，保留有效信息'
echo 'PASS overview listener counts for proxied TLS, direct TLS, HTTP/3 and disabled ports'

(
    source operations/patrol.sh
    source components/releases.sh
    STATE_DIR=$box XRAY=$box/xray UNIT=$box/unit CERT_DIR=$box/cert
    echo '{"DOMAIN":"old.example"}' >"$settings"
    echo 'server_name live.example;' >"$SITE"
    validate_domain() { [[ $DOMAIN == *.example ]]; }
    bark_site_removed() { return 1; }
    bark_version() { echo v1.0.0; }
    bark_diagnose() { echo "$DOMAIN"; }
    managed_bark() { :; }
    cert_served() { echo "$3"; }
    [[ $(patrol_bark) == $'old.example\nold.example' ]]
    echo removed >"$STATE_DIR/xray.removed"
    [[ $(patrol_bark) == $'live.example\nlive.example' ]]
    [[ $(patrol_bark paused) == $'live.example\nlive.example' ]]
    rm "$SITE"
    mkdir -p "$CERT_DIR/.acme"
    echo acme.example >"$CERT_DIR/.acme/active"
    [[ $(patrol_bark) == $'acme.example\nacme.example' ]]
    rm "$CERT_DIR/.acme/active"
    [[ $(patrol_bark) == $'old.example\nold.example' ]]
    [[ $(patrol_bark paused) == $'old.example\nold.example' ]]
    # 只有站点与 ACME 记录都不存在时才可回退。异常文件和握手失败不能被掩盖。
    echo invalid >"$CERT_DIR/.acme/active"
    if patrol_bark >/dev/null; then exit 1; fi
    rm "$CERT_DIR/.acme/active"
    echo 'server_name invalid;' >"$SITE"
    if patrol_bark >/dev/null; then exit 1; fi
    rm "$SITE"
    cert_served() { return 1; }
    if patrol_bark >/dev/null; then exit 1; fi
    echo '{"DOMAIN":"invalid"}' >"$settings"
    if bark_site_domain >/dev/null; then exit 1; fi
)
echo 'PASS 卸载 Xray 后 Bark 优先使用保留站点或 ACME，仅在二者均缺失时用保存的域名核验 HTTPS'

(
    source ui/dns.sh
    STATE_DIR=$box AGH_BIN=$box/agh AGH_USER=mock
    touch "$AGH_BIN"; chmod 700 "$AGH_BIN"
    systemctl() { [[ $1 == is-active ]] || return 1; echo "$active_state"; [[ $active_state == active ]]; }
    service_paused() { [[ $1 == AdGuardHome && $paused == 1 ]]; }
    ui_color() { printf '%s' "$2"; }
    ui_row() { echo "$*"; }
    ui_warn() { echo "$*"; }
    log() { :; }
    agh_config_safe() { :; }
    agh_runtime_check() { :; }
    agh_show_version() { :; }
    agh_admin_data() { :; }
    active_state=inactive paused=1
    [[ $(service_badge AdGuardHome) == *临时停止* ]]
    summary=$(agh_admin_show 1)
    [[ $summary == *临时停止*恢复运行* && $summary != *未运行* ]]
    paused=0
    [[ $(service_badge AdGuardHome) == *未运行* && $(agh_admin_show 1) == *服务未运行* ]]
    active_state=failed paused=1
    [[ $(service_badge AdGuardHome) == *运行失败* ]]
    active_state=active
    [[ $(agh_admin_show 1) == *运行中*进程用户* ]]
)
echo 'PASS AdGuard Home 概览与 DNS 菜单区分主动暂停、未运行、失败及运行中'

(
    source operations/history.sh
    STATE_DIR=$box LOG_LINK_DIR=$box/log
    mkdir "$LOG_LINK_DIR"
    saved=$STATE_DIR/daily.last skipped=$LOG_LINK_DIR/daily.skipped flag=$LOG_LINK_DIR/daily.last.failed
    echo '北京时间 2001-01-01 01:01:01  成功  保存成功' >"$saved"
    touch -d 2001-01-01 "$saved"
    if xm_result_store daily.last ''; then exit 1; fi
    [[ -f $flag && ! -s $flag && $(ui_last_maintenance) == 记录保存失败 ]]
    touch -d 2001-01-02 "$flag"
    echo '北京时间 2001-01-03 01:01:01  失败  等锁超时' >"$skipped"
    touch -d 2001-01-03 "$skipped"
    [[ $(daily_result_file) == "$skipped" ]]
    if xm_result_store daily.last ''; then exit 1; fi
    [[ $flag -nt $skipped && $(ui_last_maintenance) == 记录保存失败 ]]
    xm_daily_status() { :; }
    xm_last_maintenance() { :; }
    xm_service_report() { :; }
    notify_status() { :; }
    ui_warn() { echo "$*"; }
    log() { echo "$*"; }
    summary=$(xm_job_status "$box/mock.log" "$box/mock.cron")
    [[ $summary == *保存失败*最后保存的整机维护记录*保存成功* && $summary != *等锁超时* ]]
    ui_title() { echo "$*"; }
    ui_row() { echo "$*"; }
    summary=$(UI_VIEW=1 xm_job_status "$box/mock.log" "$box/mock.cron")
    [[ $summary == *保存失败*最后保存的记录*保存成功* && $summary != *最近执行* ]]
    xm_install() { cp -- "$1" "$2"; }
    echo '北京时间 2001-01-04 01:01:01  成功  已恢复' >"$box/new"
    xm_result_store daily.last "$box/new"
    [[ ! -e $flag && $(ui_last_maintenance) == *成功 ]]
)
echo 'PASS 连续写入失败更新故障时间，概览和任务历史显示最新故障，下次保存成功清除提示'

(
    STATE_DIR=$box/reboot LOG_LINK_DIR=$box/reboot/log
    mkdir -p "$LOG_LINK_DIR"
    source <(sed "s|/proc/sys/kernel/osrelease|$box/running|g;s|/run/reboot-required|$box/required|g" operations/history.sh)
    source <(sed -n '/^os_boot_id() {/,/^}/p' system/upgrade.sh | sed "s|/proc/sys/kernel/random/boot_id|$box/boot|g")
    xm_daily_status() { :; }
    xm_last_maintenance() { :; }
    xm_service_report() { :; }
    notify_status() { :; }
    ui_title() { echo "$*"; }
    ui_row() { echo "$*"; }
    log() { echo "$*"; }
    saved=$STATE_DIR/daily.last marker=$STATE_DIR/reboot.target
    prior=11111111-1111-1111-1111-111111111111 now=22222222-2222-2222-2222-222222222222
    target=6.12.1+deb13-amd64
    line="北京时间 2026-12-01 03:15:58  待应用  软件包变更 2 项，待加载内核 $target，Geo 无变化，准备请求整机重启，Bark 通知 成功，巡检 10/10 通过"
    for scenario in active same-boot old-kernel prepared stale other-run other-target missing-target missing-request \
                    no-stamp legacy bad-boot required failed skipped; do
        echo "$line" >"$saved"
        echo "$target $prior submitted" >"$marker"
        echo "$now" >"$box/boot"
        echo "$target" >"$box/running"
        expected=待应用
        case $scenario in
            active) expected=已生效 ;;
            same-boot) echo "$prior" >"$box/boot" ;;
            old-kernel) echo "6.12-test" >"$box/running" ;;
            prepared) echo "$target $prior prepared" >"$marker" ;;
            other-target) echo "${line/$target/$target-extra}" >"$saved" ;;
            missing-target) echo "${line/，待加载内核 $target/}" >"$saved" ;;
            missing-request) echo "${line/，准备请求整机重启/}" >"$saved" ;;
            no-stamp) rm "$marker" ;;
            legacy) echo "$target" >"$marker" ;;
            bad-boot) echo invalid >"$box/boot" ;;
            required) touch "$box/required" ;;
            failed) echo "${line/待应用/部分失败}" >"$saved"; expected=部分失败 ;;
        esac
        touch -d '2026-12-01 03:15:58' "$saved"
        if [[ -f $marker ]]; then touch -d '2026-12-01 03:15:59' "$marker"; fi
        if [[ $scenario == stale ]]; then touch -d '2026-12-01 03:15:57' "$marker"; fi
        if [[ $scenario == other-run ]]; then touch -d '2026-12-01 03:16' "$STATE_DIR/os.last"; fi
        if [[ $scenario == skipped ]]; then
            echo "${line/待应用/失败}" >"$LOG_LINK_DIR/daily.skipped"
            touch -d '2026-12-01 03:16' "$LOG_LINK_DIR/daily.skipped"
            expected=失败
        fi
        [[ $(UI_COLS=80 ui_last_maintenance) == "12-01 03:15 $expected" ]]
        [[ $(UI_COLS=48 ui_last_maintenance) == "03:15 $expected" ]]
        for view in 0 1; do
            report=$(UI_VIEW=$view xm_job_status "$box/mock.log" "$box/mock.cron")
            if [[ $scenario == active ]]; then
                [[ $report == *待应用*整机重启后已生效* ]]
                [[ $(<"$saved") == "$line" && $(<"$marker") == "$target $prior submitted" ]]
            else [[ $report != *已生效* ]]; fi
        done
        rm -f -- "$STATE_DIR/os.last" "$box/required"
    done
)
echo 'PASS 重启后首页只在本轮目标内核已加载时显示已生效，任务详情保留历史并单列实际状态'

(
    source <(sed -e '/^@@file templates\/render_job_rotation.conf$/ {r templates/render_job_rotation.conf' -e 'd;}' \
        -e '/^@@file templates\/render_job_rotation_weekly.conf$/ {r templates/render_job_rotation_weekly.conf' -e 'd;}' system/rotation.sh)
    source tests/storage.sh
    cb_root() { printf '%s' "$box/store"; }
    mkdir -p "$box/store/root/bak"
    dir=$box/store/root/bak/components
    [[ $(ui_backup_brief) == 暂无 && ! -e $dir ]]
    touch "$dir"
    if ui_backup_brief; then exit 1; fi
    rm "$dir"
    ln -s "$box/missing" "$dir"
    if ui_backup_brief; then exit 1; fi
    rm "$dir"
    mkdir -m 700 "$dir"
    [[ $(ui_backup_brief) == 暂无 ]]
    mkdir -m 700 "$dir/20260402-040506.01234567"
    [[ $(ui_backup_brief) == '异常 1 个' ]]
)
echo 'PASS 恢复点概览区分尚未创建、空目录、路径异常和清单缺失'

(
    source ui/terminal.sh
    source ui/dashboard.sh
    source ui/site.sh
    source ui/speed.sh
    source system/host.sh
    source components/issuance.sh
    source <(sed '/^@@file /d' components/adguardhome.sh)
    source operations/history.sh
    source operations/apply_state.sh
    STATE_DIR=$box/overview LOG_LINK_DIR=$box/overview/log SHARE=$box/overview/share
    CERT_DIR=$box/overview/cert CONF=$box/overview/conf XRAY=$box/overview/xray
    AGH_BIN=$box/overview/agh ACME=$box/overview/acme
    mkdir -p "$LOG_LINK_DIR" "$SHARE" "$CERT_DIR/.acme" "$CONF"
    echo '{"DOMAIN":"panel.example","P_VIS":0,"P_REAL":0,"P_TLS":0}' >"$STATE_DIR/settings.json"
    echo '{}' >"$CONF/01_reality_vision_443.json"
    echo v20251218 >"$SHARE/geo_ver.txt"
    echo panel.example >"$CERT_DIR/.acme/active"
    echo fixture >"$CERT_DIR/fullchain.crt"
    echo 'VER=3.1.0' >"$ACME"; chmod 700 "$ACME"
    printf '%s\n' '#!/bin/sh' 'echo "AdGuard Home, version v0.107.55 (release)"' >"$AGH_BIN"
    chmod 700 "$AGH_BIN"
    declare -A OVERVIEW=()
    UI_COLOR_ON=1
    probe() { echo "$1" >>"$box/probes"; }
    nginx() { probe nginx; echo 'nginx version: nginx/1.28.0 (Ubuntu)' >&2; }
    systemctl() { probe "$2"; echo active; }
    bark_backend_state() { probe bark; echo absent; }
    ufw() { probe ufw; echo 'Status: active'; }
    daily_checked_time() { [[ $1 == inspect ]] || return 2; probe daily; echo 03:15; }
    daily_load() { DAILY_ACME=true; }
    ui_backup_brief() { probe backup; echo '3 个 · 1.2 MiB'; }
    xray_intentionally_absent() { probe absent; return 1; }
    openssl() { probe cert; echo 'notAfter=Jan  1 00:00:00 2001 GMT'; }
    config_apply_status() { echo 核对待办; }
    extra=()
    : >"$box/probes"
    for cols in 40 80; do
        cold=$(UI_COLS=$cols UI_ROWS=24 overview_render compact '正在刷新…')
        [[ $cold == *证书*待核对* && $cold != *未检测到有效日期* && ! -s $box/probes ]]
    done
    OVERVIEW[expiry]=''
    [[ $(overview_render) == *未检测到有效日期* ]]
    [[ $(website_nginx_action nginx-1) == *1.28.0* && $(agh_show_version "$AGH_BIN") == *v0.107.55* ]]
    jq() { if [[ ${!#} == "$STATE_DIR/settings.json" ]]; then echo read >>"$box/settings-reads"; fi; command jq "$@"; }
    overview_collect >"$box/silent"
    [[ $(<"$box/settings-reads") == read ]]
    unset -f jq
    [[ ! -s $box/silent && ${#OVERVIEW[@]} == 17 && ${OVERVIEW[expiry]} == 978307200 &&
       ${OVERVIEW[agh_version]} == v0.107.55 &&
       ${OVERVIEW[nginx_version]} == 1.28.0 && ${OVERVIEW[acme_state]} == active && ${OVERVIEW[ufw_state]} == active ]]
    (
        # 计划正常，仅其他组件缺失时，ACME 仍会执行。每次概览只检查一次计划。
        daily_checked_time() { [[ $1 == inspect ]]; echo checked >>"$box/plan-checks"; return "$plan_rc"; }
        plan_rc=3
        overview_collect
        [[ ${OVERVIEW[daily]} == 待核对 && ${OVERVIEW[acme_state]} == active && $(<"$box/plan-checks") == checked ]]
        plan_rc=2
        overview_collect
        [[ ${OVERVIEW[daily]} == 待核对 && ${OVERVIEW[acme_state]} == unknown ]]
        plan_rc=3
        daily_load() { DAILY_ACME=false; }
        overview_collect
        [[ ${OVERVIEW[acme_state]} == disabled ]]
        daily_load() { DAILY_ACME=true; }
        CERT_DIR=$box/no-active-cert
        overview_collect
        [[ ${OVERVIEW[acme_state]} == unknown ]]
    )
    for field in "${OVERVIEW[@]}"; do [[ ! $field =~ [[:cntrl:]] ]]; done
    : >"$box/probes"
    echo '北京时间 2001-01-01 01:02:03  成功  未展示的详情' >"$STATE_DIR/daily.last"
    wide=$(UI_COLS=80 UI_ROWS=32 overview_render '' '更新于 14:32:08')
    [[ $wide == *"$SCRIPT_VERSION"* ]]
    [[ $wide == *'组件状态  更新于 14:32:08'* && $wide == *$'\033['* && $wide == *'● 自动续期'* &&
       $wide == *'2001-01-01 08:00 北京时间，已过期'* && $wide == *'03:15（北京时间）'* &&
       $wide == *'01-01 01:02 成功'* && $wide != *未展示* && $wide != *核对待办* ]]
    echo '北京时间 2001-01-02 03:04:05  失败  未展示的详情' >"$STATE_DIR/daily.last"
    touch "$STATE_DIR/config.pending-apply"
    narrow=$(UI_COLOR_ON=0 UI_COLS=40 UI_ROWS=24 overview_render compact '正在刷新…')
    [[ $narrow == *'UFW'*'正在刷新…'* && $narrow != *$'\033['* && $narrow == *'03:04 失败'* &&
       $narrow == *'3个·1.2MiB'* && $narrow == *'核对待办'* && ! -s $box/probes ]]
    [[ $(cert_expiry_text "$((EPOCHSECONDS+216000))") == *'剩余 2 天' ]]
    [[ $(cert_expiry_text invalid) == '无有效证书' ]]
    if cert_expiry_text 'bad' >/dev/null; then exit 1; fi
    (
        touch "$CERT_DIR/.acme/"{nginx,xray,agh}.pending
        [[ $(overview_render) == *核对待办*'Nginx、Xray、AdGuard Home 证书回调待重试'* && ! -s $box/probes ]]
        rm "$CERT_DIR/.acme/"{nginx,xray,agh}.pending
        marker=$STATE_DIR/xray.pending-update
        invocation=1234567890abcdef1234567890abcdef
        mock_pid=123
        systemctl() {
            probe "$*"
            case $* in
                'show -p InvocationID --value xray') echo "$invocation" ;;
                'show -p MainPID --value xray') echo "$mock_pid"; [[ $mock_pid != error ]] ;;
                *) return 1 ;;
            esac
        }
        declare -A labels=([core]=Xray [geo]=Geo [both]='Xray 与 Geo')
        for kind in core geo both; do
            echo "$invocation $mock_pid $kind" >"$marker"
            [[ $(overview_render) == *"  ${labels[$kind]} 更新待生效" ]]
        done
        mock_pid=456
        report=$(overview_render)
        [[ $report != *待生效* && $report != *待重试* && -f $marker ]]
        mock_pid=error
        [[ $(overview_render) == *'Xray 更新记录待核对'* ]]
        echo invalid >"$marker"
        : >"$box/probes"
        [[ $(overview_render) == *'Xray 更新记录待核对'* && $(<"$box/probes") == absent ]]
        rm "$marker"
    )
    # 同步状态始终重新采集。查询失败不能据旧的结果宣称自动续期或防火墙已启用。
    ufw() { echo 'Status: active'; return 1; }
    daily_load() { DAILY_ACME=true; return 1; }
    printf 'bad\nversion\033[31m\n' >"$SHARE/geo_ver.txt"
    overview_begin() { [[ $1 == "$STATE_DIR" ]] || return 1; printf 100; }
    overview_store() {
        [[ $OVERVIEW_STARTED == 100 && ${OVERVIEW[ufw_state]} == unknown && ${OVERVIEW[acme_state]} == unknown &&
           ${OVERVIEW[geo]} == 待核对 ]] && touch "$box/stored"
        return 1
    }
    : >"$box/probes"
    ui_overview >"$box/live"
    [[ ! -e $box/stored && -s $box/probes ]]
    OVERVIEW_SAVE_LIVE=1 ui_overview >"$box/live"
    [[ -e $box/stored ]]
    grep -q 'UFW.*待核对' "$box/live"
    grep -q 'acme.sh.*待核对' "$box/live"
    rm "$box/stored"
    : >"$box/probes"
    overview_begin() { printf 200; return 1; }
    overview_store() { touch "$box/stored"; }
    OVERVIEW_SAVE_LIVE=1 ui_overview >"$box/live"
    [[ ! -e $box/stored && -s $box/probes ]]
    grep -q 'acme.sh.*待核对' "$box/live"
)
echo 'PASS 概览只采集 17 个无颜色字段，按当前屏宽、维护记录、证书时间和待办渲染，实时查询独立于缓存'
