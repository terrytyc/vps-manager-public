# 统一入口。安装、接管、恢复独立执行，现有站点接管不重装代理或重新签发。
# systemd 和定时任务都使用这个固定入口。预览只核对目标，不复制或改权限。
stack_pin_script() {
    local dst=/root/config_xray.sh
    [[ -f $SELF && ! -L $SELF ]] || die '请使用常规脚本文件'
    if [[ -L $dst || ( -e $dst && ! -f $dst ) ]]; then
        die '固定脚本路径不是常规文件，未写入'
    fi
    if [[ -e $dst ]]; then
        [[ $(stat -c %u "$dst") == 0 ]] || die '请使用 root 拥有的常规脚本文件'
        [[ $SELF == "$dst" ]] || cmp -s -- "$SELF" "$dst" ||
            die '已存在不同的 /root/config_xray.sh，请先核对运行的版本'
    fi
    if [[ ${1:-} == preview ]]; then return 0; fi
    if [[ ! -e $dst ]]; then xm_install "$SELF" "$dst" 0700 || return 1; fi
    chmod 0700 "$dst" || return 1
    SELF=$dst
}
stack_pin() {
    stack_pin_script || return 1
    install -d -m 700 /root/log "$STATE_DIR"
}
# 分项变更保留未选组件的安装记录，避免把文件意外丢失记成主动卸载。
# 首次建立清单和整机操作才同时核对两项。锁内变更前预检，写回时再核对一次。
stack_flags() {
    local update_agh=${1:-1} update_bark=${2:-1} file=$STATE_DIR/stack.json saved a=false b=false
    if [[ -e $file || -L $file ]]; then
        ((update_agh || update_bark)) || return 0
        [[ -f $file && ! -L $file ]] || die '组件清单路径异常，未覆盖 stack.json。'
        if ((!update_agh || !update_bark)); then
            saved=$(jq -ser '
                select(length==1) | .[0] | select(keys==["agh","bark"] and all(.[];type=="boolean")) |
                [.agh,.bark] | @tsv' "$file" 2>/dev/null) || die '组件清单异常，未覆盖 stack.json，请核对安装状态。'
            read -r a b <<<"$saved"
        fi
    else update_agh=1 update_bark=1; fi
    if [[ ${3:-} == preflight ]]; then return 0; fi
    if ((update_agh)); then
        a=false
        if [[ -x ${AGH_BIN:-${AGH_CONF%/*}/AdGuardHome} && -f $AGH_CONF ]]; then a=true; fi
    fi
    if ((update_bark)); then
        b=false
        if ! is_light && ! light_installed && bark_exists && bark_managed; then b=true; fi
    fi
    printf '{"agh":%s,"bark":%s}\n' "$a" "$b" > "$WORK/stack.json"
    xm_install "$WORK/stack.json" "$file" 0600
}
stack_jobs() {
    daily_ensure || return 1
    job_rotation ensure
}
stack_apps() {
    local how=$1 a=true b=true
    if [[ $how == restore && -f $STATE_DIR/stack.json ]]; then
        a=$(jq -r '.agh | booleans | tostring' "$STATE_DIR/stack.json")
        b=$(jq -r '.bark | booleans | tostring' "$STATE_DIR/stack.json")
        [[ $a && $b ]] || die '恢复的应用清单格式不正确'
    fi
    if [[ $a == true ]]; then agh_install; fi
    if [[ $b == true ]]; then
        if [[ $how == adopt ]] || bark_exists; then bark_repair; else bark_install; fi
    fi
    if [[ ${2:-} != apps-only ]]; then firewall_sync full; fi
    stack_flags
    if [[ $how != restore ]]; then stack_jobs; fi
}
# 全新 Debian 可能还没有 jq 或 Python。已有配置和保留数据应按策略保护。
cb_before_setup() {
    if [[ -e $STATE_DIR/settings.json || -e $STATE_DIR/security.json || -L $STATE_DIR/security.json ||
          -e $CONF || -e $SITE || -e $BARK_SITE ||
          -e $AGH_CONF || -e $AGH_WORK || -e $BARK_DATA || -e ${ACME%/*} ||
          -e $CERT_DIR || -e $WEB_DIR || -e $STATE_DIR/daily.json || -e $STATE_DIR/notify.json ||
          -e /etc/sysctl.d/99-xray.conf || -e /etc/sysctl.d/99-zz-xray-buffer.conf ||
          -e /etc/ufw/user.rules || -e /etc/ufw/user6.rules ]]; then
        cb_before install "$@" || return 1
    fi
}

# 整机或自选安装通过校验后，旧的卸载清单已不代表现状。恢复流程在最后一步自行清理。
finish_redeployment() {
    local old=$STATE_DIR/uninstalled.json
    if [[ -e $old || -L $old ]]; then
        [[ -f $old && ! -L $old ]] && rm -f -- "$old" || die '安装完成，但卸载保留清单异常，请核对 uninstalled.json'
    fi
}
stack_apply() {
    local how=$1 STAGE='' DAILY_DEFER=1 NEW_NGINX=0 FORCE_SERVICES=0 DEFER_FIREWALL=1
    local upgrading=0 INITIAL_PLAN='' INITIAL_CHOICES=''
    # 模式切换已读取并核对旧参数，不能用磁盘上的旧模式覆盖即将发布的草稿。
    if [[ $how == upgrade ]]; then
        light_installed && ! is_light || die '部署模式已变化'
        upgrading=1 how=selected
    fi
    local steps=5 restore_mode=deploy cert_owner CONFIG_APPLY_EXTERNAL=0 CONFIG_FIREWALL=full
    if [[ $how == deploy || $how == restore ]]; then
        if [[ -e $STATE_DIR/settings.json || -L $STATE_DIR/settings.json ]]; then
            if ! command -v jq >/dev/null; then install_preview_jq; fi
            load_config
        elif [[ $how == deploy ]]; then load_config; fi
        if [[ $how == deploy ]]; then
            initial_resume
            [[ $INITIAL_PLAN != selected ]] || die '上次为自选安装，请用菜单 1 → 1 → 3 复核并继续。'
        fi
        if is_light; then
            light_apply "$how" "${2:-apps-only}"
            return
        fi
    elif [[ $how == adopt ]] && light_installed; then die '轻量模式请使用菜单 1 → 1 → 4 升级'; fi
    if [[ $how == deploy ]]; then
        profile_security_preflight || return 1
        if [[ -n ${INITIAL_AGH_DNS:-} && ! -e $AGH_CONF ]]; then profile_dns_validate || return 1; fi
    fi
    if [[ $how != selected ]]; then stack_flags 1 1 preflight; fi
    if [[ $how == restore ]]; then
        # 整机恢复使用自己的进度与重试记录，不能清掉另一次配置操作留下的记录。
        CONFIG_APPLY_EXTERNAL=1
        restore_mode=${2:-apps-only}
        case $restore_mode in apps-only|with-system) ;; *) die '无效的恢复范围' ;; esac
    fi
    if [[ $how != adopt ]] && { [[ ! -e $STATE_DIR/settings.json ]] || command -v jq >/dev/null; }; then
        if [[ $how == restore && ! -s $STATE_DIR/settings.json ]]; then die '恢复缺少管理参数，不使用初装配置'; fi
        if ((!upgrading)); then load_config; fi
        validate_settings fields
        if [[ $how == deploy && ! -s $STATE_DIR/settings.json ]]; then check_domain_change; fi
        install_candidate_check preview 1
    fi
    if [[ $how == deploy || $how == adopt ]]; then
        stack_plan_exists verify || :  # 无计划可新建，已有计划必须与任务一致。
        local -a cb_parts=(agh bark system)
        if [[ $how == deploy ]]; then cb_parts+=(xray nginx acme); fi
        cb_before_setup "${cb_parts[@]}" || die '整机部署前备份失败，未提交'
        local CB_SKIP=1
    fi
    if [[ $how == selected ]]; then steps=3; fi
    stack_pin
    if [[ $how == adopt ]]; then
        require_v2
        cert_ready || die '现有证书不可用，取消接管'
        health
        managed_bark || die 'Bark 站点缺失或已自定义，请先用 4 → 5 检查'
        stack_apps adopt
        guard_setup
        log '已接管应用、UFW、系统更新与定时通知，保留所有现用入口和证书'
        return 0
    fi
    if ! command -v nginx >/dev/null && ! systemctl is-active --quiet nginx; then NEW_NGINX=1; fi
    log "1/$steps  准备基础程序与规则库"
    install_end_preview
    if [[ -e $STATE_DIR/settings.json ]] && ! command -v jq >/dev/null; then dependencies; fi
    if ((!upgrading)); then load_config; fi
    validate_settings fields
    bootstrap
    if ((!upgrading)); then load_config; fi
    validate_settings
    ensure_service_account
    if [[ $how == restore ]]; then
        # 先校验部署证书与真实续期域名。恢复不能静默重新签发。
        cert_owner=$(active_cert_domain) || die '恢复证书缺少有效的 ACME 主域名记录'
        [[ -x $ACME && ! -L $ACME ]] && cert_ready &&
            cert_record_matches "$cert_owner" "$CERT_DIR/fullchain.crt" || die '恢复证书或归档不完整，未签发。'
        [[ -d $CERT_DIR/.acme && ! -L $CERT_DIR/.acme && ! -L $CERT_DIR/.acme/reload.lock &&
            ( ! -e $CERT_DIR/.acme/reload.lock || -f $CERT_DIR/.acme/reload.lock ) ]] || die '恢复证书锁路径异常'
        (umask 077; : >> "$CERT_DIR/.acme/reload.lock") || die '无法准备证书锁'
        FORCE_SERVICES=1
        chgrp -R xray "$CONF"; chmod 750 "$CONF"; chmod 640 "$CONF"/*
    fi
    log "2/$steps  配置代理与站点"
    check_domain_change
    prepare_web
    STAGE=$(mktemp -d "$WORK/deploy.XXXXXXXX")
    render_all
    stage_services
    if [[ $how == restore ]]; then
        # 归档未安装 Bark 时，不推断需要公开的反向代理。
        if ! bark_site_removed && { [[ ! -f $STATE_DIR/stack.json ]] || jq -e '.bark == true' "$STATE_DIR/stack.json" >/dev/null; }; then stage_bark; fi
    elif [[ $how != selected || ${3:-0} == 1 ]]; then stage_bark; fi
    check_ports_before_install 1
    if [[ $how == selected && ${2:-0} != 1 ]]; then CONFIG_FIREWALL=existing; fi
    if [[ $restore_mode != apps-only && ( $how != selected || ${2:-0} == 1 ) ]]; then firewall_sync full initial; fi
    # 组建整机期间，首次和最终校验之间不重复修改防火墙。
    if [[ $how == deploy ]]; then initial_checkpoint full; fi
    commit_config 1
    ensure_log_links
    log "3/$steps  校验证书、续期记录和交付路径"
    # 轻量安装通常只放行了代理端口。HTTP-01 首次验证需要新站点的 80 端口。
    if ((upgrading)); then firewall_sync existing; fi
    if [[ $how == restore ]]; then
        cert_record_matches "$cert_owner" "$CERT_DIR/fullchain.crt" || die '恢复证书与 ACME 记录不符，未发起签发'
    else
        issue_cert
    fi
    cert_ready || die '证书未就绪，停止后续部署'
    if [[ $how == selected ]]; then
        firewall_sync "$CONFIG_FIREWALL"
        config_apply_finish "$CONFIG_FIREWALL"
        finish_redeployment
        return 0
    fi
    log '4/5  部署 AdGuard Home、Bark 和维护任务'
    stack_apps "$how" "$restore_mode"
    if [[ $how == deploy ]]; then
        initial_notify
        config_apply_finish full
    fi
    # 恢复时仅应用恢复点内选择的设置。
    if [[ $restore_mode == deploy ]]; then
        guard_setup
        log '5/5  核对网络调优和监听'
        tuning_deploy
    else
        log '5/5  核对服务监听'
    fi
    health || die '整机应用部署后服务自检失败'
    if [[ $how == deploy ]]; then finish_redeployment; initial_complete; fi
    log '整机应用部署完成。通过菜单 5 → 1 查看服务诊断。'
}
stack_redeploy() { stack_apply restore "${1:-apps-only}"; }
stack_deploy() (
    if [[ $# == 0 && -t 0 && -t 1 && ! -e $STATE_DIR/settings.json ]]; then
        stack_wizard
        return
    fi
    if [[ ${2:-} == edit ]]; then lock_edit; else lock_manager; fi
    if [[ ${1:-deploy} == deploy ]]; then trap 'if (( $? != 0 )); then config_apply_hint; fi' EXIT; fi
    stack_apply "${1:-deploy}"
)
stack_wizard() {
    local config_policy=保留现有配置 has_saved=0 INITIAL_PLAN='' INITIAL_CHOICES=''
    begin_edit
    if [[ -s $STATE_DIR/settings.json ]]; then
        if ! command -v jq >/dev/null; then install_preview_jq; fi
        has_saved=1
    else
        load_config preflight
        defaults
        choose_mode || return 0
        install_profile
        if ((!INITIAL_READY)); then return 0; fi
    fi
    load_config
    if initial_pending; then
        initial_resume
        if [[ $INITIAL_PLAN == selected ]]; then install_plan components; return; fi
        config_policy=继续上次初装
    fi
    if is_light; then light_plan quick; return; fi
    check_domain_change
    validate_settings fields
    STAGE='' install_candidate_check preview 1
    ui_page '一键部署 > 确认范围'
    ui_row '参数' "$config_policy" "$DOMAIN"
    if ((!has_saved || INITIAL_READY)); then
        ui_row 独立端口 "$(ui_ports)"
        ui_row 请求路径 "$REAL_PATH" "$TLS_PATH"
        initial_summary 1 1
    fi
    ui_row '代理与网站' 'Xray、Geo、Nginx、ACME 按需签发'
    initial_security_summary || return 1
    if [[ -n ${INITIAL_TUNING:-} ]]; then
        ui_row '附加应用' 'AdGuard Home、Bark、UFW'
        profile_tuning_row || return 1
    elif ((has_saved && !INITIAL_READY)); then ui_row '附加应用' 'AdGuard Home、Bark、UFW，保留现有网络调优'
    else ui_row '附加应用' 'AdGuard Home、Bark、UFW 与网络调优'; fi
    if stack_plan_exists verify; then ui_row '每日维护' '保留现有时间和开关'
    elif [[ -n ${INITIAL_MAINTENANCE:-} ]]; then profile_schedule_row || return 1
    else ui_row '每日维护' '北京时间 03:15' '系统更新后按需重启'; fi
    ui_row '前提' '域名指向本机，公网 HTTP 80 可达'
    if ui_action_confirm '确认部署整机应用？' n; then stack_deploy deploy edit; fi
}
# 自选安装不接管独立任务。仅在用户选择维护并确认后，才把旧统一计划移入 root 的 crontab。
stack_plan_exists() {
    local rc=0
    daily_present || rc=$?
    ((rc<2)) || die '无法核对 root 定时任务，已停止安装'
    # 无统一计划时仍可能存在独立续期任务。无 crontab 的新机先装基础依赖。
    if [[ ${1:-} == verify ]] && { ((rc==0)) || command -v crontab >/dev/null; }; then
        (daily_reuse) || die '无法确认每日维护计划，请先在 5 → 3 核对'
    elif ((rc==0)); then
        (daily_edit_load) || die '无法确认每日维护项目，已停止安装'
    fi
    return "$rc"
}
stack_manage() {
    local key=$1
    case $key in
        bark-3) bark_status; return ;;
        bark-4) ui_action_confirm '安装或修复 Bark？首次安装会同步反代，修复仅处理后端，保留注册数据。' || return 0
            lock_manager
            stack_flags 0 1 preflight
            if ! bark_exists && ! bark_site_removed; then sync_bark; fi
            bark_repair
            stack_flags 0 1
            log '已保留维护开关，补装后请在 5 → 3 → 8 核对 Bark 自动更新。' ;;
        bark-5) ui_action_confirm '检查 Bark 新版本？仅更新时重启正在运行的服务。' || return 0; lock_manager; bark_update ;;
        bark-6) ui_action_confirm '启动 Bark 并同步受管防火墙规则？' n || return 0
            lock_manager; bark_start ;;
        bark-7) ui_action_confirm '临时停止 Bark？定时推送将暂停，保留开机启动设置和受管放行规则。' || return 0; lock_manager; bark_stop ;;
        bark-8) ui_action_confirm '重启 Bark？' || return 0; lock_manager; bark_restart ;;
        fw-1) LC_ALL=C ufw status verbose; return ;;
        fw-2) ui_action_confirm '启用并同步 UFW？标记现有标准双栈 TCP 放行规则，保留自定义规则，优先保护 SSH。' || return 0
            lock_manager; firewall_sync full; return ;;
        fw-3) stack_fw_check; log '防火墙端口核对通过'; return ;;
        *) die '无效应用操作' ;;
    esac
    firewall_sync
}
stack_uninstall_apps() (
    [[ $# == 4 && $* =~ ^[01](\ [01]){3}$ ]] || die '附加组件列表无效'
    local a=$1 b=$2 os=$3 n=$4 word=''
    if ((b || n)) && light_installed; then die '轻量模式不管理 Bark 或通知。'; fi
    if ((!a && !b && !os && !n)); then ui_feedback '未选择组件。'; return 0; fi
    if ((a)); then
        ui_row 'AdGuard Home' '移除程序和服务，关闭自动更新，本机 DNS 将停止'
        dns_agh_preflight || return 0
    fi
    if ((b)); then
        ui_row 'Bark 服务' '移除后端，关闭自动更新，推送将停止'
        bark_retained_site_hint
    fi
    if ((os)); then ui_row '每日维护' '关闭系统、AdGuard Home 和 Bark 自动更新'; fi
    if ((n)); then ui_row 'Bark 通知' '仅关闭定时通知，保留共用设备令牌和安全通知设置'; fi
    ui_row '保留' '应用数据、证书与手动备份'
    ask word '输入 REMOVE 确认，回车取消'
    [[ $word == REMOVE ]] || { ui_feedback '已取消，未卸载组件。'; return 0; }
    ui_report
    lock_manager
    if ((a || b)); then stack_flags "$a" "$b" preflight; fi
    if ((n)); then
        set +x
        local bn_enabled bn_custom bn_token bn_use_default
        notify_read scheduled || die '通知设置异常，未更改通知或卸载组件'
        if [[ $bn_enabled == false ]]; then
            n=0
            if ((!a && !b && !os)); then log '定时通知已关闭，无需修改。'; return 0; fi
        else
            bn_enabled=false
            notify_candidate || die '无法准备通知设置，未卸载组件'
        fi
    fi
    if ((b)) && bark_exists && ! bark_managed; then die 'Bark 服务不受管理，终止卸载'; fi
    local -a disabled=()
    if ((a)); then component_agh_managed || die '无法确认 AdGuard Home 归属，未移除组件或修改计划'; fi
    local -a cb_parts=(system)
    if ((a)); then cb_parts+=(agh); fi
    if ((b || n)); then cb_parts+=(bark); fi
    cb_before install "${cb_parts[@]}" || die '组件卸载前备份失败'
    local CB_SKIP=1
    if ((os)); then disabled=(os agh bark)
    else
        if ((a)); then disabled+=(agh); fi
        if ((b)); then disabled+=(bark); fi
    fi
    if ((${#disabled[@]})); then daily_disable "${disabled[@]}" || die '无法关闭对应的维护项目，取消组件卸载'; fi
    if ((a)); then agh_remove; fi
    if ((b)); then bark_uninstall; fi
    if ((n)); then
        install -d -m 700 "$STATE_DIR"
        xm_install "$WORK/notification" "$STATE_DIR/notify.json" 0600
    fi
    if ((a || b)); then
        if [[ -d $STATE_DIR ]]; then stack_flags "$a" "$b"; fi
        firewall_sync
    fi
    log '附加应用处理完成。代理、Nginx 与 ACME 可通过 1 → 3 → 1 分项卸载。'
)


# 全部定时维护共用一个 cron 条目。组件开关与计划时间分开，操作期间持管理锁。
# 仅迁移和冲突检测使用旧文件，正式计划统一写入 root crontab。
