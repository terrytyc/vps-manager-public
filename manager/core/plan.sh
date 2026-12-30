# 将只读快照转换成具名操作，提交时核对快照与待发布内容。
build_plan() {
    local phase=$1 mode=$2
    local -n out=$3
    local xr=0 ng=0 k v
    local -a profile=()
    local result=$STAGE/.plan.rows
    systemctl is-active --quiet xray && xr=1
    if is_light; then profile=(--light)
    else systemctl is-active --quiet nginx && ng=1; fi
    vps_engine plan "$phase" "$STAGE" "$mode" "$xr" "$ng" "${FORCE_SERVICES:-0}" "${NEW_NGINX:-0}" "${profile[@]}" \
        "$CONF" "$STATE_DIR/settings.json" "$UNIT" "$ROTATE" "$SITE" "$BARK_SITE" "$NG_MAIN" \
        "${UNIT%/*}/nginx.service.d/override.conf" "${ROTATE%/*}/nginx" >"$result" || return 1
    while IFS=$'\t' read -r k v; do
        [[ -n $k ]] || return 1
        out["$k"]=$v
    done <"$result"
    [[ -n ${out[@xray]:-} && -n ${out[@nginx]:-} ]]
}
service_caption() {
    case $1 in
        keep) printf 不变 ;;
        start) printf 启动 ;;
        restart) printf 重启 ;;
        reload) printf 平滑重载 ;;
        *) return 1 ;;
    esac
}
service_apply() {
    local unit=$1 operation=$2
    case $operation in
        keep) return 0 ;;
        start|restart|reload|stop|try-restart) systemctl "$operation" "$unit" ;;
        *) log '未支持的服务动作'; return 2 ;;
    esac
}
