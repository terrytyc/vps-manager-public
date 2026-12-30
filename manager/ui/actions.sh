# 仅用于会实际执行操作的最终确认，普通菜单和草稿编辑不暂停。
ui_action_confirm() {
    if ! yesno "$@"; then ui_feedback '已取消。'; return 1; fi
    ui_report
}
edit_dns() {
    local before strategy_before
    begin_edit
    require_v2
    before=$DNS_JSON
    strategy_before=$DOMAIN_STRATEGY
    dns_menu
    if [[ $DNS_JSON != "$before" || $DOMAIN_STRATEGY != "$strategy_before" ]]; then apply_changes 0 0; fi
}
cert_action() {
    local domain_new=''
    case $1 in
        domain)
            if xray_intentionally_absent; then
                ui_row '当前站点域名' "$(site_cert_domain 2>/dev/null || printf '未配置')"
                ui_warn '修改域名需要同步配置入口和站点。Xray 已卸载，请先在 1 → 1 补装。'
                ui_pause
                return 0
            fi
            begin_edit; require_v2
            log "当前域名 $DOMAIN"
            ask domain_new '输入新域名，留空返回'
            if [[ -z $domain_new ]]; then ui_feedback '已取消，域名未修改。'; return 0; fi
            if [[ ${domain_new,,} == "${DOMAIN,,}" ]]; then ui_feedback '域名未改变。'; return 0; fi
            DOMAIN=${domain_new,,}
            validate_domain
            apply_changes 0 1 ;;
        info)
            local crt=$CERT_DIR/fullchain.crt subject issuer
            subject=$(openssl x509 -in "$crt" -noout -subject -nameopt RFC2253)
            issuer=$(openssl x509 -in "$crt" -noout -issuer -nameopt RFC2253)
            ui_row 证书主体 "${subject#subject=}"
            ui_row 签发机构 "${issuer#issuer=}"
            ui_row 到期时间 "$(cert_expiry_text)" ;;
        acme-1) if ui_action_confirm '检查 Webroot 并复用或申请证书？'; then
                lock_manager; require_v2 site; issue_cert
                if config_apply_pending; then config_apply_hint; log '补应用后请到 1 → 4 核对剩余组件和计划。'; fi
            fi ;;
        acme-2) if ui_action_confirm '按到期时间检查续期？'; then lock_manager; require_v2 site; cert_renew; fi ;;
        acme-3) if ui_action_confirm '重试证书回调？生效时可能重启 Xray 或故障中的关联服务'; then lock_manager; require_v2 site; cert_retry; fi ;;
        acme-4) lock_manager read; check_acme ;;

        bark-[3-8]) stack_manage "$1" ;;
        bark-1) [[ -f $BARK_SITE ]] || die '未配置 Bark 站点'; cat -- "$BARK_SITE" ;;
        bark-2)
            if [[ -e $BARK_SITE || -L $BARK_SITE ]] && ! managed_bark; then ui_feedback '已保留自定义 Bark 站点。'; return 0; fi
            if ui_action_confirm '同步 Bark 站点和已启用的 UFW 规则？站点变化时仅重载 Nginx。'; then lock_manager; sync_bark; firewall_sync; fi ;;

    esac
}
site_acme_action() {
    case $1 in
        acme-1) cert_action acme-1 ;;
        acme-2) cert_action acme-3 ;;
        acme-3) cert_action acme-4 ;;
    esac
}
# 从当前文件向前补足轮转历史。汇总按整条记录取最近三次，保留 Bark 正文内的空行。
job_log_view() {
    python3 -I - "$LOG_LINK_DIR" "$1" <<'PY'
@@file tools/job_log_view.py
PY
}
service_action() {
    case $1 in
        diagnose) lock_manager read; diagnose ;;
        logs-1) local -a units=(-u xray)
            if ! light_installed; then units+=(-u nginx); fi
            TZ=Asia/Shanghai journalctl --no-pager -o short-iso -n 30 "${units[@]}" ;;
        logs-2) job_log_view maintenance.log ;;
        logs-3) logrotate_check || return 1
            log '日志轮转配置正常。维护日志按文件大小轮转，每次检查时达到 4 MiB 才轮转，保留 8 份。' ;;
        logs-4) job_log_view update.log ;;
        logs-5) job_log_view system.log ;;
        logs-6) job_log_view acme.log ;;
        control-1) if ui_action_confirm '将中断当前代理连接，确认重启 Xray？'; then lock_manager; config_restart_xray; fi ;;
        control-2) if ui_action_confirm '仅平滑重载 Nginx？'; then lock_manager; nginx_check; systemctl reload nginx; log "Nginx 已平滑重载"; fi ;;
        update-1) ui_report; lock_manager; maintain core ;;
        update-2) ui_report; lock_manager; maintain geo ;;
        update-3) ui_report; lock_manager; maintain all ;;
        audit) lock_manager read; audit_install ;;
    esac
}
preview_config() {
    local repair_rotation=0 repair_only=0 has_effect=0
    lock_manager read
    if xray_intentionally_absent; then die 'Xray 已卸载，请先在 1 → 1 补装。检查保留组件请选 1 → 4。'; fi
    load_config
    stage
    if [[ -s $STATE_DIR/settings.json ]] && { is_light || [[ -f $NG_MAIN ]]; }; then
        describe_changes 1 0
    else
        log '缺少管理参数或 Nginx 主配置，仅预览代理与站点配置。'
        describe_changes 0 0
    fi
}
repair_config() {
    if xray_intentionally_absent; then die 'Xray 已卸载，修复配置不安装程序。请先在 1 → 1 补装。'; fi
    begin_edit
    [[ -s $STATE_DIR/settings.json ]] || die '缺少 V2 管理参数，无法修复。全新安装请选 1 → 1。'
    load_config
    if is_light; then
        [[ -x $XRAY ]] || die '缺少 Xray，请先运行安装向导。'
        apply_changes 1 0
        return
    fi
    [[ -x $XRAY && -f $NG_MAIN ]] || die '缺少程序或 Nginx 主配置，请先运行安装向导'
    if ! cert_ready; then
        if config_apply_pending && cert_temporary; then config_apply_hint; return 1; fi
        die '证书未就绪，请到 4 → 4 核对证书和站点。修复配置不会申请证书'
    fi
    log '按已保存参数重新生成配置、站点、服务单元和日志轮转，不重装程序，不改计划任务。'
    apply_changes 1 0
}
