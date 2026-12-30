render_bark_site() {
    cat <<EOF
@@file templates/render_bark_site.conf
EOF
}
# 仅接管与当前模板完全一致的站点。
managed_bark() {
    local file=$BARK_SITE
    [[ -f $file && ! -L $file ]] && render_bark_site | cmp -s - "$file"
}
# 显式移除反代和站点意外丢失需要区别处理。该选择随 Nginx 备份一起恢复。
bark_site_removed() {
    local marker=$STATE_DIR/bark-site.removed
    [[ ! -e $BARK_SITE && ! -L $BARK_SITE && -f $marker && ! -L $marker && $(<"$marker") == removed ]]
}
# 修复配置时按实际选择核对 Bark，不给未安装后端的精简部署补建站点。
repair_bark_site_enabled() {
    if bark_site_removed; then return 1; fi
    if [[ -f $STATE_DIR/stack.json ]]; then
        jq -e '.bark == true' "$STATE_DIR/stack.json" >/dev/null 2>&1 || return 1
    fi
    bark_managed
}
stage_bark() {
    local listeners
    if [[ -e $BARK_SITE || -L $BARK_SITE ]] && ! managed_bark; then
        log "保留自定义站点 $BARK_SITE，不覆盖。"
        return 0
    fi
    listeners=$(ss -H -lntp 'sport = :65432') || die '无法核对 Bark 端口 65432 的监听进程。'
    if [[ -n $listeners ]] && { [[ ! -f $BARK_SITE ]] || grep -Fv '"nginx"' <<<"$listeners" >/dev/null; }; then
        die "Bark 端口 65432 已被占用，未提交站点变更"
    fi
    render_bark_site > "$STAGE/bark.conf" || die '无法生成 Bark 站点配置。'
    if [[ -n ${1:-} ]]; then printf -v "$1" '%s' "$listeners"; fi
}
check_bark_listener() {
    local i listeners
    for i in {1..15}; do
        listeners=$(ss -H -lntp 'sport = :65432') || die '无法核对 Bark 端口 65432 的监听进程。'
        if [[ -n $listeners ]]; then
            if grep -Fv '"nginx"' <<<"$listeners" >/dev/null; then die 'Bark 端口 65432 存在非 Nginx 监听。'; fi
            return 0
        fi
        sleep 0.2
    done
    die "未检测到 Nginx 监听 Bark 端口 65432"
}
sync_bark() {
    local STAGE DOMAIN site=$SITE bound='' result='已更新 Bark 站点，仅重载 Nginx'
    if xray_intentionally_absent; then
        DOMAIN=$(bark_site_domain) && cert_ready || die '请先检查保留站点的域名与证书，未同步 Bark 反代。'
        if [[ ! -f $SITE ]]; then site=''; fi
    else require_v2; fi
    systemctl is-active --quiet nginx || die "Nginx 未运行"
    STAGE=$(mktemp -d "$WORK/bark.XXXXXXXX")
    stage_bark bound
    [[ -f $STAGE/bark.conf ]] || die "未接管自定义 Bark 站点"
    if cmp -s "$STAGE/bark.conf" "$BARK_SITE"; then
        rm -f -- "$STATE_DIR/bark-site.removed" || die '清除 Bark 站点卸载记录失败'
        if [[ -n $bound ]]; then log 'Bark 配置无变化，Nginx 已监听 65432。'; return 0; fi
        result='Bark 配置无变化，已平滑重载 Nginx 并恢复 65432 监听。'
    else
        [[ ! -e $BARK_SITE && ! -L $BARK_SITE ]] || die 'Bark 站点在检查期间发生变化，请重新核对。'
        nginx_preflight "$site" "$NG_MAIN" "$STAGE/bark.conf" || die 'Bark 站点预检失败，未写入。'
        cb_before edit nginx || die 'Bark 站点备份失败，未写入'
        [[ ! -e $BARK_SITE && ! -L $BARK_SITE ]] || die 'Bark 站点在备份期间发生变化，请重新核对。'
        xm_install "$STAGE/bark.conf" "$BARK_SITE" 0644 || die 'Bark 站点写入失败。'
        rm -f -- "$STATE_DIR/bark-site.removed" || die '清除 Bark 站点卸载记录失败'
    fi
    nginx_check || die 'Nginx 配置校验失败，未重载。'
    systemctl reload nginx || die 'Nginx 重载失败，请核对 Bark 站点。'
    check_bark_listener
    log "$result"
}
