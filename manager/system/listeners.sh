# 按实际入站识别快照的 TLS 端口归属，只允许受管站点和 Xray 之间交接。
tls_proxy_layout() {
    local site=$2 p=$3 f=$1/06_tls_xhttp_standalone.json
    [[ $p != 0 && -f $f && -f $site ]] &&
        grep -Eq "^[[:space:]]*listen $p ssl;" "$site" &&
        grep -Fq 'grpc_pass grpc://127.0.0.1:18083;' "$site" &&
        jq -e '.inbounds[0] | .port==18083 and .listen=="127.0.0.1" and .streamSettings.security=="none"' "$f" >/dev/null
}
# 仅在显式恢复经校验的原站点时，允许修复站点已替换而 06 入站仍未切换的中间状态。
restore_proxy_owner() {
    local p=$1
    [[ ${2:-0} == 2 ]] &&
        tls_proxy_layout "$STAGE/config" "$STAGE/site.conf" "$p" &&
        tls_proxy_layout "$CONF" "$STAGE/site.conf" "$p" &&
        cmp -s "$CONF/06_tls_xhttp_standalone.json" "$STAGE/config/06_tls_xhttp_standalone.json" &&
        jq -e --arg p "$p" '.version==2 and .P_TLS==$p' "$STATE_DIR/settings.json" >/dev/null
}
site_listens_local() {
    [[ -f $1 ]] && grep -Eq "^[[:space:]]*listen[[:space:]]+127[.]0[.]0[.]1:$2([[:space:]]|;)" "$1"
}
site_h3() {
    [[ -f $1 && ! -L $1 ]] && grep -Eq '^[[:space:]]*listen[[:space:]]+443[[:space:]]+quic([[:space:]]|;)' "$1"
}
xray_h3() {
    local f=$1/06_tls_xhttp_standalone.json
    [[ -f $f && ! -L $f ]] && jq -e --arg p "${2:-}" '
        any(.inbounds[]?; (.port|tostring) as $port |
            ($p=="" or $p==$port) and .streamSettings.network=="xhttp" and
            .streamSettings.security=="tls" and .streamSettings.tlsSettings.alpn==["h3"])' "$f" >/dev/null
}
h3_socket() {
    local port=$1 service=$2 listeners
    listeners=$(ss -H -lunp "sport = :$port") || die "无法核对 UDP $port"
    if [[ -n $listeners ]]; then
        if grep -Fv "\"$service\"" <<<"$listeners" >/dev/null; then die "UDP $port 已被其他程序占用"; fi
        if [[ -n ${4:-} && $listeners != *"\"$service\",pid=$4,"* ]]; then die "UDP $port 未由新进程监听"; fi
    elif [[ $3 == live ]]; then
        die "未检测到 $service 监听 UDP $port（HTTP/3）"
    fi
}
check_ports() {
    local p lines expected
    local -a ports=(443 "$P_VIS" "$P_REAL")
    if ! is_light; then
        ports+=(80 8443 8444 18081 18082 "$P_TLS")
        if site_h3 "$STAGE/site.conf"; then h3_socket 443 nginx plan; fi
        if ((P_TLS)) && xray_h3 "$STAGE/config" "$P_TLS"; then h3_socket "$P_TLS" xray plan; fi
    fi
    for p in "${ports[@]}"; do
        [[ $p != 0 ]] || continue
        lines=$(ss -H -lntp "sport = :$p") || die "无法核对 TCP $p"
        [[ -n $lines ]] || continue
        case "$p" in 80|8443|8444) expected=nginx;; *) expected=xray;; esac
        if [[ $p == "$P_TLS" && $lines == *'"nginx"'* ]]; then
            tls_proxy_layout "$CONF" "$SITE" "$p" || restore_proxy_owner "$p" "${1:-0}" || die "端口 $p 非当前受管站点，拒绝接管"
            expected=nginx
            if ! tls_proxy_layout "$STAGE/config" "$STAGE/site.conf" "$p"; then handover=1; fi
        elif [[ $p == "$P_TLS" && $lines == *'"xray"'* ]] &&
            tls_proxy_layout "$STAGE/config" "$STAGE/site.conf" "$p"; then
            [[ $(xray_cert_port) == "$p" ]] || die "TLS 端口 $p 不属于当前受管入站"
        fi
        if grep -Ev "\"($expected)\"" <<<"$lines" >/dev/null; then
            die "端口 $p 被其他服务占用。跨服务交换端口请先改用空闲端口再切换"
        fi
    done
    if is_light; then return 0; fi
    for p in 8080 8081 18083; do
        if [[ $p == 18083 ]]; then
            tls_proxy_layout "$STAGE/config" "$STAGE/site.conf" "$P_TLS" || continue
            expected=xray
        else
            site_listens_local "$STAGE/site.conf" "$p" || continue
            expected=nginx
        fi
        lines=$(ss -H -lntp "sport = :$p")
        if [[ -n $lines ]] && grep -Fv "\"$expected\"" <<<"$lines" >/dev/null; then die "快照端口 $p 已被占用"; fi
    done
}
release_tls_port() {
    local i lines
    log "先平滑重载 Nginx，等待受管端口 $P_TLS 释放"
    systemctl reload nginx
    for ((i=0; i<80; i++)); do
        lines=$(ss -H -lntp "sport = :$P_TLS") || die '无法检查端口状态'
        [[ -n $lines ]] || return 0
        sleep 0.1
    done
    die "端口 $P_TLS 未释放，已停止切换，未重启 Xray，请检查 Nginx"
}
# 传入刚重启的 Xray 主进程号时，只核验该进程，不能用还未重载的 Nginx 判断它是否生效。
health() {
    local p expected proxy=0 xray_pid=${1:-} owner
    local -a ports=(443 "$P_VIS" "$P_REAL")
    systemctl is-active --quiet xray || return 1
    if ! is_light; then
        if [[ -z $xray_pid ]]; then systemctl is-active --quiet nginx || return 1; fi
        ports+=(80 8443 8444 18081 18082 "$P_TLS")
        if tls_proxy_layout "$CONF" "$SITE" "$P_TLS"; then proxy=1; ports+=(18083); fi
        for p in 8080 8081; do if site_listens_local "$SITE" "$p"; then ports+=("$p"); fi; done
    fi
    for p in "${ports[@]}"; do
        [[ $p != 0 ]] || continue
        expected=xray
        if ! is_light; then
            case "$p" in 80|8080|8081|8443|8444) expected=nginx ;; esac
        fi
        if ((proxy)) && [[ $p == "$P_TLS" ]]; then expected=nginx; fi
        owner="\"$expected\""
        if [[ -n $xray_pid ]]; then
            [[ $expected == xray ]] || continue
            owner+=",pid=$xray_pid,"
        fi
        ss -H -lntp "sport = :$p" | grep -F "$owner" >/dev/null || die "未检测到 $expected 监听 $p"
    done
    if is_light; then return 0; fi
    if [[ -z $xray_pid ]] && site_h3 "$SITE"; then h3_socket 443 nginx live; fi
    if ((P_TLS)) && xray_h3 "$CONF" "$P_TLS"; then h3_socket "$P_TLS" xray live "$xray_pid"; fi
}
