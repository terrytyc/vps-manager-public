# 写操作拿锁后即标旧，部分失败也要重新读取现场。检查和巡检只在已拿锁时刷新。
overview_note_action() {
    [[ -n ${OVERVIEW_REQUEST:-} ]] || return 0
    if [[ $1 == read ]]; then
        [[ ${OVERVIEW_CHECK:-0} == 1 ]] || return 0
    elif declare -F overview_invalidate >/dev/null; then
        (overview_invalidate "$1") </dev/null >/dev/null 2>&1 || :
    fi
    if [[ $1 != urgent ]]; then : 2>/dev/null >"$OVERVIEW_REQUEST" || :; fi
}
MANAGER_LOCK_PID=''
# 交互式写入立即提示，读取允许短等，整机维护按调用方给出的秒数等待。
# 防护操作在锁内预检后才知道是否有变化，defer 将标旧推迟到确认变化之后。
lock_manager() {
    local wait=0 kind=${1:-write} mark=${2:-}
    case $kind in
        read) wait=3 ;;
        urgent) if [[ $mark != defer ]]; then overview_note_action urgent; fi ;;
        write) ;;
        *) wait=$kind ;;
    esac
    if ! exec 9>/run/lock/xray-manager.lock; then
        if [[ $kind == urgent ]]; then return 1; fi
        die '管理锁不可用，请检查 /run/lock'
    fi
    if ! flock -w "$wait" 9; then
        exec 9>&-
        case $kind in
            urgent) return 75 ;;
            write) die '管理任务正在执行，请稍后重试' ;;
            read) die '等待 3 秒后管理锁仍被占用，其他检查、维护或配置操作正在执行，请稍后重试' ;;
            *) log "等待管理锁 ${wait} 秒超时"; return 75 ;;
        esac
    fi
    MANAGER_LOCK_PID=$BASHPID
    if [[ $kind != urgent && $mark != defer ]]; then overview_note_action "$kind"; fi
}
