# 网速偏移和菜单行必须使用同一次测量。绘制中收到 WINCH 时丢弃本帧登记，
# 保留上次焦点和反馈，让主循环用已有概览重新排版。
menu_choice() {
    local SITE_MENU_LABEL=站点管理
    if [[ ${OVERVIEW[mode]:-full} == light ]]; then SITE_MENU_LABEL='站点与证书（未启用）'; fi
    local UI_FIXED_LAYOUT=1 UI_NAV_HEIGHT=0
    local -a UI_NAV_KEYS=() UI_NAV_AT=()
@@{menu_options}
    ui_options 0 '退出'
    if ((UI_RESIZED)); then printf -v "$1" resize; return; fi
    speed_input "$1" 主菜单 "$2"
}
menu() {
    local UI_FOCUS='' SPEED_PENDING=0
    local op line offset compact CPU_PREV_TOTAL=0 CPU_PREV_REST=0 HOST_DISK HOST_CPUS CPU_USAGE
    local -a below
    local -A OVERVIEW=()
    local OVERVIEW_HINT='' OVERVIEW_UPDATED='' OVERVIEW_STALE=1 use_cache=0
    op=''
    if [[ -t 0 && -t 1 ]]; then use_cache=1; fi
    while :; do
        ui_screen
        ui_size
        cpu_sample
        compact=''
        if ((UI_ROWS<=29)); then compact=compact; fi
        system_brief "$compact"
        if ((use_cache)) && [[ $op != resize ]]; then overview_prepare "$op"; fi
        if ((!use_cache)); then
            OVERVIEW[mode]=full
            if light_installed; then OVERVIEW[mode]=light; fi
        fi
        mapfile -t below < <(
            local title=主菜单 hint=$OVERVIEW_HINT
            # 矮屏或多处折行时，组件区可能已经滚走。提示紧贴菜单选项。
            if [[ -n $hint ]] && ((UI_ROWS<=24 || UI_COLS<68)); then
                title+="  $hint"
                hint=''
            fi
            if ((use_cache)); then overview_render "$compact" "$hint"
            else ui_overview "$compact"; fi
            if ((UI_ROWS>=27)); then ui_title "$title"
            else ui_title "$title" "$compact"; fi
        )
        offset=3
        for line in "${below[@]}"; do
            ui_physical_rows "$line" "$UI_COLS"
            offset=$((offset+UI_LINE_ROWS))
        done
        resource_line
        if [[ -n ${SPEED_PID:-} ]]; then speed_lines; fi
        printf '%s\n' "${below[@]}"
        menu_choice op "$offset"
        case $op in
@@{menu_routes}
            refresh|ready|resize) continue ;;
            0) overview_stop; return 0 ;; *) ui_warn '无效选项' ;;
        esac
    done
}
