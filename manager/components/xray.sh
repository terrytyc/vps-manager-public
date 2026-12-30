# 前端只解密一次。443 的 REALITY H2 进入本机 h2c，普通 TLS 由 8444 终止。
inbound() {
    local file=$1 port=$2 email=$3 kind=$4 path=${5-} tag="vless_${3,,}"
    if is_light; then
        # 轻量模式的 443 只接受 Vision，不部署转发分片、站点或 TLS 入口。
        case $kind in local|tls) return 0 ;; front) kind=vision ;; esac
    fi
    jq --indent 2 -e --argjson p "$port" --arg tag "$tag" --arg name "$email" --arg kind "$kind" --arg path "$path" --arg cert "$CERT_DIR" '
    . as $s | ($kind=="front" or $kind=="vision") as $vision | ($kind=="local") as $local |
    {inbounds:[({
        tag:$tag,port:$p,protocol:"vless",
        settings:({clients:[({id:$s.ID,email:$name} + if $vision then {flow:"xtls-rprx-vision"} else {} end)],decryption:"none"} +
            if $kind=="front" then {fallbacks:[{dest:"127.0.0.1:18081",xver:0}]}
            else {} end),
        streamSettings:(
          (if $vision then {network:"tcp"} else {network:"xhttp",xhttpSettings:{path:$path,mode:"auto"}} end) +
          (if $local then {security:"none"}
           elif $kind=="tls" then {security:"tls",sockopt:{tcpFastOpen:true},
             tlsSettings:{alpn:["h2"],certificates:[{certificateFile:($cert+"/fullchain.crt"),keyFile:($cert+"/private.key")}]}}
           else {
             security:"reality",sockopt:{tcpFastOpen:true},realitySettings:{
               target:(if $s.MODE=="light" then ($s.DOMAIN+":443")
                       elif $kind=="front" then "127.0.0.1:8444" else "127.0.0.1:8443" end),
               serverNames:[$s.DOMAIN],xver:0,privateKey:$s.PRIV,shortIds:[$s.SID],show:false}
           } end))
    } + if $local then {listen:"127.0.0.1"} else {} end)]} |
    # Xray 仅在 ALPN 单独指定 h3 时创建 QUIC 监听。保留同端口的 H2 入站，不向 UDP 传递 TFO。
    if $kind=="tls" then
        .inbounds += [ .inbounds[0] | .tag += "_h3" | .settings.clients[0].email += "_H3" |
            .streamSettings.tlsSettings.alpn = ["h3"] | del(.streamSettings.sockopt) ]
    else . end' "$STAGE/settings.json" > "$STAGE/config/$file.json"
}
render_inbounds() {
@@{inbounds}
}
# 新机预览和恢复预检均在临时目录校验，H2、H3 使用同一对候选证书。
xray_probe_tls() {
    local file=06_tls_xhttp_standalone.json
    jq -e --arg d "$3" --arg cert "$CERT_DIR" --argjson p "$P_TLS" '
        def pair($dir): [{certificateFile:($dir+"/fullchain.crt"),keyFile:($dir+"/private.key")}];
        [.inbounds[].streamSettings.tlsSettings.alpn] as $versions |
        select(($versions==[["h2"]] or $versions==[["h2"],["h3"]]) and
            all(.inbounds[]; .port==$p and .protocol=="vless" and .streamSettings.network=="xhttp" and
                .streamSettings.security=="tls" and .streamSettings.tlsSettings.certificates==pair($cert))) |
        .inbounds[].streamSettings.tlsSettings.certificates = pair($d)' "$1/$file" >"$2/$file"
}
# 旧恢复点只有 H2。仅当移除模板中的 H3 入站后内容完全相同时才兼容。
xray_h2_compatible() {
    [[ -f $1 && ! -L $1 && -f $2 ]] && jq -es --slurpfile expected "$2" '
        length==1 and ($expected|length)==1 and
        $expected[0].inbounds[1].streamSettings.tlsSettings.alpn==["h3"] and
        .[0]==($expected[0] | del(.inbounds[1]))' "$1" >/dev/null 2>&1
}
render_all() {
    local d=$STAGE/config
    mkdir -p "$d"
    validate_settings
    save_state "$STAGE/settings.json"
    printf '%s\n' "$PUB" > "$d/pubkey.txt"
    jq --indent 2 -n --arg base "$LOGDIR" '{log:{access:($base+"/access.log"),error:($base+"/error.log"),loglevel:"error"}}' > "$d/00_log.json"
    render_inbounds
    render_dns > "$d/11_dns.json"
    jq --indent 2 -n '{policy:{levels:{"0":{handshake:5,connIdle:300}}}}' > "$d/12_policy.json"
    render_outbound > "$d/z_direct_outbound.json"
    if ! is_light; then render_site > "$STAGE/site.conf"; fi
    # Xray -test 也会打开日志。预览和首次安装的预检只写入临时目录。
    local probe=$STAGE/probe
    mkdir "$probe"
    cp "$d"/*.json "$probe/"
    jq --arg dir "$probe" '.log.access=($dir+"/access.log") | .log.error=($dir+"/error.log")' "$d/00_log.json" > "$probe/00_log.json"
    if ((P_TLS)) && [[ ! -s $CERT_DIR/fullchain.crt || ! -s $CERT_DIR/private.key ]]; then
        # 新机预览使用一次性自签名材料。真实路径在提交前单独检查。
        make_web_temp_cert "$probe"
        xray_probe_tls "$d" "$probe" "$probe" || die '独立 TLS 入站校验失败'
    fi
    xray_check "$XRAY" "$probe"
}
