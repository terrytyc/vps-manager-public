ask_identity() {
    ask ID "UUID 或自定义 ID" secret
    ask SID "ShortID" secret
    ask PRIV "REALITY 私钥，输入 r 随机生成" secret
}
ask_install_port() {
    local field=$1 label=$2 chosen
    while :; do
        chosen=${!field}
        if [[ $chosen == 0 ]]; then chosen=停用; fi
        ask chosen "$label 独立端口"
        if [[ $chosen == [nN] || ( $chosen == 停用 && ${!field} == 0 ) ]]; then
            if [[ ${!field} != 0 ]]; then printf -v "LAST_$field" '%s' "${!field}"; fi
            chosen=0
        elif [[ ! $chosen =~ ^[1-9][0-9]{0,4}$ || $chosen -gt 65535 ]]; then
            ui_warn '请输入 1 至 65535 的端口号，或输入 n 跳过该入口。'
            continue
        fi
        break
    done
    printf -v "$field" '%s' "$chosen"
}
ask_ports() {
    ui_row 共享入口 "443 始终启用" "输入端口号启用，输入 n 停用，回车保留"
    ask_install_port P_VIS 'REALITY Vision'
    ask_install_port P_REAL 'REALITY XHTTP'
    if ! is_light; then ask_install_port P_TLS 'TLS XHTTP'; fi
}
ask_paths() {
    ask REAL_PATH "REALITY XHTTP 路径"
    if ! is_light; then ask TLS_PATH "TLS XHTTP 路径"; fi
    REAL_PATH="/${REAL_PATH#/}"
    TLS_PATH="/${TLS_PATH#/}"; TLS_PATH="${TLS_PATH%/}/"
}

# 空输入只在提示明确写出时生成随机值。不会把私有字段放进菜单或命令行。
initial_secret() {
    local value=''
    IFS= read -rs -p "$(ui_prompt "$2")" value || die '输入已结束，未提交安装'
    if [[ -t 0 ]]; then printf '\n'; fi
    printf -v "$1" '%s' "$value"
}
initial_manual() {
    local confirm=''
    initial_secret ID 'UUID 或自定义 ID（回车随机）'
    initial_secret SID 'ShortID（回车随机）'
    initial_secret PRIV 'REALITY 私钥（回车随机）'
    ask_ports
    ask_paths
    if ((!has_saved)); then
        if [[ ! -e $AGH_CONF ]] && { ! is_light || ((LIGHT_AGH)); }; then
            initial_secret INSTALL_AGH_PASSWORD 'AdGuard Home 新账号密码（12 至 72 字节，回车随机）'
            if [[ -n $INSTALL_AGH_PASSWORD ]]; then
                agh_password_valid || { ui_warn '密码长度或格式无效。'; return 1; }
                initial_secret confirm '再次输入 AdGuard Home 密码'
                [[ $INSTALL_AGH_PASSWORD == "$confirm" ]] || { ui_warn '两次输入的密码不同。'; return 1; }
            fi
        fi
        if ! is_light && [[ ! -e $STATE_DIR/notify.json ]]; then
            initial_secret INSTALL_BARK_TOKEN 'Bark 设备令牌（可选，回车不启用推送）'
            if [[ -n $INSTALL_BARK_TOKEN ]] && ! notify_valid "$INSTALL_BARK_TOKEN"; then
                ui_warn 'Bark 令牌应为 8 到 128 个字母、数字、下划线或短横线。'
                return 1
            fi
        fi
    fi
}
initial_security_mode() {
    if guard_keep_policy; then printf '保留现有策略'
    else profile_security_label; fi
}
initial_security_summary() {
    local label
    profile_security_preflight || return 1
    label=$(initial_security_mode) || return 1
    ui_row '安全防护' "$label"
    if [[ $label == 主动拦截 ]]; then ui_warn '将启用拦截。请确认新机管理地址和白名单适用。'; fi
}
initial_summary() {
    if [[ -n ${INITIAL_XRAY_DNS:-} ]]; then ui_row 'Xray DNS' '使用本次草稿的分流设置'; fi
    if (( $1 )) && [[ ! -e $AGH_CONF ]]; then
        if [[ -n ${INITIAL_AGH_DNS:-} ]]; then ui_row 'AdGuard DNS' '按文件设置，未指定的列表沿用默认值'; fi
        if [[ -n $INSTALL_AGH_HASH || -n $INSTALL_AGH_PASSWORD ]]; then ui_row 'AdGuard Home' '使用指定的新账号密码'
        else ui_row 'AdGuard Home' '随机密码，安装后从管理目录的 agh-initial.txt 取回'; fi
    fi
    if (( $2 )) && [[ ! -e $STATE_DIR/notify.json ]]; then
        if [[ -n $INSTALL_BARK_TOKEN && ${INSTALL_BARK_ENABLED:-} == false ]]; then
            ui_row 'Bark 通知' '保留设备令牌，关闭定时通知'
        elif [[ -n $INSTALL_BARK_TOKEN ]]; then ui_row 'Bark 通知' '使用已提供的令牌，启用定时通知'
        else ui_row 'Bark 通知' '未提供设备令牌，推送关闭'; fi
    fi
}
