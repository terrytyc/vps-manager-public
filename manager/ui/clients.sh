# 与部署共用入站模板。只比对所选入口及其实际依赖，整批核对完成后才输出第一条链接。
client_export_guard() (
    local index=$1 i file STAGE recorded_pub=$PUB
    validate_settings fields || exit 1
    if ((index<0 || index%3!=2)); then
        if [[ ! $PUB =~ ^[A-Za-z0-9_-]{43}$ || $PRIV == r ||
              ! -f $CONF/pubkey.txt || -L $CONF/pubkey.txt || $PUB != "$(<"$CONF/pubkey.txt")" ]]; then
            die 'REALITY 密钥记录不完整或公钥不一致，请先在 2 → 4 自检。'
        fi
        keypair || exit 1
        [[ $recorded_pub == "$PUB" ]] || die 'REALITY 公钥与当前私钥不匹配，未导出。请在 2 → 4 自检。'
    fi
    STAGE=$(mktemp -d "$WORK/export.XXXXXXXX") || exit 1
    trap 'rm -rf -- "$STAGE"' EXIT
    mkdir "$STAGE/config" || exit 1
    save_state "$STAGE/settings.json" || exit 1
    render_inbounds || exit 1
    for i in "${!names[@]}"; do
        # 共享 XHTTP 依赖 443 前端。独立端口不依赖 443 分片。
        if ((index>=0 && i!=index && !(index<3 && i==0))); then continue; fi
        printf -v file '%02d_%s.json' "$((i+1))" "${names[i],,}"
        if [[ ${ports[i]} == 0 ]]; then
            [[ ! -e $CONF/$file && ! -L $CONF/$file ]] || die "已停用的入口仍有 $file，未导出。请先在 2 → 4 自检。"
            continue
        fi
        [[ -s $CONF/$file && -f $CONF/$file && ! -L $CONF/$file ]] ||
            die "缺少有效入站 $file，未导出。请先在 2 → 4 自检。"
        if ! jq -es --slurpfile expected "$STAGE/config/$file" 'length==1 and .==$expected' "$CONF/$file" >/dev/null 2>&1; then
            if ((i==5)) && xray_h2_compatible "$CONF/$file" "$STAGE/config/$file"; then continue; fi
            die "入站 $file 与保存参数不一致，未导出。请先在 2 → 4 自检。"
        fi
    done
    if is_light; then return 0; fi
    if ((index<0 || index==2)); then
        [[ -s $SITE && -f $SITE && ! -L $SITE ]] && { cmp -s "$SITE" <(render_site) || cmp -s "$SITE" <(render_site h2); } ||
            die '共享 TLS XHTTP 的 Nginx 站点与模板不一致，未导出。请在 1 → 4 自检。'
    fi
    if ((index<0 || index%3==2)); then
        cert_ready || die 'TLS 证书、私钥或域名校验失败，未导出。请在 4 → 4 检查。'
    fi
)
# 保留离线导出。待应用记录只反映服务动作，不能据此断言某个端口已经可用或不可用。
client_apply_warning() {
    config_apply_pending || return 0
    local index=$1 scope='' detail=''
    local -A cfg_client_actions=()
    if ! config_apply_read cfg_client_actions; then
        ui_warn '待应用记录异常。仅按磁盘配置导出，请先到 1 → 6 核对。'
        return 0
    fi
    if [[ ${cfg_client_actions[@xray]} != keep ]]; then
        scope='Xray 配置待应用'
    elif [[ ${cfg_client_actions[@nginx]} != keep ]]; then
        if ! is_light && ((index<0 || index==2)); then scope='共享 TLS XHTTP 的 Nginx 配置待应用'; fi
    elif [[ ${cfg_client_actions[@daemon]} == 1 ]]; then scope='systemd 配置待应用'
    elif [[ ${cfg_client_actions[@ufw]} == none ]]; then scope='服务与监听待复核'; fi
    if [[ ${cfg_client_actions[@ufw]} != none ]]; then detail='防火墙规则待同步'; fi
    if [[ -n $scope || -n $detail ]]; then
        if [[ -n $scope && -n $detail ]]; then scope+='，'; fi
        ui_warn "$scope$detail。仅按磁盘配置导出，请到 1 → 6 核对。"
    fi
}
# 数组与菜单序号固定对应。停用入口显示原序号，但不会输出失效的链接。
client_ports() {
    ports=@@{external}
    if is_light; then ports[1]=0 ports[2]=0 ports[5]=0; fi
}
clients() {
    local UI_FOCUS=''
    local op i entry udp443=0 sr=0 UI_KEY_WIDTH=2
    local -a protocols=('REALITY + Vision' 'REALITY + XHTTP' 'TLS + XHTTP')
    local -a names=@@{name}
    local -a ports
    while :; do
        if xray_intentionally_absent; then ui_warn 'Xray 已卸载，请先在 1 → 1 补装。'; ui_pause; return 0; fi
        read_state "$STATE_DIR/settings.json"
        client_ports
        ui_page 'Xray 管理 > 客户端参数、链接与二维码'
        client_apply_warning -1
        ui_options 1 '全部链接' 2 '全部二维码'
        for i in "${!names[@]}"; do
            if is_light && ((i!=0 && i!=3 && i!=4)); then continue; fi
            if ((i%3==0)); then ui_nav_line '' ''; fi
            if ((i>=3)); then entry=独立
            elif is_light; then entry=主入口
            else entry=共享; fi
            printf -v entry '%s %s' "$entry" "$(ui_port "${ports[i]}")"
            if [[ ${ports[i]} == 0 ]]; then entry="[-] $entry"; fi
            ui_options "$((i+3))" "$entry  ${protocols[i%3]}"
        done
        ui_nav_line '' ''
        ui_options 9 "$(ui_toggle 'Vision 目标 UDP 443' "$udp443" 允许 默认)"
        ui_options 10 "$(ui_toggle '导出格式' "$sr" 小火箭 '标准 VLESS')" 0 '返回上一级'
        if ((sr && udp443)); then
            ui_nav_line '' '  仅 Vision 改用标准 VLESS 以允许目标 UDP 443，XHTTP 仍用小火箭。'
        elif ((sr)); then
            ui_nav_line '' '  小火箭默认使用 XUDP，TCP 连接启用快速打开。'
        else
            ui_nav_line '' '  V2Box、PassWall 可优先选用标准 VLESS，请核对客户端支持的传输方式。'
        fi
        ui_nav_line '' "$(ui_color '1;33' '  链接和二维码含连接凭据，请勿公开分享。')"
        ui_choice op
        case $op in
            0) return 0 ;;
            [1-8]) ui_run export_clients "$op" "$udp443" "$sr" ;;
            9) udp443=$((1-udp443)) ;;
            10) sr=$((1-sr)) ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
# ANSIUTF8 每列用一个空格或方块字符，包含静区。按实际编码结果和提示折行计算尺寸。
client_qr_view() {
    local note=$1 count=${#qr_links[@]} pos=0 cached=-1 detail=0 REPLY rc
    local image='' line width=0 height=0 header prompt rows min_width_rows
    while :; do
        if ((pos!=cached)); then
            cached=$pos
            width=0 height=0
            if ! image=$(client_qr_encode "${qr_links[pos]}"); then image=''; fi
            while IFS= read -r line; do
                ui_cells "$line"
                if ((UI_WIDTH>width)); then width=$UI_WIDTH; fi
                height=$((height+1))
            done <<<"$image"
        fi
        ui_size
        ui_screen
        header="$((pos+1))/$count  ${qr_titles[pos]}"
        prompt='Esc 返回'
        if ((count>1)); then prompt="↑↓ 翻页  $prompt"; fi
        if ((detail)) || ((width==0)); then
            printf '%s\n%s\n' "${qr_details[pos]}" "${qr_links[pos]}"
            if ((width==0)); then ui_warn '二维码生成失败，请复制链接。'
            else prompt="D 二维码  $prompt"; fi
        else
            prompt="D 链接  $prompt"
            # 提示中的行数按二维码宽度计算。当前窗口更宽时，实际折行可能更少。
            rows=$height min_width_rows=$height
            for line in "$header" "$prompt" "$note"; do
                [[ -n $line ]] || continue
                ui_physical_rows "$line" "$width"
                min_width_rows=$((min_width_rows+UI_LINE_ROWS))
                if ((UI_COLS>width)); then ui_physical_rows "$line" "$UI_COLS"; fi
                rows=$((rows+UI_LINE_ROWS))
            done
            printf '%s\n' "$header"
            if ((UI_COLS<width || UI_ROWS<rows)); then
                ui_warn "窗口太小，二维码至少需要 ${width} 列 × ${min_width_rows} 行。请放大窗口或按 D 查看链接。"
            else
                printf '%s\n' "$image"
            fi
        fi
        if [[ -n $note ]]; then printf '%s\n' "$note"; fi
        printf '%s' "$prompt"
        while :; do
            if ui_key -t 0.5; then break; else rc=$?; fi
            if ((UI_RESIZED)); then REPLY=resize; break; fi
            if ((rc<=128)); then return 0; fi
        done
        printf '\n'
        case $REPLY in
            esc|0|q|Q) return 0 ;;
            d|D) detail=$((1-detail)) ;;
            up) pos=$(((pos+count-1)%count)) ;;
            down) pos=$(((pos+1)%count)) ;;
            ''|' ') if ((pos+1==count)); then return 0; fi; pos=$((pos+1)) ;;
        esac
    done
}
export_clients() {
    # 仅导出时锁定并重新读取状态，避免等待选择期间生成已停用的节点。
    local op=$1 qr=1 index=-1 i client_id vision_flow=xtls-rprx-vision sr_format=${3:-0}
    local qr_pages=0 note
    local -a qr_links=() qr_titles=() qr_details=()
    ui_screen
    # UDP 443 是客户端对目标端口的策略，服务端保持标准 Vision。
    if [[ ${2:-0} == 1 ]]; then vision_flow+='-udp443'; fi
    lock_manager read
    if xray_intentionally_absent; then die 'Xray 已卸载，未导出。请先在 1 → 1 补装。'; fi
    [[ -x $XRAY && -f $UNIT ]] || die 'Xray 程序或服务单元缺失，未导出。请先在 1 → 4 自检。'
    read_state "$STATE_DIR/settings.json"
    local -a ports names=@@{name} transport=@@{network} security=@@{security}
    client_ports
    local -a paths=@@{path}
    case $op in
        1) qr=0 ;;
        2) ;;
        [3-8]) index=$((op-3))
            if [[ ${ports[index]} == 0 ]]; then ui_warn '该入口已停用'; ui_report; return 0; fi ;;
        *) die '无效的节点编号' ;;
    esac
    client_export_guard "$index" || return 1
    if ((qr)) && ! command -v qrencode >/dev/null; then
        ui_warn '未安装 qrencode，仅显示链接。'; qr=0
    fi
    if ((qr)) && [[ -t 0 && -t 1 ]]; then qr_pages=1; fi
    client_id=$ID
    if [[ ${#ID} != 36 ]]; then client_id=$("$XRAY" uuid -i "$ID"); fi
    [[ $client_id =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] ||
        die '无法获取有效的客户端 UUID，未导出。'
    for i in "${!names[@]}"; do
        if ((index>=0 && i!=index)); then continue; fi
        node "${names[i]}" "${ports[i]}" "${transport[i]}" "${security[i]}" "${paths[i]}" "$vision_flow"
    done
    if ((qr_pages)); then
        note=$(client_apply_warning "$index" 2>&1)
        # 等待扫码前释放本次导出的读锁，避免阻塞每日维护。
        exec 9>&-
        client_qr_view "$note"
    else
        client_apply_warning "$index"
        ui_report
    fi
}
