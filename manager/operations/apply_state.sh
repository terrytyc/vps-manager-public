# 仅保存尚未应用的本机动作，不保存参数或可执行文本。恢复备份有自己的重试记录。
config_apply_pending() {
    [[ -e $STATE_DIR/config.pending-apply || -L $STATE_DIR/config.pending-apply ]]
}
# shellcheck disable=SC2034  # 通过 nameref 写入调用方的动作数组。
config_apply_read() {
    local -n cfg_target=$1
    local file=$STATE_DIR/config.pending-apply
    local -a cfg_lines=()
    [[ -f $file && ! -L $file && $(stat -c '%a:%u:%h' "$file") == 600:0:1 &&
       $(stat -c %s "$file") -lt 96 ]] || return 1
    mapfile -t cfg_lines < "$file" || return 1
    [[ ${#cfg_lines[@]} == 1 && ${cfg_lines[0]} =~ ^v1\ ([01])\ (keep|start|restart)\ (keep|start|reload|restart)\ (none|existing|full)$ ]] || return 1
    cfg_target[@daemon]=${BASH_REMATCH[1]}
    cfg_target[@xray]=${BASH_REMATCH[2]}
    cfg_target[@nginx]=${BASH_REMATCH[3]}
    cfg_target[@ufw]=${BASH_REMATCH[4]}
}
config_apply_summary() {
    local -A cfg_saved=()
    local -a cfg_labels=()
    local IFS=、
    config_apply_read cfg_saved || return 1
    if [[ ${cfg_saved[@daemon]} == 1 ]]; then cfg_labels+=(systemd); fi
    if [[ ${cfg_saved[@xray]} != keep ]]; then cfg_labels+=(Xray); fi
    if [[ ${cfg_saved[@nginx]} != keep ]]; then cfg_labels+=(Nginx); fi
    case ${cfg_saved[@ufw]} in
        existing) cfg_labels+=(UFW) ;;
        full) cfg_labels+=('启用并同步 UFW') ;;
    esac
    if ((!${#cfg_labels[@]})); then cfg_labels+=('服务与监听复核'); fi
    printf '%s' "${cfg_labels[*]}"
}
# 已停服务按计划启动。运行中仅补未完成的重启或重载，保留本次计划中更强的动作。
config_apply_merge() {
    local -n cfg_planned=$1
    local -A cfg_left=()
    local name
    config_apply_read cfg_left || die '配置待应用记录异常，请核对 config.pending-apply'
    if [[ ${MODE:-full} == light && ${cfg_left[@nginx]} != keep ]]; then
        die '仍有未完成的 Nginx 操作，请先核对原部署的待应用记录。'
    fi
    for name in @daemon @xray @nginx; do
        case ${cfg_planned[$name]}:${cfg_left[$name]} in
            0:1|keep:restart|keep:reload|reload:restart) cfg_planned[$name]=${cfg_left[$name]} ;;
        esac
    done
    cfg_planned[@ufw]=${cfg_left[@ufw]}
}
config_apply_save() {
    local -n cfg_remaining=$1
    local draft=$WORK/.config-apply-draft
    printf 'v1 %s %s %s %s\n' "${cfg_remaining[@daemon]}" "${cfg_remaining[@xray]}" \
        "${cfg_remaining[@nginx]}" "${cfg_remaining[@ufw]}" >"$draft" &&
        xm_install "$draft" "$STATE_DIR/config.pending-apply" 0600 || die '未能记录配置应用进度，请核对 1 → 6'
}
# 分项卸载逐步核销。先取消已移除的 Xray 动作，防火墙同步成功后才核销 existing。
config_apply_removed_step() {
    config_apply_pending || return 0
    local -A remaining=()
    if ! config_apply_read remaining; then
        if [[ $1 == xray ]]; then log '配置待应用记录异常，已保留原记录，请核对 config.pending-apply。'; fi
        return 0
    fi
    case $1 in
        xray)
            [[ ${remaining[@xray]} != keep ]] || return 0
            remaining[@xray]=keep ;;
        existing)
            [[ ${remaining[@ufw]} == existing ]] || return 0
            remaining[@ufw]=none ;;
        *) return 1 ;;
    esac
    if [[ ${remaining[@daemon]} == 0 && ${remaining[@xray]} == keep &&
          ${remaining[@nginx]} == keep && ${remaining[@ufw]} == none ]]; then
        rm -f -- "$STATE_DIR/config.pending-apply" || die 'Xray 已移除，但待应用记录清理失败'
    else
        config_apply_save remaining
    fi
}
# 外层合并同步 UFW 时，必须等同步成功再清除，不能从一次普通的重启推断整次操作已完成。
config_apply_finish() {
    config_apply_pending || return 0
    local -A cfg_left=()
    config_apply_read cfg_left && [[ ${cfg_left[@daemon]} == 0 && ${cfg_left[@xray]} == keep &&
        ${cfg_left[@nginx]} == keep && ( ${cfg_left[@ufw]} != full || $1 == full ) ]] ||
        die '配置仍有未完成的应用步骤，请在 1 → 6 核对'
    rm -f -- "$STATE_DIR/config.pending-apply" || die '服务已核对，但配置待应用记录清理失败'
}
# 首页、自检和维护任务都可能尚未加载域名，只依据已保存的参数判断首签状态。
config_apply_status() {
    local steps DOMAIN next light=0
    if declare -F light_installed >/dev/null && light_installed; then light=1; fi
    steps=$(config_apply_summary) || steps='记录异常'
    if [[ ! -s $STATE_DIR/settings.json || ! -x $XRAY || ( $light == 0 && ! -f $NG_MAIN ) ]] || xray_intentionally_absent; then
        next='请到 1 → 1 补齐安装'
    elif ((!light)) && DOMAIN=$(jq -er '.DOMAIN | strings | select(length>0)' "$STATE_DIR/settings.json" 2>/dev/null) &&
         cert_temporary; then
        next='仍在使用临时证书。核对域名解析、Nginx 和公网 HTTP 80 后，先到 4 → 4 → 1 复用或申请证书，再到 1 → 6 补应用、1 → 4 检查剩余组件'
    else
        next='请到 1 → 6 核对并补应用'
    fi
    printf '配置应用未完成（%s），%s。' "$steps" "$next"
}
config_apply_hint() {
    if config_apply_pending; then log "$(config_apply_status)"; fi
    if initial_pending; then log "初装未完成，请回到安装向导继续。"; fi
}
# 只承认新的受管 Xray 进程加载当前磁盘配置、接手对应监听后的重启。
config_xray_loaded() (
    local pid QUIET_REALITY=1
    pid=$(systemctl show -p MainPID --value xray) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef $XRAY ]] || return 1
    cmp -s "/proc/$pid/cmdline" <(printf '%s\0' "$XRAY" run -confdir "$CONF") || return 1
    grep -Fzxq "XRAY_LOCATION_ASSET=$SHARE" "/proc/$pid/environ" || return 1
    require_v2 && xray_compare && health "$pid" &&
        [[ $(systemctl show -p MainPID --value xray) == "$pid" ]]
)
config_restart_xray() {
    local -A cfg_restart_actions=()
    local before_id='' before_pid='' verify=0
    xray_check "$XRAY" "$CONF" || return 1
    if config_apply_pending && config_apply_read cfg_restart_actions &&
       [[ ${cfg_restart_actions[@daemon]} == 0 && ${cfg_restart_actions[@xray]} != keep ]]; then
        verify=1
        before_pid=$(systemctl show -p MainPID --value xray) || return 1
        before_id=$(systemctl show -p InvocationID --value xray) || return 1
    fi
    systemctl restart xray || return 1
    sleep 2
    systemctl is-active --quiet xray || return 1
    if ((verify)); then
        if ! { [[ $before_pid == 0 ]] || xm_process_changed; } || ! config_xray_loaded; then
            die '未能确认新进程已加载配置并接手监听。已保留待应用步骤，请到 1 → 6 核对。'
        fi
        ri_clear_confirmed_update || return 1
        cfg_restart_actions[@xray]=keep
        config_apply_save cfg_restart_actions
        if [[ ${cfg_restart_actions[@nginx]} == keep && ${cfg_restart_actions[@ufw]} == none ]]; then config_apply_finish none; fi
    fi
    log 'Xray 已重启'
    config_apply_hint
}
config_apply_check_preview() {
    if [[ -f $STAGE/.pending-before ]]; then
        [[ ! -L $STATE_DIR/config.pending-apply && -f $STATE_DIR/config.pending-apply ]] &&
            cmp -s "$STAGE/.pending-before" "$STATE_DIR/config.pending-apply" ||
            die '待应用步骤已变化，请重新预览'
    elif [[ -s $STAGE/.plan.json ]] && config_apply_pending; then
        die '存在新的待应用步骤，请先在 1 → 6 核对'
    fi
}
