# 首页只用缓存做展示。读取固定字段，缓存中的内容不会作为 shell 代码执行。
OVERVIEW_PID='' OVERVIEW_DIR='' OVERVIEW_BASE='' OVERVIEW_POLICY=''
overview_io() {
    python3 -ISB - "$1" "$2" "${OVERVIEW_STARTED:-0}" "$STATE_DIR" "$OVERVIEW_POLICY" 3<&0 <<'PY' 2>/dev/null
@@file tools/overview_cache.py
PY
}
overview_load() {
    local snapshot key value
    [[ -f $1/overview.json && ! -L $1/overview.json ]] || return 1
    snapshot=$(overview_io load "$1" </dev/null) || return 1
    read -r OVERVIEW_UPDATED OVERVIEW_STALE OVERVIEW_GENERATION <<<"$snapshot"
    OVERVIEW=()
    while IFS='=' read -r key value; do
        OVERVIEW[$key]=$value
    done <<<"${snapshot#*$'\n'}"
}
overview_store() {
    local key
    for key in "${!OVERVIEW[@]}"; do
        printf '%s\0%s\0' "$key" "${OVERVIEW[$key]}"
    done | overview_io store "${1:-$STATE_DIR}"
}
overview_invalidate() {
    # 未部署时只标记会话目录，不创建正式缓存。
    local dir=$STATE_DIR OVERVIEW_POLICY=${1:-}
    if [[ ! -d $dir || -e $dir/uninstalled.json ]]; then dir=${OVERVIEW_SESSION:-}; fi
    if [[ -n $dir ]]; then overview_io invalidate "$dir" </dev/null; fi
}
overview_begin() {
    overview_io begin "$1" </dev/null
}
overview_update() {
    local OVERVIEW_STARTED
    local -A OVERVIEW=()
    OVERVIEW_STARTED=$(overview_begin "$1") || return $?
    overview_collect || return 1
    overview_store "$1"
}
# 写操作和巡检在收尾时同步更新。与事务隔离，错误不改变原操作的结果。
overview_refresh() (
    local OVERVIEW_POLICY=finish
    [[ -d $STATE_DIR && ! -e $STATE_DIR/uninstalled.json ]] || return 0
    overview_update "$STATE_DIR"
) </dev/null >/dev/null 2>&1

overview_stop() {
    if [[ -n $OVERVIEW_PID ]]; then
        kill "$OVERVIEW_PID" 2>/dev/null || :
        wait "$OVERVIEW_PID" 2>/dev/null || :
        OVERVIEW_PID=''
    fi
}
overview_busy() {
    [[ -n $OVERVIEW_PID ]] && kill -0 "$OVERVIEW_PID" 2>/dev/null
}
# 只在主菜单主进程中重绘。未安装时限于本次会话，不创建部署目录。
overview_prepare() {
    local dir=$STATE_DIR failed=0 stamp='' OVERVIEW_GENERATION=''
    if [[ ! -d $dir || -e $dir/uninstalled.json ]]; then dir=${OVERVIEW_SESSION:-$WORK}; fi
    # 只在切换部署状态时清空内存。磁盘快照损坏或暂时不可读时仍展示上次有效数据。
    if [[ $OVERVIEW_DIR != "$dir" ]]; then
        overview_stop
        OVERVIEW_DIR=$dir OVERVIEW_UPDATED='' OVERVIEW=()
    fi
    if [[ -n $OVERVIEW_PID ]] && ! overview_busy; then
        wait "$OVERVIEW_PID" 2>/dev/null || failed=$?
        OVERVIEW_PID=''
    fi
    if ! overview_load "$dir"; then
        OVERVIEW_STALE=1
    elif [[ $OVERVIEW_STALE == 0 && $OVERVIEW_GENERATION != "$OVERVIEW_BASE" ]]; then
        failed=0
    fi
    # 后台结果已被后续写入作废，按本次读取的快照决定是否再采集。
    if ((failed==76)); then failed=0; fi
    # 仅在冷启动或快照过期时读取模式，切换后不展示上个模式的入口和组件。
    if ((OVERVIEW_STALE)); then
        local current_mode=full
        if [[ $dir == "$STATE_DIR" ]] && light_installed; then current_mode=light; fi
        if [[ ${OVERVIEW[mode]:-full} != "$current_mode" ]]; then
            OVERVIEW=() OVERVIEW_UPDATED=''
            if [[ $current_mode == light ]]; then OVERVIEW[mode]=light; fi
        fi
    fi
    if [[ -z $OVERVIEW_PID ]] && ((!failed)) && [[ $1 == refresh || $OVERVIEW_STALE == 1 ]]; then
        OVERVIEW_BASE=$OVERVIEW_GENERATION
        overview_update "$dir" </dev/null >/dev/null 2>&1 &
        OVERVIEW_PID=$!
    fi
    if [[ -n $OVERVIEW_PID ]]; then
        OVERVIEW_HINT='正在刷新…'
        if [[ -n $OVERVIEW_UPDATED && $OVERVIEW_STALE == 1 ]]; then OVERVIEW_HINT='旧记录 · 正在刷新…'; fi
    elif ((failed==75)); then
        OVERVIEW_HINT='管理任务进行中，稍后按 R'
    elif ((failed)); then
        OVERVIEW_HINT='刷新失败'
        if [[ -n $OVERVIEW_UPDATED ]]; then OVERVIEW_HINT+='，显示上次记录'; fi
    else
        TZ=Asia/Shanghai printf -v stamp '%(%H:%M:%S)T' "$OVERVIEW_UPDATED"
        OVERVIEW_HINT="更新于 $stamp"
    fi
}
