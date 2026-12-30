# 未知选项与多余参数统一返回 2。检查在创建工作目录、加锁、调用服务之前完成。
cli_args_valid() {
    local cmd item seen=' '
    (($#)) || return 0
    cmd=$1
    shift
    case $cmd in
        @@{simple}) (($#==0)) ;;
        --guard) (($#>0)) ;;
        --schedule)
            (($#==1 || $#==2)) && [[ $1 =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || return 1
            if (($#==1)) || [[ $2 == all || $2 == none ]]; then return 0; fi
            [[ $2 =~ ^(os|agh|xray|geo|acme|bark)(,(os|agh|xray|geo|acme|bark))*$ ]] || return 1
            for item in ${2//,/ }; do
                [[ $seen != *" $item "* ]] || return 1
                seen+="$item "
            done ;;
        --verify-backup|--restore|--backup)
            if [[ $cmd == --verify-backup ]]; then (($#==1)) || return 1; fi
            if [[ $cmd != --backup && $# != 0 ]]; then
                [[ $1 =~ ^[0-9]{8}-[0-9]{6}[.][a-zA-Z0-9]{8}$ ]] || return 1
                shift
            fi
            for item in "$@"; do
                case $item in xray|nginx|acme|agh|bark|system) ;; *) return 1 ;; esac
                [[ $seen != *" $item "* ]] || return 1
                seen+="$item "
            done ;;
        *) return 1 ;;
    esac
}
cli_root() {
    ((EUID==0)) || die '请使用 root 运行'
}
# 仅在正式入口创建的工作目录中登记刷新。子进程可写标记，无须替换事务自身的 EXIT。
OVERVIEW_REQUEST='' OVERVIEW_SESSION=''
overview_after_action() {
    local request=$1
    [[ -n $request && -f $request ]] || return 0
    rm -f -- "$request" 2>/dev/null || :
    if declare -F overview_refresh >/dev/null && [[ -n ${STATE_DIR:-} && ! -e $STATE_DIR/uninstalled.json ]]; then
        (overview_refresh) </dev/null >/dev/null 2>&1 || :
    fi
}
cli_finish() {
    local rc=$? WORK=$1
    # 主操作已有结果，收尾期间的信号不能覆盖原退出码或跳过工作目录清理。
    trap ':' HUP INT TERM
    trap - EXIT
    # 只关闭本进程取得的描述符。子进程取得的锁已由它自己释放。
    if [[ ${MANAGER_LOCK_PID:-} == "$BASHPID" && /proc/$BASHPID/fd/9 -ef /run/lock/xray-manager.lock ]]; then
        exec 9>&-
    fi
    speed_finish || :
    if declare -F overview_stop >/dev/null; then overview_stop >/dev/null 2>&1 || :; fi
    overview_after_action "$WORK/.overview-refresh"
    trap '' HUP INT TERM
    rm -rf -- "$WORK" || :
    exit "$rc"
}
cli_work() {
    cli_root
    WORK=$(mktemp -d /var/tmp/xray-manager.XXXXXXXX) || return 1
    OVERVIEW_SESSION=$WORK
    OVERVIEW_REQUEST=$WORK/.overview-refresh
    # shellcheck disable=SC2064
    trap "$(printf 'cli_finish %q' "$WORK")" EXIT
    trap 'exit 1' HUP INT TERM
    if (($#)); then first_run_dependencies "$1"; fi
    need flock
}
main() {
    VERBOSE=0
    UI_COLOR_ON=0
    if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then UI_COLOR_ON=1; fi
    ui_size
    if [[ ${1:-} == --verbose ]]; then VERBOSE=1; shift; fi
    if [[ ${1:-} == -h ]]; then shift; set -- --help "$@"; fi
    if ! cli_args_valid "$@"; then
        log '命令或参数无效，未执行任何操作。请用 -h 或 --help 查看用法。'
        return 2
    fi
    if (($#==0)); then cli_work menu; speed_begin; menu; return; fi
    local command=$1 OVERVIEW_CHECK=0
    case $command in
        --sync-bark|--check-acme|--reload-cert|--adopt)
            if light_installed; then die '轻量模式未启用站点、证书或 Bark。请用 1 → 1 → 4 切换模式。'; fi ;;
    esac
    case $command in --check|--audit|--health) OVERVIEW_CHECK=1 ;; esac
    shift
    case $command in
@@{dispatch}
        *) return 2 ;;
    esac
}
main "$@"
