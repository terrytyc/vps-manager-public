# 每份候选只算一次。向导把 actions 留给本次提交，直接部署则在生成候选后计算。
build_plan() {
    local -n out=$1
    local xr=0 ng=0 k v rows
    systemctl is-active --quiet xray && xr=1
    if is_light; then ng=-
    else systemctl is-active --quiet nginx && ng=1; fi
    rows=$(vps_engine plan "$STAGE" "$xr" "$ng" "${FORCE_SERVICES:-0}" "${NEW_NGINX:-0}" \
        "$CONF" "$STATE_DIR/settings.json" "$UNIT" "$ROTATE" "$SITE" "$BARK_SITE" "$NG_MAIN" \
        "${UNIT%/*}/nginx.service.d/override.conf" "${ROTATE%/*}/nginx") || return 1
    out=()
    while IFS=$'\t' read -r k v; do
        [[ -n $k ]] || return 1
        out["$k"]=$v
    done <<<"$rows"
    [[ -n ${out[@xray]:-} && -n ${out[@nginx]:-} ]]
}
# 只有预览时未运行的服务才计划 start。若已自行启动，start 不会重新加载新配置。
lock_config_plan() {
    local -n confirmed=$1
    local svc
    lock_edit
    # 新装缺少依赖时，拿锁后才生成计划。
    [[ -n ${confirmed[*]:-} ]] || return 0
    for svc in xray nginx; do
        if [[ $svc == nginx ]] && is_light; then continue; fi
        if systemctl is-active --quiet "$svc"; then
            [[ ${confirmed[@$svc]} != start ]] && continue
        else
            [[ ${confirmed[@$svc]} == start ]] && continue
        fi
        die "$svc 运行状态已变化，尚未写入。请重新预览。"
    done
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
