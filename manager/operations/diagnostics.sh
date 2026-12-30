logrotate_check() {
    run_checked '日志轮转' logrotate -d /etc/logrotate.conf || return 1
    job_rotation_status
}
diagnose_item() {
    local heading=$1 result rc
    shift
    result=$(mktemp "$WORK/diag.XXXXXXXX")
    set +e
    (set -Eeuo pipefail; "$@") >"$result" 2>&1
    rc=$?
    set -e
    if ((rc)); then
        printf '  ✗ %s\n' "$heading" >&2
        tail -8 "$result" >&2
        FAILED_CHECKS=$((FAILED_CHECKS+1))
    else
        if [[ $1 == patrol_agh ]] && grep -q '^提示 本机 DNS 已应答，' "$result"; then
            printf '  ? %s（分流待核对）\n' "$heading"
        else printf '  ✓ %s\n' "$heading"; fi
        if ((${VERBOSE:-0})); then cat "$result"; else grep '^提示 ' "$result" || :; fi
    fi
}
diagnose_jobs() {
    daily_verify show || die '维护任务核对失败'
    daily_load || return 1
    if declare -F light_installed >/dev/null && light_installed; then return 0; fi
    if [[ -s $CERT_DIR/.acme/active && $DAILY_ACME == false ]]; then log '提示 自动续期已关闭，请手动维护证书'; fi
}
diagnose_inbounds() {
    health
    [[ $(outbound_strategy "$CONF") == "$DOMAIN_STRATEGY" ]] || die '出站策略不一致，请用 1 → 5 查看变更'
}
diagnose_removed_xray() {
    local state
    state=$(systemctl is-active xray 2>/dev/null) || :
    [[ $state == inactive ]] || die "Xray 已标记卸载，实际状态为 ${state:-未知}，请核对服务单元"
}
retained_nginx() {
    [[ -f $SITE || -f $BARK_SITE ]] || { [[ -f $NG_MAIN ]] && command -v nginx >/dev/null; }
}
retained_tls() {
    [[ -f $SITE || ( -x $ACME && -s $CERT_DIR/.acme/active ) ]]
}
diagnose_retained_tls() {
    cert_callbacks_ready || return 1
    patrol_tls nginx
}
panel_diagnose() {
    local FAILED_CHECKS=0 bark_probe=bark_diagnose light=0
    if declare -F light_installed >/dev/null && light_installed; then light=1; fi
    ui_title '服务状态与诊断'
    if config_apply_pending; then
        config_apply_hint
        FAILED_CHECKS=$((FAILED_CHECKS+1))
    fi
    if xray_absent_for_apps; then
        # 分项卸载可同时移除 settings.json 和入站分片。保留服务各自读取域名。
        diagnose_item 'Xray 已卸载' diagnose_removed_xray
        if ((!light)) && retained_nginx; then diagnose_item 'Nginx 配置与端口' patrol_ports nginx; fi
        if ((!light)) && retained_tls; then diagnose_item '站点证书与实际加载' diagnose_retained_tls; fi
        bark_probe=patrol_bark
    else
        require_v2
        diagnose_item 'Xray 配置' xray_check "$XRAY" "$CONF"
        if ((!light)); then diagnose_item 'Nginx 配置' nginx_check; fi
        diagnose_item "服务、端口及出站解析 $DOMAIN_STRATEGY" diagnose_inbounds
        if ((!light)); then diagnose_item "站点证书  $(cert_expiry_text)" cert_delivery_ready; fi
    fi
    diagnose_item '日志轮转' logrotate_check
    diagnose_item '计划任务配置' diagnose_jobs
    if service_paused AdGuardHome; then diagnose_item 'AdGuard Home 配置（临时停止）' patrol_agh paused
    elif patrol_agh_expected; then diagnose_item 'AdGuard Home 服务与 DNS 解析' patrol_agh; fi
    if ((!light)); then
        if service_paused "$BARK_SERVICE"; then diagnose_item 'Bark 配置（临时停止）' patrol_bark paused
        elif bark_site_removed && bark_exists; then diagnose_item 'Bark 本机后端' bark_backend_check
        elif bark_exists || bark_backend_required; then diagnose_item 'Bark 后端与反代' "$bark_probe"; fi
    fi
    if command -v ufw >/dev/null; then diagnose_item 'UFW 防火墙' stack_fw_check; fi
    if guard_present; then diagnose_item '安全防护' guard_health; fi
    if ((FAILED_CHECKS)); then log "未通过 $FAILED_CHECKS 项，请检查上方原因"; return 3; fi
}
