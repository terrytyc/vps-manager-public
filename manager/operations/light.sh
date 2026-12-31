light_paths_clear() {
    [[ ! -e $SITE && ! -L $SITE && ! -e $BARK_SITE && ! -L $BARK_SITE && ! -e $ACME && ! -L $ACME ]]
}
light_check_paths() {
    light_paths_clear || die '受管站点或 ACME 路径已占用，请先核对，未覆盖。'
}
# 轻量安装复用配置发布、组件备份和待应用记录，不建立网站或签发证书。
light_apply() (
    local how=$1 scope=$2 STAGE='' FORCE_SERVICES=0 CONFIG_APPLY_EXTERNAL=0
    local DEFER_FIREWALL=1 CONFIG_FIREWALL=existing keep_paused=0
    local light_fw=${light_fw:-1} light_jobs=${light_jobs:-1} light_guard=${light_guard:-1} light_tune=${light_tune:-1}
    if [[ ${INITIAL_PLAN:-} == light && $scope != previewed ]]; then
        read -r light_fw light_jobs light_guard light_tune <<<"$INITIAL_CHOICES"
    fi
    local -a parts=(xray system)
    is_light || die '缺少轻量模式参数'
    if [[ -e $STATE_DIR/settings.json || -L $STATE_DIR/settings.json ]]; then
        light_installed || die '现有部署不是轻量模式，请先使用模式切换。'
    else load_config preflight; fi
    light_check_paths
    if [[ $how == deploy ]] && ((light_guard)); then profile_security_preflight || return 1; fi
    stack_flags 1 1 preflight
    if [[ $scope != previewed ]]; then
        if [[ -s $STATE_DIR/stack.json ]] && jq -e '.agh==true' "$STATE_DIR/stack.json" >/dev/null; then LIGHT_AGH=1; fi
        if [[ -x $AGH_BIN && -s $AGH_CONF ]]; then LIGHT_AGH=1; fi
        # 无人值守初装和重试没有向导确认，提交前核对本机 DNS 依赖。
        if [[ $how == deploy && ${INITIAL_READY:-0} == 1 ]] && ((!LIGHT_AGH)); then
            light_agh_inactive initial
        fi
    fi
    if ((LIGHT_AGH)); then parts+=(agh); fi
    if [[ $how == restore ]]; then
        [[ $scope == apps-only || $scope == with-system ]] || die '无效的恢复范围'
        CONFIG_APPLY_EXTERNAL=1 FORCE_SERVICES=1
        if [[ $scope == apps-only ]]; then light_fw=0; fi
        validate_settings fields
    else
        if [[ $scope != previewed ]]; then light_target_check || die '目标验证失败，未安装。'; fi
        local check_plan=''
        if ((light_jobs)); then check_plan=verify; fi
        if stack_plan_exists "$check_plan"; then
            daily_verify light || die '原维护计划与定时任务不一致，请先在 5 → 3 核对。'
            light_jobs=0
        fi
        if ((LIGHT_AGH)) && [[ -e $AGH_CONF ]]; then
            light_agh_check || die '已有面板并非仅限本机，请先核对。'
            if service_paused AdGuardHome; then
                # 预览后可能刚在另一终端临时停用。只校验现有服务，不重新安装或启动。
                light_agh_inactive deploy
                agh_check_as_user || die '已暂停的 AdGuard Home 配置校验失败，未安装。'
                keep_paused=1
            fi
        fi
    fi
    install_candidate_check preview 1
    if [[ $how == deploy ]]; then
        cb_before_setup "${parts[@]}" || die '轻量部署前备份失败，未提交。'
        local CB_SKIP=1
    fi
    stack_pin
    install_end_preview
    bootstrap
    validate_settings
    ensure_service_account
    if [[ $how == restore ]]; then
        chgrp -R xray "$CONF"; chmod 750 "$CONF"; chmod 640 "$CONF"/*
    fi
    STAGE=$(mktemp -d "$WORK/light.XXXXXXXX")
    render_all
    stage_services
    check_ports_before_install 1
    if ((light_fw)); then CONFIG_FIREWALL=full; firewall_sync full initial; fi
    if [[ $how == deploy ]]; then initial_checkpoint light; fi
    commit_config 1
    ensure_log_links
    if ((keep_paused)); then log 'AdGuard Home 保持临时停止。'
    elif ((LIGHT_AGH)); then agh_install; fi
    if [[ $scope != apps-only || $how != restore ]]; then firewall_sync "$CONFIG_FIREWALL"; fi
    stack_flags
    if [[ $how == deploy ]]; then
        config_apply_finish "$CONFIG_FIREWALL"
        if ((light_jobs)); then daily_ensure 03:15 light; else daily_init_disabled; fi
        job_rotation ensure
        if ((light_guard)); then guard_setup; fi
        if ((light_tune)); then
            if [[ $scope == previewed ]]; then tuning_prompt auto; else tuning_deploy; fi
        fi
    fi
    health || die '轻量部署后自检失败，请查看诊断。'
    if [[ $how == deploy ]]; then finish_redeployment; initial_complete; fi
    log '轻量部署完成，请重新导出客户端配置。'
)

# 保留现有过滤、账号与订阅。停止前后核对源文件，失败时尽量恢复原服务。
light_agh_prepare() {
    agh_config_safe && component_agh_managed || die '无法确认 AdGuard Home 归属，未切换。'
    install -m 0600 "$AGH_CONF" "$WORK/agh.before"
    light_agh_convert "$WORK/agh.before" "$DNS_JSON" "$1" >"$WORK/agh.local" || exit 1
    light_agh_check "$WORK/agh.local"
    agh_check_as_user "$AGH_BIN" "$WORK/agh.local" || die '本机 DNS 配置预检失败。'
}
light_agh_inactive() {
    local impact
    impact=$(dns_agh_impact "$DNS_JSON" 53335 light) || die '无法核对 Xray 对本机 DNS 的依赖，请核对 DNS 分流。'
    case $impact in
        none) ;;
        shared) if [[ $1 == verify || $1 == deploy || $1 == initial ]]; then ui_warn 'AdGuard Home 未运行，请核对 Xray 的备用 DNS。'; fi ;;
        *)
            if [[ $1 == initial ]]; then die 'Xray DNS 依赖本机 AdGuard Home。请在初装文件中启用 adguard_home 或调整 xray_dns，未安装。'; fi
            if [[ $1 == deploy ]]; then die 'Xray DNS 依赖已临时停止的 AdGuard Home。请先启动服务或调整 DNS 分流，未安装。'; fi
            if [[ $1 == verify ]]; then die '已应用轻量配置，但 Xray DNS 依赖的本机 AdGuard Home 未运行，请核对服务。'; fi
            die 'Xray DNS 依赖本机 AdGuard Home，但该服务已停用，未切换。请先启动服务或调整 DNS 分流。' ;;
    esac
}
light_agh_unchanged() {
    agh_config_safe && cmp -s "$AGH_CONF" "$WORK/agh.before" || die 'AdGuard Home 配置已变更，未覆盖。'
}
light_agh_recheck() {
    light_agh_unchanged
    # 预览期间网卡地址可能变化。重新检查原监听的依赖，且只允许应用已预检的转换结果。
    light_agh_convert "$WORK/agh.before" "$DNS_JSON" "$1" | cmp -s - "$WORK/agh.local" ||
        die '未能复核 AdGuard Home 转换结果，请重新预览。'
    if ! systemctl is-active --quiet AdGuardHome; then light_agh_inactive check; fi
}
light_agh_replace() {
    tmp=$(mktemp "${AGH_CONF%/*}/.light.XXXXXXXX") || return 1
    install -m 0600 -o "$AGH_USER" -g "$AGH_GROUP" "$1" "$tmp" || return 1
    mv -fT "$tmp" "$AGH_CONF" || return 1
    tmp=''
}
light_agh_rollback() {
    local rc=$?
    trap - EXIT
    if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
    if ((rc && replaced)); then
        if ((active)); then systemctl stop AdGuardHome || log '停止新配置失败，请核对服务。'; fi
        light_agh_replace "$WORK/agh.before" || die '无法恢复 AdGuard Home 原配置，请按切换前备份恢复。'
        log '已恢复 AdGuard Home 原配置。'
    fi
    if ((rc && active)); then systemctl start AdGuardHome || log '请核对 AdGuard Home 状态。'; fi
    exit "$rc"
}
light_agh_commit() (
    local active=0 replaced=0 tmp=''
    trap light_agh_rollback EXIT
    agh_guard_unit
    light_agh_unchanged
    if systemctl is-active --quiet AdGuardHome; then
        active=1
        systemctl stop AdGuardHome
    else
        light_agh_inactive commit
    fi
    light_agh_unchanged
    light_agh_replace "$WORK/agh.local"
    replaced=1
    if ((active)); then
        systemctl start AdGuardHome
        # 此时磁盘上的 settings.json 仍指向原站点，只探测本轮轻量配置。
        agh_wait_configured '' "$1"
    fi
    if agh_cert_access_ready 2>/dev/null; then agh_release_cert_access; fi
)

mode_upgrade() {
    # 升级不隐式采用其他安装草稿的通知令牌。已有设备保留，未选后端时关闭定时推送。
    local bn_enabled bn_custom bn_token bn_use_default
    notify_read local || die '无法核对旧通知设置，未开始升级。'
    if [[ ! -e $STATE_DIR/notify.json ]]; then bn_use_default=false; fi
    if ((!add_bark)); then bn_enabled=false; fi
    notify_candidate
    xm_install "$WORK/notification" "$STATE_DIR/notify.json" 0600
    stack_apply upgrade 0 "$add_bark"
    if ((add_agh)); then agh_install; fi
    if ((add_bark)); then
        if bark_exists; then bark_repair; else bark_install; fi
    fi
    stack_flags
    if ((add_agh || add_bark)); then firewall_sync existing; fi
    local at=03:15 change=''
    if stack_plan_exists verify; then
        daily_edit_load
        if daily_enabled; then
            at=$(xm_schedule_time) || die '无法确认原维护时间，未更改计划。'
            change=items
        fi
        # 升级预览已说明新增续期检查。原计划全关时只开启证书，不恢复系统更新。
        DAILY_ACME=true
        daily_commit "$at" "$change"
    else daily_ensure 03:15 cert; fi
    job_rotation ensure
}
mode_downgrade() {
    local STAGE DEFER_FIREWALL=1 CONFIG_FIREWALL=existing
    STAGE=$(mktemp -d "$WORK/switch.XXXXXXXX")
    render_all
    stage_services
    check_ports_before_install 1
    if ((LIGHT_AGH)); then
        # 等待确认和备份期间站点、续期或软件包依赖可能变化，先复查再停止 DNS。
        uninstall_menu --switch-preview >/dev/null || die '站点卸载预检未通过，未转换 AdGuard Home。'
        light_agh_commit "$STAGE/settings.json"
    fi
    uninstall_menu --switch-locked
    commit_config 1
    ensure_log_links
    stack_flags
    firewall_sync existing
    config_apply_finish existing
    finish_redeployment
}
mode_switch() (
    local observed answer='' id='' add_agh=0 add_bark=0
    begin_edit full
    require_v2
    if config_apply_pending || xray_intentionally_absent; then die '请先完成现有部署的应用或修复。'; fi
    observed=$(install_read_components)
    if is_light; then
        ui_page '切换部署模式 > 轻量 → 完整'
        ui_row 新增 'Nginx、网站、ACME 证书和每日续期检查'
        ui_row 要求 '自有域名已指向本机，公网 TCP 80 可达'
    else
        ui_page '切换部署模式 > 完整 → 轻量'
        ui_row 移除 '受管站点、Nginx、ACME、Bark，关闭其维护和推送'
        ui_row 保留 '证书文件、应用数据，已有 AdGuard Home 将改为仅本机'
        ui_warn '将停用网站、TLS XHTTP 和共享 XHTTP，旧客户端需要更新。'
    fi
    ui_row 共同保留 'UUID、REALITY 密钥、ShortID、独立 REALITY 端口和 DNS 分流'
    ui_action_confirm '继续填写切换参数？' n || return 0
    if is_light; then
        light_check_paths
        MODE=full SERVER_IP='' DOMAIN=''
        ask DOMAIN '自有站点域名'
        [[ -n $DOMAIN ]] || return 0
        if [[ $TLS_WAS_DISABLED == 1 ]]; then P_TLS=0; else P_TLS=${LAST_P_TLS:-0}; fi
        if [[ $P_TLS != 0 && ( $P_TLS == "$P_VIS" || $P_TLS == "$P_REAL" ) ]]; then
            ui_warn '原 TLS 独立端口已用于 REALITY，本次保留停用状态。'
            P_TLS=0
        fi
        validate_settings fields
        check_domain_change
        if [[ ! -x $AGH_BIN ]] && yesno '安装 AdGuard Home？' n; then add_agh=1; fi
        if yesno '安装或恢复 Bark 及其反代？' n; then add_bark=1; install_bark_ready; fi
    else
        uninstall_menu --switch-preview
        local previous_domain=$DOMAIN
        MODE=light SERVER_IP='' DOMAIN='' LIGHT_AGH=0
        if [[ $P_TLS != 0 ]]; then LAST_P_TLS=$P_TLS P_TLS=0
        elif [[ -n ${LAST_P_TLS:-} ]]; then TLS_WAS_DISABLED=1; fi
        light_ip_ui
        [[ -n $SERVER_IP ]] || return 0
        light_target_ui
        [[ -n $DOMAIN ]] || return 0
        light_target_check || die '目标校验失败，未切换。'
        if [[ -x $AGH_BIN || -f $AGH_UNIT ]]; then
            LIGHT_AGH=1
            light_agh_prepare "$previous_domain"
        elif [[ $DNS_JSON == "$(dns_default)" ]]; then DNS_JSON=$(light_dns)
        else dns_agh_preflight planned || return 0; fi
    fi
    STAGE='' install_candidate_check preview 1
    show_plan
    ui_warn '切换前创建手动备份。可能中断连接，失败请按备份核对并恢复。'
    ask answer '输入 SWITCH 确认切换，回车取消'
    [[ $answer == SWITCH ]] || { ui_feedback '已取消，未应用变更。'; return 0; }
    lock_edit
    if ! is_light; then light_check_paths; fi
    [[ $(install_read_components) == "$observed" ]] && ! config_apply_pending || die '组件状态已改变，请重新确认。'
    if is_light && ((LIGHT_AGH)); then light_agh_recheck "$previous_domain"; fi
    stack_pin_script preview
    stack_flags 1 1 preflight
    if stack_plan_exists verify; then daily_verify || die '请先在 5 → 3 核对维护计划。'; fi
    id=$(cb_capture manual '切换部署模式前') || die '备份失败，未执行切换。'
    [[ -n $id && $id != same ]] || die '未成功创建恢复点，已取消切换。'
    log "切换前恢复点  $id"
    trap 'if (( $? != 0 )); then log "切换未完成，请核对组件、待应用记录和恢复点 $id。"; fi' EXIT
    local CB_SKIP=1
    if is_light; then mode_downgrade; else mode_upgrade; fi
    if guard_present; then guard_restore; fi
    health || die '切换后自检失败，请核对诊断。'
    if is_light && ((LIGHT_AGH)) && ! systemctl is-active --quiet AdGuardHome; then
        light_agh_inactive verify
    fi
    log '模式切换完成，请重新导出客户端配置。'
)
