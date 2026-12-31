# 每份安装草稿只检查一次。handover 同时记录是否要把旧 TLS 端口交回 Xray。
install_candidate_check() {
    command -v ss >/dev/null || return 0
    handover=0
    if [[ -z ${STAGE:-} ]]; then
        local STAGE=$WORK/not-rendered
        if ! is_light; then
            h3_socket 443 nginx plan
            if ((P_TLS)) && [[ ${INITIAL_PORTS:-} != *" $P_TLS "* ]]; then h3_socket "$P_TLS" xray plan; fi
        fi
    fi
    check_ports
}

# 提交入口只接受本次预览的数组，程序覆盖、配置发布和移除共用一个锁。
install_apply_plan() (
    local NEW_NGINX=0 DAILY_DEFER=1 DEFER_FIREWALL=1 RI_TRACK_CONFIG=0 mode=--locked
    ui_report
    lock_edit
    if [[ -n ${STAGE:-} && ! -s $STAGE/.plan.json ]]; then die '安装预览已失效，请重新确认。'; fi
    if config_apply_pending && ((!setup)); then config_apply_hint; return 1; fi
    local update_agh=$((add[4] || drop[4])) update_bark=$((add[5] || drop[5] || ${resume_bark:-0}))
    if ((any_add || any_remove || setup)); then stack_flags "$update_agh" "$update_bark" preflight; fi
    if ((with_jobs)); then stack_plan_exists verify || :; fi
    local -a cb_parts=()
    if ((setup || change || drop[1] || replace[1])); then cb_parts+=(xray); fi
    if ((setup || change || include_site || remove_site || drop[2] || replace[2])); then cb_parts+=(nginx); fi
    if ((new_acme || drop[3] || replace[3])); then cb_parts+=(acme); fi
    if ((add[4] || drop[4] || replace[4])); then cb_parts+=(agh); fi
    if ((add[5] || drop[5] || replace[5] || ${resume_bark:-0})); then cb_parts+=(bark); fi
    if ((any_add || any_remove || setup || change || include_site || with_jobs || with_fw || with_tuning)); then cb_parts+=(system); fi
    if ((setup || any_add || any_remove || any_replace)); then
        cb_before_setup "${cb_parts[@]}" || die '安装变更前备份失败，未提交'
        local CB_SKIP=1
    elif ((change)) && [[ ! -e $WEB_DIR/index.html ]]; then
        # 仅编辑现有参数时由 commit_config 等写入点分别按实际差异备份。
        cb_before edit nginx || die '站点修复前备份失败'
    fi
    if ((any_replace)); then
        if ((defer && replace[1])); then mode=--locked-defer-xray; RI_TRACK_CONFIG=1; fi
        reinstall_flow "$mode" "${replace[@]:1}"
    fi
    if ((setup || new_acme || with_jobs)); then stack_pin; fi
    if ((setup)); then
        if ((!available[2])); then NEW_NGINX=1; fi
        install_end_preview
        bootstrap
        ensure_service_account
    fi
    if ((setup || change)); then
        local CONFIG_FIREWALL=existing
        if ((with_fw)); then CONFIG_FIREWALL=full; fi
        # 新机或组件缺失时，安装依赖后才能首次生成候选。已有候选直接复用。
        if [[ -z ${STAGE:-} ]]; then
            STAGE=$(mktemp -d "$WORK/apply.XXXXXXXX")
            render_all
            if ((setup)); then
                stage_services
                if ((include_site)); then stage_bark; fi
            fi
        fi
        if ((with_fw && setup)); then firewall_sync full initial; fi
        prepare_web
        xray_check "$XRAY" "$STAGE/config"
        trap 'if (( $? != 0 )); then config_apply_hint; fi' EXIT
        if ((setup && !has_saved)); then
            initial_checkpoint selected
        fi
        commit_config "$setup"
        if ((setup)); then
            ensure_log_links
            job_rotation ensure
        fi
    fi
    if ((include_site && !setup)); then sync_bark; fi
    if ((new_acme)); then
        if ((!with_fw)); then firewall_sync; fi
        issue_cert
    elif ((add[4] || add[5])); then
        cert_ready || die '附加应用需要有效证书'
    fi
    if ((add[4])); then agh_install; fi
    if ((add[5])); then bark_install
    elif ((${resume_bark:-0})); then bark_repair; fi
    if ((!has_saved && setup)); then
        # 未选择受管 Bark 时也不要在以后补装时悄悄启用机器上旧文件中的令牌。
        if (( !plan_want[5] )) || [[ $ownership == external ]]; then INSTALL_BARK_TOKEN=''; fi
        initial_notify
    fi
    if ((any_remove)); then uninstall_menu --locked "${remove_args[@]}"; fi
    if ((any_add || any_remove || setup)); then
        stack_flags "$update_agh" "$update_bark"
    fi
    if ((with_jobs && !has_jobs)); then install_new_schedule
    elif ((setup && !has_jobs)); then daily_init_disabled; fi
    if ((with_fw)); then firewall_sync full
    elif ((any_add || any_remove || setup || change || include_site)); then
        local ufw_cleanup_skipped=0
        firewall_sync
        if ((drop[1] && !ufw_cleanup_skipped)); then config_apply_removed_step existing; fi
    fi
    if ((setup || change)); then
        config_apply_finish "$CONFIG_FIREWALL"
        trap - EXIT
    fi
    if ((with_tuning)); then tuning_prompt auto; fi
    if ((setup && with_fw && with_jobs)); then guard_setup; fi
    if ((setup)); then finish_redeployment; initial_complete; fi
    ui_row '结果' '所选变更已完成'
)
