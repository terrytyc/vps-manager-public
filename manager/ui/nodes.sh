show_node_settings() {
    local UI_LABEL_WIDTH=15
    require_v2
    if xray_intentionally_absent; then ui_title 'Xray 管理 > 保留的配置（未生效）'
    else ui_title 'Xray 管理 > 服务端配置'; fi
    if is_light; then
        ui_row 服务器 "$SERVER_IP" '轻量模式'
        ui_row 'REALITY 目标' "$DOMAIN:443"
        ui_row 'Vision 主入口' 443
        ui_row '独立端口' "$(ui_ports)"
        if ((P_REAL)); then ui_row 'XHTTP 路径' "$REAL_PATH"; fi
    else
        ui_row 域名 "$DOMAIN" 'HTTPS 网站 · 443'
        ui_title '入口与端口'
        ui_table 3 协议 共享端口 独立端口 \
            'REALITY + Vision' 443 "$(ui_port "$P_VIS")" \
            'REALITY + XHTTP' 443 "$(ui_port "$P_REAL")" \
            'TLS + XHTTP' 443 "$(ui_port "$P_TLS")"
        ui_title 'XHTTP · 服务端与客户端均为 auto'
        ui_table 2 协议 请求路径 REALITY "$REAL_PATH" TLS "$TLS_PATH"
        local shared=H2 direct=H2
        if site_h3 "$SITE"; then shared='H2 + H3'; fi
        if ((P_TLS==0)); then direct=停用
        elif xray_h3 "$CONF" "$P_TLS"; then direct='H2 + H3'; fi
        ui_row 'TLS 传输' "共享 $shared" "独立 $direct"
    fi
    ui_title 'DNS 与分流'
    ui_row 出站策略 "$DOMAIN_STRATEGY"
    ui_row '普通 DNS 回退' "$(jq -r "${DNS_VIEW_JQ}dns_fallback" <<<"$DNS_JSON")"
    dns_show
}
edit_identity() {
    begin_edit
    require_v2
    case $1 in
        reality-3) ask ID '新 UUID 或自定义 ID' secret ;;
        reality-1) ask PRIV 'REALITY 私钥，输入 r 随机生成密钥对' secret ;;
        reality-2) ask SID '新 ShortID' secret ;;
        *) die '无效参数' ;;
    esac
    apply_changes 0 0
}
# 三种入口共用同一套操作。443 始终启用，独立端口为 0 才停用。
edit_transport() {
    local port=$1 protocol=$2 op=$3 selected='' saved=LAST_$1
    case $op in
        port)
            if [[ ${!port} == 0 ]]; then ui_feedback '独立入口已停用，请选择启用独立入口。'; return 0; fi
            selected=${!port}
            ask selected "$protocol 独立端口"
            if [[ ! $selected =~ ^[1-9][0-9]{0,4}$ || $selected -gt 65535 ]]; then
                ui_feedback '请输入 1 至 65535 的有效端口号。停用请使用独立开关。'
                return 0
            fi
            printf -v "$port" '%s' "$selected" ;;
        toggle)
            if [[ ${!port} == 0 ]]; then
                selected=${!saved:-}
                if [[ -z $selected ]]; then
                    printf -v "$port" ''
                    random_ports
                    selected=${!port}
                fi
                ask selected "$protocol 启用端口"
                if [[ ! $selected =~ ^[1-9][0-9]{0,4}$ || $selected -gt 65535 ]]; then
                    ui_feedback '独立端口须为 1 至 65535，入口仍停用。'; return 0
                fi
                printf -v "$port" '%s' "$selected"
            else
                printf -v "$saved" '%s' "${!port}"
                printf -v "$port" '%s' 0
            fi ;;
        path)
            case $port in
                P_REAL) ask REAL_PATH 'REALITY XHTTP 路径'; REAL_PATH="/${REAL_PATH#/}" ;;
                P_TLS) ask TLS_PATH 'TLS XHTTP 路径'; TLS_PATH="/${TLS_PATH#/}"; TLS_PATH="${TLS_PATH%/}/" ;;
            esac ;;
        *) die '无效入口设置' ;;
    esac
    apply_changes 0 0
}
transport_ui() {
    local UI_FOCUS=''
    local protocol port op action toggle
    case $1 in
        1) protocol='REALITY + Vision'; port=P_VIS ;;
        2) protocol='REALITY + XHTTP'; port=P_REAL ;;
        3) protocol='TLS + XHTTP'; port=P_TLS ;;
        *) die '无效协议' ;;
    esac
    while :; do
        # 编辑子进程直接使用本轮菜单显示的配置，写入仍由 lock_edit 负责。
        begin_edit
        require_v2
        ui_page "Xray 配置 > $protocol"
        if is_light; then
            if [[ $port == P_TLS ]]; then ui_feedback '轻量模式未启用 TLS XHTTP。'; return 0; fi
            if [[ $port == P_VIS ]]; then ui_row 主入口 443; fi
        else ui_row 共享端口 443; fi
        ui_row 独立端口 "$(ui_port "${!port}")"
        toggle=1
        if [[ ${!port} == 0 ]]; then toggle=0; fi
        if [[ $port == P_REAL ]]; then ui_row 'XHTTP 路径' "$REAL_PATH"
        elif [[ $port == P_TLS ]]; then ui_row 'XHTTP 路径' "$TLS_PATH"; fi
        printf '\n'
        if ((toggle)); then ui_options 1 '设置独立端口'; fi
        ui_options 2 "$(ui_toggle 独立入口 "$toggle" 启用 停用)"
        if [[ $port == P_VIS ]]; then ui_options 0 '返回上一级'
        elif is_light; then ui_options 3 '修改路径' 0 '返回上一级'
        else ui_options 3 '修改路径（两个入口共用）' 0 '返回上一级'; fi
        ui_choice op
        case "$port:$op" in
            *:0) return 0 ;;
            *:1) action=port ;;
            *:2) action=toggle ;;
            P_REAL:3|P_TLS:3) action=path ;;
            *) ui_warn '无效选项'; continue ;;
        esac
        ui_run edit_transport "$port" "$protocol" "$action"
    done
}
# 末级菜单只接收脚本内的操作名和标签。等待下一次选择时不持有操作锁。
ui_actions() {
    local UI_FOCUS=''
    local title=$1 callback=$2 group=$3 op i label
    shift 3
    while :; do
        ui_page "$title"
        if [[ $group == service ]]; then ui_row "AdGuard Home" "$(service_badge AdGuardHome)"; printf '\n'; fi
        i=1
        for label in "$@"; do ui_options "$i" "$label"; i=$((i+1)); done
        ui_options 0 '返回上一级'
        ui_choice op
        case $op in
            0) return 0 ;;
            [1-9])
                if ((op>$#)); then ui_warn '无效选项'; continue; fi
                case "$group-$op" in
                    logs-*|nginx-1|nginx-2|acme-3) ui_result -t "$title > ${!op}" "$callback" "$group-$op" ;;
                    *) ui_run "$callback" "$group-$op" ;;
                esac ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
xray_selfcheck() {
    local FAILED_CHECKS=0
    lock_manager read
    require_v2
    ui_title 'Xray 管理 > 配置与入口自检'
    diagnose_item 'Xray 配置语法' xray_check "$XRAY" "$CONF"
    diagnose_item "共享入口、独立端口及 $DOMAIN_STRATEGY 出站策略" diagnose_inbounds
    if config_apply_pending; then config_apply_hint; FAILED_CHECKS=$((FAILED_CHECKS+1))
    else diagnose_item '运行配置与保存参数一致' xray_compare; fi
    if ((FAILED_CHECKS)); then log '自检发现异常，请在 1 → 5 查看差异。'; return 3; fi
}
xray_compare() (
    local STAGE file=06_tls_xhttp_standalone.json
    # ui_run 为每次自检创建临时工作目录。
    # shellcheck disable=SC2031
    STAGE=$(mktemp -d "$WORK/compare.XXXXXXXX")
    render_all
    if ((P_TLS)) && ! cmp -s "$CONF/$file" "$STAGE/config/$file" &&
        xray_h2_compatible "$CONF/$file" "$STAGE/config/$file"; then
        cp -- "$CONF/$file" "$STAGE/config/$file" || exit 1
    fi
    diff -qr "$CONF" "$STAGE/config" >/dev/null || die '磁盘配置与已保存参数不一致'
)
xray_config_ui() {
    local UI_FOCUS=''
    local op light=0
    if light_installed; then light=1; fi
    while :; do
        ui_page 'Xray 管理 > 修改配置'
        ui_options 1 'REALITY + Vision' 2 'REALITY + XHTTP'
        if ((!light)); then ui_options 3 'TLS + XHTTP'; fi
        ui_options 4 '身份与密钥'
        ui_options 5 'DNS 分流与出站策略'
        if ((light)); then ui_options 6 '服务器 IP' 7 'REALITY 目标'; fi
        ui_options 0 '返回上一级'
        ui_choice op
        case $op in
            [1-3]) ui_run transport_ui "$op" ;;
            4) ui_actions 'Xray 配置 > 身份与密钥' edit_identity reality 'REALITY 密钥对' 'ShortID' 'UUID / 自定义 ID' ;;
            5) ui_run edit_dns ;;
            6) if ((light)); then ui_run light_edit_endpoint ip; fi ;;
            7) if ((light)); then ui_run light_edit_endpoint target; fi ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
nodes_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page 'Xray 管理'
        if xray_intentionally_absent; then
            if (diagnose_removed_xray) >/dev/null 2>&1; then
                ui_row 服务状态 'Xray 已卸载' '可在 1 → 1 补装'
            else
                ui_row 服务状态 'Xray 卸载状态异常' '请在 5 → 1 核对服务单元'
            fi
            if [[ -s $STATE_DIR/settings.json && -s $CONF/01_reality_vision_443.json ]]; then
                ui_options 1 '查看保留的配置'
            fi
            ui_options 0 '返回主菜单'
            ui_choice op
            case $op in
                0) return 0 ;;
                1) if [[ -s $STATE_DIR/settings.json && -s $CONF/01_reality_vision_443.json ]]; then ui_result show_node_settings; fi ;;
            esac
            continue
        fi
        if [[ -s $STATE_DIR/settings.json ]]; then
            read_state "$STATE_DIR/settings.json"
            ui_row 服务状态 "$(service_badge xray)"
            ui_row 共享端口 443
            ui_row 独立端口 "$(ui_ports)"
        else ui_warn '尚未部署，请先选择 1 → 1 安装。'; fi
        printf '\n'
        ui_options 1 '查看服务端配置' 2 '客户端参数、链接与二维码'
        ui_options 3 '修改配置' 4 '配置与入口自检'
        ui_options 5 '重启 Xray' 0 '返回主菜单'
        ui_choice op
        case $op in
            1) ui_result show_node_settings ;;
            2) ui_run clients ;;
            3) ui_run xray_config_ui ;;
            4) ui_result xray_selfcheck ;;
            5) ui_run service_action xray-restart ;;
            0) return 0 ;; *) ui_warn '无效选项' ;;
        esac
    done
}
# 组件备份。策略独立于待恢复的应用设置，自动操作共用外层的管理锁。
