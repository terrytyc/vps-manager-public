# 渲染后再次检查，防止下载依赖期间新占用端口。
check_ports_before_install() (
    local handover=0
    check_ports "$1"
)

# 预览、拿锁后和程序准备完成时都核对端口。检查使用候选端口，交接标志仅由正式提交设置。
install_candidate_check() (
    local phase=$1 mode=$2 handover=0
    # shellcheck disable=SC2034  # build_plan 通过 nameref 填入校验结果。
    local -A reviewed=()
    if [[ -z ${STAGE:-} ]]; then
        # 全新最小系统可能没有 ss，此时在装好基础依赖后立即检查。
        if ! command -v ss >/dev/null; then
            [[ $phase != prepared ]] || die '缺少 ss，无法核对监听端口'
            return 0
        fi
        local STAGE=$WORK/not-rendered
        if ! is_light; then
            h3_socket 443 nginx plan
            if ((P_TLS)); then h3_socket "$P_TLS" xray plan; fi
        fi
    elif [[ $phase != preview ]]; then
        [[ -s $STAGE/.plan.json ]] && build_plan commit "$mode" reviewed ||
            die '安装预览已失效，请重新确认配置和服务状态。'
    fi
    check_ports "$mode"
)

# 提交入口只接受本次预览的数组，程序覆盖、配置发布和移除共用一个锁。
install_apply_plan() (
    local NEW_NGINX=0 DAILY_DEFER=1 DEFER_FIREWALL=1 RI_TRACK_CONFIG=0 mode=--locked
    ui_report
    lock_edit
    if config_apply_pending && ((!setup)); then config_apply_hint; return 1; fi
    [[ $(install_read_components) == "$observed" ]] || die '已安装组件发生变化，未提交'
    local update_agh=$((add[4] || drop[4])) update_bark=$((add[5] || drop[5] || ${resume_bark:-0}))
    if ((any_add || any_remove || setup)); then stack_flags "$update_agh" "$update_bark" preflight; fi
    if ((add[5])); then install_bark_ready || return 1; fi
    if ((with_jobs)); then
        if stack_plan_exists verify; then
            ((has_jobs)) || die '已有其他操作建立计划，请重新预览'
        elif ((has_jobs)); then die '原有维护计划已被移除，请重新预览'; fi
    else stack_plan_exists || :; fi
    if ((setup && with_fw && with_jobs)); then profile_security_preflight || return 1; fi
    if ((add[4])) && [[ -n ${INITIAL_AGH_DNS:-} && ! -e $AGH_CONF ]]; then profile_dns_validate || return 1; fi
    if ((has_saved || plan_want[1])); then check_domain_change; fi
    # 有完整预览时，在任何备份、覆盖安装或系统变更前核对同一份计划。
    # commit_config 发布前还会复核一次，覆盖安装期间新增的启停动作也不能静默执行。
    local -a ri_ports=()
    if ((setup || change)); then
        install_candidate_check locked "$setup"
        ri_ports=("$P_VIS" "$P_REAL" "$P_TLS")
    fi
    if ((any_remove)); then uninstall_menu --preview "${remove_args[@]}" >/dev/null; fi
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
        check_domain_change
        # 新机或组件缺失时，安装依赖后才能首次生成候选。已有候选直接复用。
        if [[ -z ${STAGE:-} ]]; then
            STAGE=$(mktemp -d "$WORK/apply.XXXXXXXX")
            render_all
            if ((setup)); then
                stage_services
                if ((include_site)); then stage_bark; fi
            fi
        fi
        check_ports_before_install "$setup"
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
        cert_ready || die '未取得有效证书，停止后续安装'
    fi
    if ((add[4] || add[5])); then cert_ready || die '附加应用需要有效证书'; fi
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
