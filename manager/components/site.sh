# ---------- Webroot、网页及证书 ----------
render_tls_site() {
    local addr=$1 backend=$2
    cat <<EOF
@@file templates/render_tls_site.conf
EOF
    if [[ $backend == 0 ]]; then
        # $uri 是 Nginx 变量。
        # shellcheck disable=SC2016
        printf '    root %s;\n    index index.html;\n    location / { try_files $uri $uri/ =404; }\n}\n' "$WEB_DIR"
        return 0
    fi
    # 共享入口的 TCP 仍由 Xray 分流到 8444，UDP 直接交本机 Nginx。
    # H2 与 H3 共用站点和 XHTTP 路径，grpc_pass 只负责本机 HTTP/2 上游。
    if [[ $addr == 127.0.0.1:8444 && ${3:-} != h2 ]]; then
        cat <<'QUIC'
@@file templates/render_tls_site_part2.conf
QUIC
    fi
    cat <<EOF
@@file templates/render_tls_site_part3.conf
EOF
}

# 分项卸载可能一并移除了管理参数。仅提取模板允许编辑的两项，调用方仍须逐字核对站点。
retained_site_parameters() {
    DOMAIN=$(site_cert_domain) || return 1
    TLS_PATH=/tls-xhttp/
    if [[ -f $SITE ]] && ! retained_http_only; then
        TLS_PATH=$(awk '$1=="location" && $2=="^~" && $3 !~ /^\/\.well-known/ {print $3; exit}' "$SITE") || return 1
        [[ $TLS_PATH =~ ^/[a-zA-Z0-9_./~-]+/$ && $TLS_PATH != *..* && $TLS_PATH != *//* ]] || return 1
    fi
}

render_site() {
    [[ $DOMAIN =~ ^[a-zA-Z0-9.-]+$ && $TLS_PATH =~ ^/[a-zA-Z0-9_./~-]+/$ ]] || die "域名或 TLS XHTTP 路径无效"
    cat <<EOF
@@file templates/render_site.conf
EOF
    render_tls_site 127.0.0.1:8443 0
    render_tls_site 127.0.0.1:8444 18082 "${1:-}"
}

make_web_temp_cert() (
    local crt=$1/fullchain.crt key=$1/private.key
    [[ -d $1 && ! -e $crt && ! -e $key && ! -L $crt && ! -L $key ]] || die "临时证书目录不可用或已存在证书"
    umask 077
    openssl req -x509 -nodes -days 3 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 \
        -subj "/O=Xray temporary certificate/CN=$DOMAIN" \
        -addext "subjectAltName=DNS:$DOMAIN" -keyout "$key" -out "$crt" 2>/dev/null
)

prepare_web() {
    # 即使主流程使用 umask 077，Nginx 工作进程也须能读取站点和挑战文件。
    [[ ! -L $WEB_DIR && ! -L $WEB_DIR/index.html ]] || die '站点目录或首页是软链接，未写入。'
    ( umask 022; mkdir -p "$WEB_DIR/.well-known/acme-challenge" "$CERT_DIR" )
    if [[ ! -e $WEB_DIR/index.html ]]; then
        # 临时文件完整写入后再发布，确认期间新增的页面也不能覆盖。
        local page
        page=$(mktemp "$WEB_DIR/.index.XXXXXXXX") || return 1
        if ! render_home > "$page" || ! chmod 644 "$page" || ! ln -T -- "$page" "$WEB_DIR/index.html"; then
            rm -f -- "$page"
            die '创建默认首页失败，请检查站点目录。'
        fi
        rm -f -- "$page"
    fi
    local crt=$CERT_DIR/fullchain.crt key=$CERT_DIR/private.key
    if [[ ! -e $crt && ! -e $key && ! -L $crt && ! -L $key ]]; then
        log "创建仅供首次启动使用的临时证书，正式签发前客户端无法验证 TLS"
        make_web_temp_cert "$CERT_DIR"
    fi
    [[ -s $crt && -s $key ]] || die "本地证书或密钥缺失，已保留现有文件，请先恢复缺失部分"
}
