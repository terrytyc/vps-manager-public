encode() { jq -rn --arg s "$1" '$s|@uri'; }
# 优先使用单个字节段，兼容对混合编码段支持不完整的扫码器。
# 超过版本 40、纠错等级 L 的 2953 字节上限时，自动分段仍可能容纳较长的数字路径。
client_qr_encode() {
    local LC_ALL=C
    local -a mode=(-8)
    if ((${#1}>2953)); then mode=(); fi
    printf %s "$1" | qrencode "${mode[@]}" -t ANSIUTF8
}
node() {
    local UI_LABEL_WIDTH=10 name=$1 p=$2 transport=$3 security=$4 path=${5-} query uri
    local flow=${6:-xtls-rprx-vision} sr_format=${sr_format:-0}
    [[ $p != 0 ]] || return 0
    # 轻量模式客户端连接服务器 IP。SNI、Host 始终使用配置的 REALITY 目标。
    local address=$DOMAIN
    if is_light; then
        address=$SERVER_IP
        if [[ $address == *:* ]]; then address="[$address]"; fi
    fi
    # 旧恢复点可能只含 H2。按对应入口导出 ALPN，具体协议由客户端选择。
    local alpn=h2
    if [[ $security == tls && $transport == xhttp ]]; then
        if [[ $p == 443 ]]; then
            if site_h3 "$SITE"; then alpn=h3,h2; fi
        elif xray_h3 "$CONF" "$p"; then alpn=h3,h2; fi
    fi
    # 小火箭的 xtls=2 没有独立的 UDP 443 标志。仅当前 Vision 链接覆盖格式。
    if [[ $transport == tcp && $flow == xtls-rprx-vision-udp443 ]]; then sr_format=0; fi
    if ((sr_format)); then
        # 与 Shadowrocket 复制的 VLESS 链接一致。冒号前的 method 为空，路径已限制为 URL 安全字符。
        local authority
        authority=$(printf ':%s@%s:%s' "$client_id" "$address" "$p" | base64 -w0) || return 1
        query="remarks=$name"
        if [[ $transport == xhttp ]]; then
            query="path=$path&$query&obfsParam=$DOMAIN&obfs=xhttp"
        else
            query+="&obfs=none&xtls=2"
        fi
        query+="&tls=1&peer=$DOMAIN&tfo=1"
        if [[ $security == reality ]]; then query+="&pbk=$PUB&sid=$SID"
        else query+="&alpn=$alpn"; fi
        query+='&udp=3'
        if [[ $transport == xhttp ]]; then query+='&mode=auto'; fi
        uri="vless://$authority?$query&fingerprint=chrome"
    else
        query="encryption=none&security=$security&sni=$DOMAIN&fp=chrome&type=$transport"
        query+='&tfo=1&udp=1&packetEncoding=xudp'
        if [[ $security == reality ]]; then query+="&pbk=$PUB&sid=$SID&spx=%2F"; fi
        if [[ $transport == tcp ]]; then query+="&headerType=none&flow=$flow"
        else
            query+="&path=$(encode "$path")&host=$DOMAIN&mode=auto"
            if [[ $security == tls ]]; then query+="&alpn=$alpn&allowInsecure=0"; fi
        fi
        uri="vless://$client_id@$address:$p?$query#$name"
    fi
    if ((${qr_pages:-0})); then
        # 只在当前操作的内存中保存这一批已通过校验的节点。翻页时不再读取可能变更的配置。
        qr_links+=("$uri")
        if ((sr_format)); then qr_titles+=("$name  小火箭"); else qr_titles+=("$name  标准 VLESS"); fi
        qr_details+=("$(node_details)")
        return 0
    fi
    node_details
    if ((index>=0 || !qr)); then printf '%s\n' "$uri"; fi
    if ((qr)) && ! client_qr_encode "$uri"; then
        ui_warn '二维码生成失败，本次改用链接导入。'
        qr=0
        if ((index<0)); then printf '%s\n' "$uri"; fi
    fi
}
node_details() {
    ui_title "$name"
    if ((sr_format)); then ui_row 格式 小火箭; else ui_row 格式 '标准 VLESS'; fi
    ui_row 地址 "$address:$p"
    if ((index>=0)); then
        ui_row 协议 "VLESS + $security + $transport"
        ui_row 加密 none
        ui_row 指纹 chrome
        ui_row UUID "$client_id"
        ui_row SNI "$DOMAIN"
        if [[ $security == reality ]]; then
            ui_row 公钥 "$PUB"
            ui_row ShortID "$SID"
            if ((!sr_format)); then ui_row SpiderX /; fi
        else
            ui_row ALPN "$alpn"
            ui_row 证书校验 开启
        fi
        if [[ $transport == tcp ]]; then ui_row Flow "$flow"
        else
            ui_row Host "$DOMAIN"
            ui_row Path "$path"
            ui_row Mode auto
        fi
        ui_title '导入后核对'
        UI_LABEL_WIDTH=14
        ui_row 'TCP 快速打开' '开启'
        ui_row 'UDP 转发' 'XUDP'
        ui_row '普通 Mux' '关闭'
        if [[ $transport == xhttp ]]; then
            ui_row XMUX '自动'
        elif ((sr_format)); then
            ui_row '目标 UDP 443' '由小火箭处理'
        elif [[ $flow == xtls-rprx-vision-udp443 ]]; then
            ui_row '目标 UDP 443' '允许'
        else
            ui_row '目标 UDP 443' '拒绝'
        fi
        printf '\n'
    fi
}
