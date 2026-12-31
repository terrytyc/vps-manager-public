choose_mode() {
    local op UI_FOCUS=''
    ui_page '安装与重装 > 部署模式'
    ui_options 1 '完整模式（有域名）  网站、证书与全部入口'
    ui_options 2 '轻量模式（无域名）  公网 IP、REALITY 与独立 DNS'
    ui_options 0 '返回上一级'
    ui_choice op
    case $op in
        1) defaults full ;;
        2) defaults light ;;
        *) return 1 ;;
    esac
}
light_ip_ui() {
    local address=$SERVER_IP
    if [[ -z $address ]]; then address=$(light_endpoint detect) || return 1; fi
    ask address '客户端连接的服务器公网 IP（NAT 主机请手填）'
    if [[ -n $address ]] && light_endpoint ip "$address"; then SERVER_IP=$address
    else ui_warn '请提供有效的 IPv4 或 IPv6 地址。'; fi
}
light_target_ui() {
    local file=${1:-$INITIAL_FILE} host='' REPLY i=0
    local -a targets=()
    if [[ -f $file && ! -L $file ]]; then
        mapfile -t targets < <(initial_data targets "$file")
    fi
    ui_page '轻量模式 > REALITY 目标'
    ui_row '站点要求' '使用自己管理或获准使用的 HTTPS 站点，443 端口支持 TLS 1.3、X25519 和 HTTP/2。'
    ui_row '流量说明' '握手和未通过认证的连接可能访问目标。只检查选定的站点。'
    if ((${#targets[@]})); then
        for host in "${targets[@]}"; do i=$((i+1)); ui_row "$i" "$host"; done
        i=$((i+1))
        ui_row "$i" '手工输入'
        ui_index '选择目标，0 返回' "$i"
        [[ $REPLY =~ ^[1-9][0-9]?$ ]] && ((REPLY<=i)) || return 0
        if ((REPLY<i)); then DOMAIN=${targets[REPLY-1]}; return 0; fi
    fi
    host=$DOMAIN
    ask host '目标主机名（不带协议、端口和路径）'
    if [[ -n $host ]] && (DOMAIN=$host; validate_domain); then DOMAIN=$host; fi
}
light_editor() {
    local UI_FOCUS='' op field n=0
    local -a names=("${FIELDS[@]}" SERVER_IP DNS_JSON LAST_P_VIS LAST_P_REAL) original=()
    for field in "${names[@]}"; do original+=("${!field-}"); done
    while :; do
        ui_page '轻量模式 > 安装参数'
        ui_options 1 "服务器 IP     $SERVER_IP" 2 "REALITY 目标  $DOMAIN"
        ui_options 3 'UUID 或自定义 ID（隐藏）' 4 'ShortID（隐藏）' 5 'REALITY 密钥（隐藏）'
        ui_options 6 "独立端口      Vision $(ui_port "$P_VIS")  XHTTP $(ui_port "$P_REAL")"
        ui_options 7 "XHTTP 路径    $REAL_PATH" 8 "DNS 与分流    $DOMAIN_STRATEGY"
        ui_options 9 '保留草稿，下一步' 0 '放弃本页编辑'
        ui_choice op
        case $op in
            1) light_ip_ui ;;
            2) light_target_ui "${INITIAL_TARGET_FILE:-$INITIAL_FILE}" ;;
            3) ask ID 'UUID 或自定义 ID' secret ;;
            4) ask SID 'ShortID' secret ;;
            5) ask PRIV 'REALITY 私钥，输入 r 随机生成' secret ;;
            6) ask_ports ;;
            7) ask_paths ;;
            8) install_preview_jq; dns_menu install ;;
            9) if (validate_settings fields); then config_policy=自定义参数; return 0; fi; ui_pause ;;
            0)
                for field in "${names[@]}"; do printf -v "$field" '%s' "${original[n]}"; n=$((n+1)); done
                return 0 ;;
        esac
    done
}
light_edit_endpoint() {
    begin_edit
    require_v2
    is_light || die '模式已变更，请重新进入。'
    local old_ip=$SERVER_IP old_target=$DOMAIN
    case $1 in ip) light_ip_ui ;; target) light_target_ui ;; esac
    if [[ $SERVER_IP == "$old_ip" && $DOMAIN == "$old_target" ]]; then
        ui_feedback '未修改配置。'
        return 0
    fi
    light_target_check || return 1
    apply_changes 0 0
}
light_plan() {
    local entrance=$1 UI_FOCUS='' op observed has_jobs=0 configured_agh=0
    local light_fw=1 light_tune=1 light_guard=1 light_jobs=1 replayed=0
    local -a UI_ITEMS=([0]=返回上一级 [1]='[✓] Xray（必选）' [2]='[✓] Geo 规则库（必选）'
                       [8]='编辑安装参数' [9]='预览并确认安装')
    observed=$(install_read_components)
    if stack_plan_exists; then has_jobs=1 light_jobs=0; fi
    if [[ -x $AGH_BIN && -f $AGH_CONF ]]; then configured_agh=1 LIGHT_AGH=1; fi
    if ((has_saved)); then
        light_fw=0 light_tune=0 light_guard=0
        if [[ -s $STATE_DIR/stack.json ]] && jq -e '.agh==true' "$STATE_DIR/stack.json" >/dev/null; then LIGHT_AGH=1; fi
    fi
    if [[ $entrance == custom ]]; then
        light_editor
        if [[ $config_policy != 自定义参数 ]]; then return 0; fi
    fi
    if [[ ${INITIAL_PLAN:-} == light ]]; then
        read -r light_fw light_jobs light_guard light_tune <<<"$INITIAL_CHOICES"
        if ((has_jobs)); then light_jobs=0; fi
    fi
    while ((!replayed)); do
        UI_ITEMS[3]="$(ui_mark "$light_fw") 启用并同步 UFW"
        UI_ITEMS[4]="$(ui_mark "$light_tune") BBR 与网络调优"
        if [[ -n ${INITIAL_TUNING:-} ]]; then UI_ITEMS[4]="$(ui_mark "$light_tune") 按初装文件设置网络调优"; fi
        UI_ITEMS[5]="$(ui_mark "$light_guard") 安全防护（$(initial_security_mode)）"
        UI_ITEMS[6]="$(ui_mark "$light_jobs") 新建每日维护计划"
        if [[ -n ${INITIAL_MAINTENANCE:-} ]]; then UI_ITEMS[6]="$(ui_mark "$light_jobs") 按初装文件设置每日维护"; fi
        if ((has_jobs)); then UI_ITEMS[6]='保留现有维护计划'; fi
        UI_ITEMS[7]="$(ui_mark "$LIGHT_AGH") AdGuard Home（仅本机）"
        if ((configured_agh)); then UI_ITEMS[7]='[✓] 保留本机 AdGuard Home'; fi
        if [[ ${INITIAL_PLAN:-} == light ]]; then op=9 replayed=1
        else ui_multi op '轻量模式 > 组件清单' '  不安装 Nginx、ACME 或 Bark。未勾选的已有系统设置保持不变。'; fi
        case $op in
            1|2) ui_feedback 'Xray 和 Geo 为必选项。' ;;
            3) light_fw=$((1-light_fw)) ;;
            4) light_tune=$((1-light_tune)) ;;
            5) light_guard=$((1-light_guard)) ;;
            6) if ((has_jobs)); then ui_feedback '已有计划，请在 5 → 3 调整。'
               else light_jobs=$((1-light_jobs)); fi ;;
            7)
                if ((configured_agh)); then ui_feedback '如需移除，请使用组件卸载。'; continue; fi
                if [[ $DNS_JSON == "$(light_dns "$LIGHT_AGH")" ]]; then DNS_JSON=$(light_dns "$((1-LIGHT_AGH))"); fi
                LIGHT_AGH=$((1-LIGHT_AGH)) ;;
            8) light_editor ;;
            9)
                ui_page '轻量模式 > 安装预览'
                if ((replayed)); then
                    ui_row 继续初装 "${UI_ITEMS[7]}" "${UI_ITEMS[3]}"
                    ui_row 系统设置 "${UI_ITEMS[4]}" "${UI_ITEMS[5]}" "${UI_ITEMS[6]}"
                fi
                if ! light_target_check; then ui_pause; continue; fi
                if ((LIGHT_AGH)) && service_paused AdGuardHome; then
                    ui_row 'AdGuard Home' '保持临时停止'
                    (light_agh_inactive deploy) || { ui_pause; continue; }
                elif ((!LIGHT_AGH)) && [[ $DNS_JSON != "$(light_dns)" ]]; then
                    dns_agh_preflight planned || { ui_pause; continue; }
                fi
                STAGE='' install_candidate_check preview 1
                ui_row 服务器 "$SERVER_IP" 'Vision 443'
                ui_row 'TLS 目标' "$DOMAIN" 'TLS 1.3、X25519 和 HTTP/2 已通过'
                ui_row '独立端口' "$(ui_ports)"
                ui_row 'XHTTP 路径' "$REAL_PATH"
                ui_row 'DNS 分流' "$DOMAIN_STRATEGY"
                initial_summary "$LIGHT_AGH" 0
                if ((light_guard)); then initial_security_summary || { ui_pause; continue; }; fi
                if ((light_jobs)); then
                    if [[ -n ${INITIAL_MAINTENANCE:-} ]]; then profile_schedule_row || { ui_pause; continue; }
                    else ui_row 每日维护 '北京时间 03:15，系统更新后按需重启'; fi
                fi
                if ((light_tune)) && [[ -n ${INITIAL_TUNING:-} ]]; then profile_tuning_row || { ui_pause; continue; }; fi
                if ((has_saved)); then ui_warn '将按当前草稿重新生成 Xray 配置，可能短暂中断连接。'; fi
                if ! ui_action_confirm '确认应用轻量模式安装计划？' n; then continue; fi
                (
                    lock_edit
                    [[ $(install_read_components) == "$observed" ]] || die '已安装组件发生变化，请重新预览。'
                    light_apply deploy previewed
                )
                return ;;
            0) return 0 ;;
        esac
    done
}
