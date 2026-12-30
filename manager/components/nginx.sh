# 新机采用 VPS 实测模板，已有非受管站点或模块时保留全局配置。
render_home() {
    cat <<'HTML'
@@file templates/render_home.html
HTML
}
ng_limits() {
    local max=1048576
    if [[ -r /proc/sys/fs/nr_open ]]; then read -r max </proc/sys/fs/nr_open; fi
    [[ $max =~ ^[0-9]+$ && $max -gt 0 ]] || die '无法判断系统文件描述符上限'
    if ((max>1048576)); then max=1048576; fi
    printf '%s\n' "$max"
}
render_ng_main() {
    local max connections=10240
    max=$(ng_limits)
    if ((max>1000000)); then max=1000000; fi
    if ((connections>max/2)); then connections=$((max/2)); fi
    cat <<EOF
@@file templates/render_ng_main.conf
EOF
}
render_ng_limit() {
    printf '[Service]\nLimitNOFILE=%s\n' "$(ng_limits)"
}
render_ng_rotate() {
    cat <<'EOF'
@@file templates/render_ng_rotate.conf
EOF
}

ng_pkg_original() {
    local file=$1 digest
    [[ -f $file && ! -L $file ]] || return 1
    digest=$(dpkg-query -W -f='${Conffiles}' nginx-common 2>/dev/null |
             awk -v f="$file" '$1==f && NF==2 {print $2}') || return 1
    [[ -n $digest && $(md5sum < "$file") == "$digest  -" ]]
}
ng_clean_main() (
    local dir=${NG_MAIN%/*} f
    ng_pkg_original "$NG_MAIN" || return 1
    shopt -s nullglob
    for f in "$dir"/modules-enabled/* "$dir"/sites-enabled/* "$dir"/conf.d/*.conf; do
        case $f in
            "$dir/sites-enabled/default") debian_stock_site "$NG_MAIN" >/dev/null || return 1 ;;
            "$SITE") [[ -f $f && ! -L $f ]] && cmp -s "$f" "$STAGE/site.conf" || return 1 ;;
            "$BARK_SITE") managed_bark || return 1 ;;
            *) return 1 ;;
        esac
    done
)
stage_ng_defaults() {
    local f=${ROTATE%/*}/nginx limit=${UNIT%/*}/nginx.service.d/override.conf
    render_ng_main >"$STAGE/nginx.conf"
    if ! cmp -s "$NG_MAIN" "$STAGE/nginx.conf" && ! ng_clean_main; then
        log '保留自定义 Nginx 主配置或额外站点、模块。'
        cp -- "$NG_MAIN" "$STAGE/nginx.conf"
    fi
    if [[ ! -L $limit && ! -L ${limit%/*} ]] && { [[ ! -e $limit ]] || render_ng_limit | cmp -s - "$limit"; }; then
        render_ng_limit > "$STAGE/nginx-limit.conf"
    else log '保留自定义 Nginx 服务覆盖文件。'; fi
    if [[ ! -L $f ]] && { [[ ! -e $f ]] || ng_pkg_original "$f" || render_ng_rotate | cmp -s - "$f"; }; then
        render_ng_rotate > "$STAGE/nginx-rotate"
    else log '保留自定义 Nginx 日志轮转规则。'; fi
}
# 日志别名只指向本机运行日志，已有的普通文件和自定义链接一律保留。
ensure_log_links() {
    local dir=$LOG_LINK_DIR target alias name kind
    [[ ! -L $dir ]] || { log "保留自定义日志目录 $dir"; return 0; }
    mkdir -p -- "$dir"
    for name in nginx xray; do
        if [[ $name == nginx ]] && is_light; then continue; fi
        for kind in access error; do
            target=${LOGDIR%/*}/$name/$kind.log
            alias=$dir/${name}_$kind.log
            if [[ -f $target && ! -e $alias && ! -L $alias ]]; then ln -sT "$target" "$alias"; fi
        done
    done
}
