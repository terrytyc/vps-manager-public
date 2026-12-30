ui_light_ports() {
    local list='Vision 443'
    if ((P_VIS)); then list+="、$P_VIS"; fi
    if ((P_REAL)); then list+="  REALITY XHTTP $P_REAL"; fi
    UI_LABEL_WIDTH=14 ui_row 入口 "$list"
}
status() {
    local OVERVIEW_SAVE_LIVE=1
    local CPU_PREV_TOTAL=0 CPU_PREV_REST=0 HOST_DISK HOST_CPUS CPU_USAGE
    cpu_sample
    system_brief
    sleep 0.15
    resource_line
    ui_overview
    if [[ -f $STATE_DIR/settings.json ]] && ! xray_intentionally_absent; then
        require_v2
        if is_light; then ui_light_ports
        else UI_LABEL_WIDTH=14 ui_row 独立入口 "$(ui_ports)"; fi
    fi
}
diagnose() { panel_diagnose; }
# 路径允许空格和中文，终端复用菜单按键解析，管道仍按行读取。
web_read_path() {
    # 在命令替换的子进程里管理粘贴模式，中断也会复原，不影响主进程的清理。
    if [[ -t 2 && ${TERM:-dumb} != dumb ]]; then
        trap 'printf "\\033[?2004l" >&2' EXIT
        printf '\033[?2004h' >&2
    fi
    local LC_ALL=C.UTF-8 REPLY text='' i UI_WIDTH web_paste=0 multiline=0
    printf '  本机 HTML 文件路径（留空回车或 Esc 返回）  ' >&2
    while :; do
        ui_key || { text=''; break; }
        case $REPLY in
            esc|$'\004') text=''; break ;;
            200~) web_paste=1 ;;
            201~) web_paste=0; if ((multiline)); then break; fi ;;
            '') if ((web_paste)); then multiline=1; else break; fi ;;
            $'\177'|$'\b')
                [[ -n $text ]] || continue
                ui_cells "${text: -1}"
                text=${text%?}
                for ((i=0;i<UI_WIDTH;i++)); do printf '\b \b' >&2; done ;;
            [[:print:]]) text+=$REPLY; printf '%s' "$REPLY" >&2 ;;
        esac
    done
    printf '\n' >&2
    # 未标注粘贴边界的终端也不能把已排队的第二行当成确认键。
    if [[ -n $text ]] || ((multiline)); then
        while IFS= read -rsn1 -t 0.001 REPLY; do multiline=1; done
        if ((multiline)); then ui_feedback '路径只能输入一行，已取消替换。'; text=''; fi
    fi
    printf '%s' "$text"
}
web_menu() {
    local file='' home=$WEB_DIR/index.html
    require_v2 site
    log "网页根目录 $WEB_DIR，现有页面部署时自动保留。"
    if [[ -t 0 ]]; then file=$(web_read_path) || return 1
    else ask file '替换首页的本机 HTML 文件，留空返回'; fi
    [[ -n $file ]] || return 0
    if [[ $file == -* ]]; then file=./$file; fi
    [[ -f $file && -r $file ]] || die '源文件不可读。'
    [[ ! -L $WEB_DIR && ! -L $home ]] || die '站点目录或首页是软链接，未写入。'
    # 仅发布确认前暂存的内容，等待输入及备份期间源文件和现有首页都可能发生变化。
    (
        local snapshot before=missing
        snapshot=$(mktemp "${WORK:-/tmp}/homepage.XXXXXXXX") || exit 1
        trap 'rm -f -- "$snapshot"' EXIT
        cat -- "$file" >"$snapshot" || die '读取源文件失败。'
        LC_ALL=C grep -q '[^[:space:]]' "$snapshot" || die '源文件为空，未替换首页。'
        if [[ -e $home ]]; then
            [[ -f $home ]] || die '现有首页不是普通文件。'
            if cmp -s -- "$snapshot" "$home"; then ui_feedback '页面内容未改变。'; exit 0; fi
            before=$(sha256sum <"$home") || die '无法核对现有首页。'
        fi
        web_recheck() {
            [[ -f $file ]] && cmp -s -- "$snapshot" "$file" || die '源文件已变化，请重新确认。'
            [[ ! -L $WEB_DIR && ! -L $home ]] || die '站点目录或首页是软链接，未写入。'
            if [[ $before == missing ]]; then
                [[ ! -e $home ]] || die '站点已有新首页，请重新确认。'
            else
                [[ -f $home && $(sha256sum <"$home") == "$before" ]] || die '现有首页已变化，请重新确认。'
            fi
        }
        ui_row '首页文件' "$home ← $file"
        yesno '确认替换首页？无需重载服务。' || { ui_feedback '已取消，首页未替换。'; exit 0; }
        ui_report
        lock_manager
        web_recheck
        cb_before edit nginx || die '站点备份失败，未替换首页'
        web_recheck
        xm_install "$snapshot" "$home" 644 || die '首页写入失败。'
        ui_row '站点首页' '已替换' "$home"
    )
}
