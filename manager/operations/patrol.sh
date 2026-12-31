# 一次备份只算一个恢复点，按组件统计的副本数不能相加当作恢复点数。
cb_point_summary() {
    printf '%s 个（自动 %s，手动 %s）' "$(($1+$2))" "$2" "$1"
}
# 空间页另外核验系统包，完整性巡检逐包校验。
cb_ui_space() {
    local raw manual mb auto ab keep free low sysfree syslow bad parts item UI_LABEL_WIDTH=10
    local usable used retained held
    if ! raw=$(cb_engine space); then
        ui_warn '暂时无法统计备份空间，请检查目录与权限。'
        return 0
    fi
    IFS='|' read -r manual mb auto ab keep free low sysfree syslow bad parts usable used retained held <<<"$raw"
    if ((bad)); then
        ui_warn "有 $bad 个恢复点异常，请在 6 → 3 核对。"
    else
        ui_row 恢复点 "$(cb_point_summary "$manual" "$auto")"
        ui_row 占用空间 "自动 $ab" "手动 $mb"
    fi
    if ((usable+retained)); then
        ui_row 系统设置 "可恢复 $usable 份（$used）" "仅供核对 $retained 份（$held）"
        if ((!usable)); then ui_warn '没有可自动恢复的系统设置副本，请核对计划和维护日志轮转规则。'; fi
    fi
    ui_row 可用空间 "$free" '备份所在分区'
    if [[ $sysfree != - ]]; then ui_row 系统分区 "$sysfree" '可用'; fi
    if ((low || syslow)); then ui_warn '可用空间低于 10% 或不足 1 GiB，请检查磁盘。手动备份不会自动删除。'; fi
    printf '\n'
    if ((keep)); then ui_row 自动备份 "每个组件保留最近 $keep 份" '受保护的副本可额外保留'
    else ui_warn '备份策略读取失败，请在 6 → 4 核对。'; fi
    if ((auto && !bad)); then
        UI_LABEL_WIDTH=14
        for item in $parts; do
            ui_row "$(cb_ui_name "${item%:*}")" "${item#*:} 份"
        done
        printf '  一个恢复点可包含多个组件。\n'
    fi
}
# 巡检与更新共用外层管理锁。每项独立执行，失败不跳过后续检查。
patrol_mark() {
    local label=$1 rc=$2
    patrol_count=$((patrol_count+1))
    if ((rc)); then
        PATROL_FAILED=$((PATROL_FAILED+1))
        patrol_errors+="${patrol_errors:+、}$label"
        log "  ✗ $label"
    elif [[ $patrol_mode == show ]]; then
        printf '  ✓ %s\n' "$label"
    fi
}
patrol_probe() {
    local label=$1 rc probe=$2 callbacks note=''
    shift
    set +e
    if [[ $probe == patrol_agh ]]; then
        note=$(set -Eeuo pipefail; "$@" 2>/dev/null)
        rc=$?
    else
        (set -Eeuo pipefail; "$@") >/dev/null 2>&1
        rc=$?
    fi
    set -e
    # 只转述固定提示，不把探针原始输出带入日志或通知。
    if [[ $rc == 0 && $note == '提示 本机 DNS 已应答，'* ]]; then
        # 只能证明本机服务有应答。保留提示，不计为已验证通过或服务故障。
        patrol_count=$((patrol_count+1))
        patrol_unverified=$((${patrol_unverified:-0}+1))
        patrol_notes+=' · 本机 DNS 已应答，未验证实际分流规则'
        if [[ $patrol_mode == show ]]; then printf '  ? %s（分流待核对）\n' "$label"; fi
        return 0
    fi
    # 保留真实握手结果。证书已加载时仍须报告未完成的交付记录。
    if [[ $probe == patrol_tls ]]; then
        callbacks=$(cert_pending_services) || return 1
        if [[ -n $callbacks ]]; then
            label+="（$callbacks 证书回调待重试，请在 4 → 4 → 2 核对）"
            rc=1
        fi
    fi
    # 已接管的服务按运行状态核验，更新开关只控制是否升级。
    # 主动暂停的服务检查离线配置。容量、临期和备份提醒不参与重启决策。
    if ((rc)); then
        case $probe in
            patrol_ports|patrol_xray|patrol_tls|patrol_agh|patrol_bark) PATROL_CRITICAL=1 ;;
        esac
    fi
    patrol_mark "$label" "$rc"
}
patrol_ports() {
    if [[ ${1:-} == nginx ]]; then
        systemctl is-active --quiet nginx && nginx_check || return 1
        if site_h3 "$SITE"; then h3_socket 443 nginx live || return 1; fi
        if [[ -f $SITE ]]; then ss -H -lntp 'sport = :80' | grep -F '"nginx"' >/dev/null; fi
        return
    fi
    require_v2
    if [[ ${MODE:-full} != light ]]; then nginx_check; fi
    diagnose_inbounds
}
patrol_xray() {
    require_v2
    xray_check "$XRAY" "$CONF"
    xray_compare
}
patrol_agh_expected() {
    [[ -e $AGH_BIN || -L $AGH_BIN || -e $AGH_UNIT || -L $AGH_UNIT ]] ||
        jq -e '.agh==true' "$STATE_DIR/stack.json" >/dev/null 2>&1
}
patrol_agh() {
    local DOMAIN='' users='' light_settings=''
    if light_installed; then
        light_settings=$STATE_DIR/settings.json
    else
        users=$(agh_cert_users) || return 1
    fi
    if [[ $users == @agh* ]]; then
        agh_cert_access_ready || return 1
        agh_cert_name_ready "$users" || return 1
    fi
    if [[ ${1:-} == paused ]]; then
        if [[ $light_settings ]]; then light_agh_check || return 1; fi
        agh_check_as_user
        return
    fi
    # 单元被移除后，原进程仍可能正常响应 DNS。临时停止时由 service_paused 核对单元。
    agh_guard_unit || return 1
    [[ -x $AGH_BIN ]] && systemctl is-active --quiet AdGuardHome && agh_runtime_check || return 1
    if [[ $light_settings ]]; then light_agh_probe "$light_settings" patrol; return; fi
    if [[ -z $DOMAIN ]]; then DOMAIN=$(agh_admin_data domain) || return 1; fi
    agh_health || return 1
    if [[ $users == @agh* ]]; then cert_live_check "$users" "$DOMAIN" 2 || return 1; fi
}
site_cert_domain() {
    local DOMAIN
    if [[ -f $SITE && ! -L $SITE ]]; then
        DOMAIN=$(awk '$1=="server_name" {sub(/;$/, "", $2); print $2; exit}' "$SITE") || return 1
    elif [[ ! -e $SITE && ! -L $SITE && -s $CERT_DIR/.acme/active && ! -L $CERT_DIR/.acme/active ]]; then
        DOMAIN=$(<"$CERT_DIR/.acme/active")
    else return 1; fi
    validate_domain || return 1
    printf '%s\n' "$DOMAIN"
}
# 仅保留 Bark 反代并使用外部证书时，可能既没有主站也没有 ACME 记录。
# 此时用保存的域名做真实 HTTPS 核验。已有站点或记录异常时不能退回旧域名。
bark_site_domain() {
    local DOMAIN settings=$STATE_DIR/settings.json active=$CERT_DIR/.acme/active
    if xray_intentionally_absent; then
        if DOMAIN=$(site_cert_domain); then printf '%s\n' "$DOMAIN"; return; fi
        [[ ! -e $SITE && ! -L $SITE && ! -e $active && ! -L $active ]] || return 1
    fi
    [[ -f $settings && ! -L $settings ]] || return 1
    DOMAIN=$(jq -ers 'select(length==1) | .[0].DOMAIN | strings' "$settings") || return 1
    validate_domain || return 1
    printf '%s\n' "$DOMAIN"
}
patrol_bark() {
    local DOMAIN
    if [[ ${1:-} == paused ]]; then
        bark_version >/dev/null || return 1
        if bark_site_removed; then return 0; fi
    elif bark_site_removed; then bark_backend_check; return; fi
    DOMAIN=$(bark_site_domain) || return 1
    bark_diagnose "${1:-}" || return 1
    if managed_bark; then cert_served Bark 65432 "$DOMAIN"; fi
}
patrol_tls() {
    if [[ ${1:-} == nginx ]]; then
        local DOMAIN
        DOMAIN=$(site_cert_domain) || return 1
        cert_ready || return 1
        # 仅保留 HTTP-01 续期站点时，不再要求本地 TLS 入口。
        if ! site_listens_local "$SITE" 8443 && ! site_listens_local "$SITE" 8444; then return 0; fi
    else
        require_v2
        cert_ready || return 1
    fi
    cert_served Nginx 8443 "$DOMAIN"
    cert_served Nginx 8444 "$DOMAIN"
    if [[ ${1:-} == nginx ]]; then return 0; fi
    cert_served 共享入口 443 "$DOMAIN"
    if ((P_TLS)); then cert_served Xray "$P_TLS" "$DOMAIN"; fi
}
patrol_space() {
    local raw manual mb auto ab keep free low sysfree syslow bad sep=' · '
    local usable used retained held
    if ! raw=$(cb_engine inventory-check); then
        patrol_mark '磁盘与备份清单' 1
        return 0
    fi
    IFS='|' read -r manual mb auto ab keep free low sysfree syslow bad usable used retained held <<<"$raw"
    patrol_mark '磁盘可用空间' "$((low || syslow))"
    patrol_notes+=" · 可用 $free"
    if [[ $sysfree != - ]]; then patrol_notes+=" · 系统盘可用 $sysfree"; fi
    if ((keep==0)); then patrol_mark '备份策略' 1; fi
    if ((bad)); then
        patrol_mark "恢复点异常 $bad 个" 1
    elif ((manual+auto)); then
        patrol_mark '备份清单与 SHA-256' 0
        if [[ $patrol_mode == show ]]; then sep=$'\n  '; fi
        patrol_notes+="${sep}恢复点 $(cb_point_summary "$manual" "$auto")"
        if ((keep)); then patrol_notes+="${sep}策略 每个组件保留最近 $keep 份自动备份"; fi
    else
        patrol_notes+=' · 暂无组件备份'
    fi
    if ((usable+retained)); then
        patrol_notes+="${sep}系统设置 可恢复 $usable 份（$used），仅供核对 $retained 份（$held）"
        if ((!usable)); then patrol_mark '没有可自动恢复的系统设置副本，请在 6 → 3 核对' 1; fi
    fi
}
# 已启动的服务也可能被禁用，重启前单独核对持久自启。
patrol_autostart() {
    local svc
    for svc in "$@"; do
        if ! service_autostart_enabled "$svc"; then
            patrol_mark "$svc 未确认开机自启" 1
            PATROL_CRITICAL=1
        fi
    done
}
patrol_run() {
    local patrol_count=0 patrol_unverified=0 patrol_errors='' patrol_notes='' patrol_mode=${1:-batch} days expiry
    local check_cert=0 light=0
    if light_installed; then light=1; fi
    PATROL_FAILED=0 PATROL_CRITICAL=0
    if initial_pending; then
        patrol_mark "$(initial_status)" 1
        PATROL_CRITICAL=1
    fi
    if config_apply_pending; then
        patrol_mark "$(config_apply_status)" 1
        PATROL_CRITICAL=1
    fi
    if xray_absent_for_apps; then
        # 正常卸载不增加巡检项。若 systemd 仍有活动或异常服务，不能放行自动重启。
        if ! (diagnose_removed_xray) >/dev/null 2>&1; then
            patrol_mark 'Xray 服务状态与卸载记录冲突' 1
            PATROL_CRITICAL=1
        fi
        if ((!light)) && retained_nginx; then
            patrol_autostart nginx
            patrol_probe 'Nginx 服务与端口' patrol_ports nginx
        fi
        if ((!light)) && retained_tls; then
            patrol_probe '证书与实际加载' patrol_tls nginx
            check_cert=1
        fi
    elif ((light)); then
        patrol_autostart xray
        patrol_probe 'Xray 服务与端口' patrol_ports
        patrol_probe 'Xray 配置与入口' patrol_xray
    elif [[ -f $STATE_DIR/settings.json || -f $UNIT || -f $SITE || -f $CONF/01_reality_vision_443.json ]]; then
        patrol_autostart nginx xray
        patrol_probe '服务与端口' patrol_ports
        patrol_probe 'Xray 配置与入口' patrol_xray
        patrol_probe '证书与实际加载' patrol_tls
        check_cert=1
    fi
    if ((check_cert)); then
        if [[ $patrol_mode != reboot ]] && expiry=$(cert_expiry_text 2>/dev/null) && [[ $expiry =~ 剩余[[:space:]]([0-9]+)[[:space:]]天 ]]; then
            days=${BASH_REMATCH[1]}
            patrol_notes+=" · 证书 $days 天"
            if ((days<7)); then patrol_mark '证书不足 7 天' 1; fi
        fi
    fi
    # 手动系统更新和每日维护使用同一组重启前检查。
    if patrol_agh_expected; then
        patrol_autostart AdGuardHome
        if service_paused AdGuardHome; then
            patrol_notes+=' · AdGuard Home 临时停止'
            patrol_probe 'AdGuard Home 离线配置' patrol_agh paused
        else patrol_probe 'AdGuard Home 服务与解析' patrol_agh; fi
    fi
    if ((!light)) && { bark_exists || bark_backend_required; }; then
        patrol_autostart "$BARK_SERVICE"
        if service_paused "$BARK_SERVICE"; then
            patrol_notes+=' · Bark 临时停止'
            patrol_probe 'Bark 离线配置' patrol_bark paused
        elif bark_site_removed; then patrol_probe 'Bark 本机后端' patrol_bark
        else patrol_probe 'Bark 后端与反代' patrol_bark; fi
    fi
    # 独立巡检核对实际任务行、项目开关及 cron 运行状态。未设置计划不要求安装 cron。
    # 重启前仍单独核对持久自启，不改变手动更新的重启条件。
    if [[ $patrol_mode == show ]]; then
        if daily_verify show; then
            if [[ -f $STATE_DIR/daily.json ]]; then patrol_mark '每日维护计划' 0
            elif ((!light)) && [[ -s $CERT_DIR/.acme/active ]]; then
                patrol_mark '每日维护计划缺失，无法确认 ACME 自动续期，请在 5 → 3 核对' 1
            fi
        else patrol_mark '每日维护计划、组件或 cron 异常，请在 5 → 3 核对' 1; fi
    elif [[ -f $STATE_DIR/daily.json && ! -L $STATE_DIR/daily.json ]] &&
       jq -e 'any(.[]; .==true)' "$STATE_DIR/daily.json" >/dev/null 2>&1; then
        patrol_autostart cron
    fi
    if [[ -f $STATE_DIR/security.json && ! -L $STATE_DIR/security.json ]] &&
       jq -e '.installed==true and (.mode=="observe" or .mode=="enforce")' "$STATE_DIR/security.json" >/dev/null 2>&1; then
        patrol_autostart vps-guard.service
    fi
    if [[ $patrol_mode != reboot ]]; then
        if guard_present; then
            local guard_notes
            if guard_notes=$(guard_health); then
                patrol_mark '安全防护' 0
                if [[ -n $guard_notes ]]; then
                    patrol_notes+=" · ${guard_notes//$'\n'/ · }"
                fi
            else patrol_mark '安全防护' 1; fi
        fi
        if [[ -n ${ROTATE:-} && ( -e $ROTATE || -e $STATE_DIR/daily.json ||
              -e ${ROTATE%/*}/xray_manager_jobs || -L ${ROTATE%/*}/xray_manager_jobs ) ]]; then
            local rotation
            if rotation=$(job_rotation_status); then
                patrol_mark '维护日志轮转' 0
                if [[ $patrol_mode == show ]]; then patrol_notes+=$'\n  '"$rotation"; fi
            else patrol_mark "维护日志轮转  ${rotation:-检查失败}" 1; fi
        fi
        patrol_space
    fi
    PATROL_REPORT="$((patrol_count-PATROL_FAILED-patrol_unverified))/$patrol_count 通过"
    if ((patrol_unverified)); then PATROL_REPORT+=" · 待核对 $patrol_unverified 项"; fi
    if ((PATROL_FAILED)); then PATROL_REPORT+=" · 异常 $patrol_errors"; fi
    PATROL_REPORT+="$patrol_notes"
}
