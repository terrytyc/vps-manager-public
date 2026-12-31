# 交互终端逐键读取，管道和重定向仍按行处理。完整消费方向键序列。
ui_key() {
    local seq='' c
    IFS= read -rsn1 "$@" REPLY || return $?
    [[ $REPLY == $'\e' ]] || return 0
    REPLY=esc
    IFS= read -rsn1 -t 0.12 c || return 0
    [[ $c == '[' || $c == O ]] || return 0
    REPLY=other
    while IFS= read -rsn1 -t 0.12 c; do
        # Linux 控制台 F1–F5 的 ESC [[ A–E 不能留下字母快捷键。
        if [[ -z $seq && $c == '[' ]]; then IFS= read -rsn1 -t 0.12 c || :; return 0; fi
        seq+=$c
        [[ $c == [0-9:\;?] ]] || break
    done
    case $seq in
        A) REPLY=up ;; B) REPLY=down ;;
        200~|201~) if [[ -v web_paste ]]; then REPLY=$seq; fi ;;
    esac
}
# 在提示行等输入，只有首页和网速监控会在空闲时刷新状态。
ui_wait_key() {
    local rc delay=1 ticks=0 checking=0
    case ${1:-} in
        主菜单) if [[ -n ${OVERVIEW_PID:-} ]]; then checking=1; fi ;;
        monitor) ;;
        *) ui_key; return ;;
    esac
    if ((checking || ${SPEED_PENDING:-0})); then delay=0.1; fi
    while :; do
        if ((${UI_RESIZED:-0})); then REPLY=resize; return 0; fi
        if ui_key -t "$delay"; then return 0; else rc=$?; fi
        if ((rc<=128)); then return "$rc"; fi
        if ((${UI_RESIZED:-0})); then REPLY=resize; return 0; fi
        if [[ $delay == 0.1 ]]; then
            if ((checking)) && ! overview_busy; then REPLY=ready; return 0; fi
            ticks=$(((ticks+1)%10))
            # 首个样本一到就替换占位符，之后仍每秒更新一次。
            if ((${SPEED_PENDING:-0})) && [[ -s ${SPEED_ROOT:-/dev/null}/network ]]; then
                SPEED_PENDING=0 ticks=0
            elif ((ticks)); then continue; fi
            if ((!checking)) && { ((!${SPEED_PENDING:-0})) || ! kill -0 "$SPEED_PID" 2>/dev/null; }; then
                delay=1
            fi
        fi
        if [[ -n ${UI_REFRESH:-} ]]; then speed_redraw "$UI_REFRESH" "$1"; fi
    done
}
# 按已记录的物理行偏移移动标记，不干扰实时网速刷新的位置。
ui_pointer() {
    (( ! ${UI_RESIZED:-0} )) || return 0
    if (($1>=0)); then printf '\0337\r\033[%dA \0338' "$((h-at[$1]))"; fi
    printf '\0337\r\033[%dA›\0338' "$((h-at[$2]))"
}
# 焦点由当前菜单保存。整页只画一次，方向键仅移动左侧标记。
ui_choice() {
    local input='' REPLY i focus=0 prev=-1 k hot prompt visual=0 multi=0
    # 紧贴操作提示，按真实折行计入方向键、勾选重画和首页网速的光标偏移。
    if [[ -n ${UI_FEEDBACK:-} && -s $UI_FEEDBACK ]]; then
        ui_nav_line '' "$(<"$UI_FEEDBACK")"
        rm -f -- "$UI_FEEDBACK"
    fi
    local -a keys=("${UI_NAV_KEYS[@]}") at=("${UI_NAV_AT[@]}")
    local n=${#keys[@]} h=${UI_NAV_HEIGHT:-0} cols=${UI_COLS:-80}
    UI_NAV_KEYS=() UI_NAV_AT=() UI_NAV_HEIGHT=0
    if [[ ! -t 0 ]]; then
        # 草稿中的 0 表示提交预览，管道提前结束时必须放弃草稿。
        if ! read -r input; then
            if [[ ${3:-} == draft ]]; then input=q; else input=0; fi
        fi
        printf -v "$1" '%s' "${input:-0}"
        return 0
    fi
    if [[ ${3:-} == multi ]]; then multi=1; fi
    if [[ -n ${UI_REFRESH:-} ]]; then UI_REFRESH=$((UI_REFRESH+h)); fi
    if [[ -t 1 && ${TERM:-dumb} != dumb ]] && ((h<${UI_ROWS:-24})); then visual=1; fi
    for i in "${!keys[@]}"; do
        if [[ ${keys[i]} == "${UI_FOCUS:-}" ]]; then focus=$i; fi
    done
    prompt='↑↓ 移动   回车选择   Esc 返回'
    if ((multi && cols>=44)); then prompt='↑↓ 移动   空格勾选   回车选择   Esc 返回'
    elif ((cols>=48)); then prompt+='   数字直达'
    fi
    if ((multi && cols<44)); then prompt='↑↓ 移动  空格勾选  ↵ 选择  Esc 返回'; fi
    if [[ ${2:-} == 主菜单 ]]; then
        prompt="${prompt/返回/退出}   R 刷新"
    fi
    while :; do
        if ((visual && ${UI_RESIZED:-0})); then visual=0; prev=-1; printf '\n'; fi
        k=${keys[focus]:-0}
        if ((prev!=focus)); then
            if ((visual && n)); then ui_pointer "$prev" "$focus"; fi
            if ((prev<0 || !visual)); then
                hot=$k
                case $hot in 10) hot=A ;; 11) hot=B ;; 12) hot=C ;; 13) hot=D ;; esac
                # 提示不得多占一行，否则指针和重绘都会错位。
                ui_cells "$prompt"
                if ((UI_WIDTH+(visual?4:8)>cols)); then
                    if [[ ${2:-} == 主菜单 ]]; then prompt='↑↓ 移动  ↵ 选择  R 刷新  Esc 退出'
                    elif ((multi)); then prompt='↑↓ 移动  空格勾选  ↵ 选择  Esc'
                    else prompt='↑↓ 移动  ↵ 选择  Esc'; fi
                    ui_cells "$prompt"
                    if ((UI_WIDTH+(visual?4:8)>cols)); then
                        if [[ ${2:-} == 主菜单 ]]; then prompt='↑↓ ↵ R 刷新 Esc'
                        else prompt='↑↓  ↵  Esc'; fi
                    fi
                    if ((cols<23)) && [[ ${2:-} == 主菜单 ]]; then prompt='↵ R Esc'
                    elif ((cols<18)); then prompt='↑↓ ↵'; fi
                fi
                if ((visual)); then printf '  %s  ' "$prompt"
                else printf '\r  [%s] %s  ' "$hot" "$prompt"; fi
            fi
            prev=$focus
        fi
        ui_wait_key "${2:-}" || REPLY=esc
        if ((${UI_RESIZED:-0})); then visual=0; fi
        case $REPLY in
            r|R|ready|resize)
                [[ ${2:-} == 主菜单 ]] || continue
                if [[ $REPLY == ready || $REPLY == resize ]]; then input=$REPLY
                elif [[ -n ${OVERVIEW_PID:-} ]]; then continue
                else input=refresh; fi
                UI_FOCUS=$k
                break ;;
            up|down)
                if ((n)); then
                    if [[ $REPLY == up ]]; then focus=$(((focus+n-1)%n)); else focus=$(((focus+1)%n)); fi
                fi
                continue ;;
            esc) input=${UI_ESC:-0} ;;
            '') input=$k ;;
            ' ')
                ((multi)) || continue
                case ${UI_ITEMS[k]:-} in '[ ] '*|'[✓] '*) input=$k ;; *) continue ;; esac ;;
            q|Q) if [[ ${2:-} == 主菜单 || -n ${UI_REFRESH:-} ]]; then input=0; else input=$REPLY; fi ;;
            [0-9sSpPnN]) input=$REPLY ;;
            [aA]) input=10 ;; [bB]) input=11 ;; [cC]) input=12 ;; [dD]) input=13 ;;
            *) continue ;;
        esac
        # 仅接受本页登记的快捷键，不可选项和其他页面的键不触发重绘。
        for i in "${!keys[@]}"; do
            if [[ ${keys[i],,} == "${input,,}" ]]; then
                if ((visual && i!=focus)); then ui_pointer "$focus" "$i"; fi
                UI_FOCUS=${keys[i]}
                break 2
            fi
        done
        # 无菜单时保留原始输入，Esc 可按编辑器约定单独放弃草稿。
        if ((!n)) || [[ $REPLY == esc || $input == 0 ]]; then break; fi
    done
    if ((visual)); then printf '\r\033[2K'; else printf '\n'; fi
    if ((multi && visual)) && [[ $input =~ ^[1-9][0-9]?$ ]]; then
        case ${UI_ITEMS[input]:-} in
            '[ ] '*|'[✓] '*) printf '\033[%dA\r\033[J' "$h" ;;
            *) if [[ " ${4:-} " == *" $input "* ]]; then printf '\033[%dA\r\033[J' "$h"; fi ;;
        esac
    fi
    if [[ ${5:-} == source && -z $REPLY && $input == [1-6] ]]; then input="source:$input"; fi
    printf -v "$1" '%s' "$input"
}

# 动态列表保留原编号。超过九项时可键入多位数字，回车提交。
ui_index() {
    local label=$1 total=$2 pos=1 digits='' extra=0 sign=' ' hint='回车选择'
    [[ $total =~ ^[0-9]+$ ]] || die '无法读取列表长度。'
    if [[ ! -t 0 ]]; then read -r REPLY || REPLY=0; REPLY=${REPLY:-0}; return 0; fi
    if ((!total)); then REPLY=0; return 0; fi
    ui_cells "$label"
    if ((UI_WIDTH+20+${#total}>${UI_COLS:-80})); then printf '  %s\n' "$label"; label=''; fi
    if ((20+${#total}>${UI_COLS:-80})); then hint='↵'; fi
    while :; do
        if ((extra)); then sign='!'; else sign=' '; fi
        printf '\r  %s  ↑↓ [%*s]%s %s ' "$label" "${#total}" "${digits:-$pos}" "$sign" "$hint"
        ui_key || REPLY=esc
        case $REPLY in
            esc) REPLY=0; break ;;
            up) pos=$(((pos+total-2)%total+1)); digits=''; extra=0 ;;
            down) pos=$((pos%total+1)); digits=''; extra=0 ;;
            '') if ((extra)); then printf '\a'; continue; fi; REPLY=${digits:-$pos}; break ;;
            $'\177'|$'\b') if ((extra)); then extra=$((extra-1)); else digits=${digits%?}; fi ;;
            [0-9])
                if ((total<=9)) || [[ $REPLY == 0 && -z $digits ]]; then break; fi
                if ((${#digits}<${#total})); then digits+=$REPLY; else extra=$((extra+1)); fi ;;
        esac
    done
    printf '\n'
}

ui_mark() { if (($1)); then printf '[✓]'; else printf '[ ]'; fi; }
ui_multi() {
    local header i
    ui_screen
    header=$(ui_title "$2"; if [[ $3 ]]; then printf '%s\n' "$3"; fi)
    ui_nav_line '' "$header"$'\n'
    for i in "${!UI_ITEMS[@]}"; do
        if ((i)); then ui_options "$i" "${UI_ITEMS[i]}"; fi
    done
    ui_options 0 "${UI_ITEMS[0]}"
    ui_choice "$1" 多选 multi "${4:-}" "${5:-}"
}

# 单次操作在独立子进程运行，回到上级菜单时释放文件锁和临时文件。
ui_run() {
    local rc UI_NOTICE=''
    # 内层操作只通知自己的调用者。先等该操作清理、写完回执并释放锁，再刷新一次。
    local OVERVIEW_REQUEST=${OVERVIEW_REQUEST:+$WORK/.overview-child} OVERVIEW_CHECK=0
    case $* in 'service_action diagnose'|'service_action audit'|patrol_cli) OVERVIEW_CHECK=1 ;; esac
    if [[ -t 0 && -t 1 && ${UI_VIEW:-0} != 1 ]]; then
        UI_NOTICE=$WORK/.result
        # 同时覆盖主菜单、独立恢复菜单。外层工作目录会存活至下一次选择。
        if [[ ${TERM:-dumb} != dumb && -z ${UI_FEEDBACK:-} ]]; then UI_FEEDBACK=$WORK/.feedback; fi
    fi
    # 不能把命令放入 if 或 ||，以免 Bash 关闭事务内部的 errexit。
    set +e
    (
        set -Eeuo pipefail
        local action_parent=$WORK
        local WORK
        # shellcheck disable=SC2030
        WORK=$(mktemp -d "$action_parent/action.XXXXXXXX")
        # errexit 可能先退出函数作用域，提前固定清理路径，避免误删上级菜单的 WORK。
        # shellcheck disable=SC2064
        trap "$(printf 'rm -rf -- %q' "$WORK")" EXIT
        "$@"
    )
    rc=$?
    set -e
    if [[ -n $OVERVIEW_REQUEST ]] && declare -F overview_after_action >/dev/null; then
        overview_after_action "$OVERVIEW_REQUEST"
    fi
    if ((rc)) && [[ $* != 'service_action diagnose' && $* != 'service_action audit' && $* != 'xray_selfcheck' && $* != 'patrol_cli' ]]; then ui_danger "操作未完成（退出码 $rc），请核对以上提示。"; fi
    if [[ -n $UI_NOTICE ]]; then
        if ((rc)); then rm -f -- "$UI_NOTICE"; ui_pause
        else ui_receipt; fi
    fi
    # 主菜单和子菜单各有独立进程。替换成功后逐层退出，避免继续执行旧代码。
    if [[ -n ${OVERVIEW_SESSION:-} && -f $OVERVIEW_SESSION/.script-updated ]]; then exit 0; fi
}
