# 菜单与状态共用终端列宽。忽略颜色序列，中文、日文及全角标点按两列计。
ui_size() {
    local size='' cols=${COLUMNS:-80} rows=${LINES:-24}
    UI_RESIZED=0
    if [[ -t 0 ]]; then
        trap 'UI_RESIZED=1' WINCH
        size=$(stty size 2>/dev/null) || size=''
    fi
    if [[ $size =~ ^([1-9][0-9]*)[[:space:]]([1-9][0-9]*)$ ]]; then
        rows=${BASH_REMATCH[1]} cols=${BASH_REMATCH[2]}
    fi
    [[ $cols =~ ^[1-9][0-9]{0,3}$ ]] || cols=80
    [[ $rows =~ ^[1-9][0-9]{0,3}$ ]] || rows=24
    UI_COLS=$cols UI_ROWS=$rows
}
# 统一输入提示。方括号只显示真实的回车默认值，敏感项永远不显示内容。
ui_prompt() {
    if [[ -n ${2:-} ]]; then printf '  %s [%s] ' "$1" "$2"
    else printf '  %s ' "$1"; fi
}
# 开关统一以「当前 → 目标」显示；输入编号只改变草稿，立即写入的开关另问一次。
ui_toggle() {
    local label=$1 state=$2 on=${3:-开启} off=${4:-关闭}
    case $state in
        1|true|开启) printf '%s  %s → %s' "$label" "$on" "$off" ;;
        0|false|关闭) printf '%s  %s → %s' "$label" "$off" "$on" ;;
        *) printf '%s  状态未知' "$label"; return 1 ;;
    esac
}
ui_toggle_confirm() {
    case $2 in
        1|true) yesno "当前已开启，确认关闭$1？" n ;;
        0|false) yesno "当前已关闭，确认开启$1？" n ;;
        *) ui_warn "无法确认$1当前状态，未修改。"; return 1 ;;
    esac
}
ui_port() {
    if [[ $1 == 0 ]]; then printf '停用'; else printf '%s' "$1"; fi
}
ui_ports() {
    printf '%s' "Vision $(ui_port "$P_VIS")  REALITY XHTTP $(ui_port "$P_REAL")"
    if [[ ${MODE:-full} != light ]]; then printf '%s' "  TLS XHTTP $(ui_port "$P_TLS")"; fi
}
ui_cells() {
    local LC_ALL=C.UTF-8 raw=$1 esc=$'\033''\[[0-9;]*m' wide
    while [[ $raw =~ $esc ]]; do raw=${raw/"${BASH_REMATCH[0]}"/}; done
    wide=${raw//[!⺀-鿿가-힣豈-﫿！-～￠-￦]/}
    UI_WIDTH=$((${#raw}+${#wide}))
}
ui_pad() {
    local gap
    ui_cells "$1"
    gap=$(($2-UI_WIDTH))
    if ((gap<2)); then gap=2; fi
    printf '%s%*s' "$1" "$gap" ''
}
# 只在交互式查看结果时等待。先让 ui_run 的子进程退出，释放文件锁和临时目录。
ui_pause() {
    [[ -t 0 && -t 1 ]] || return 0
    local REPLY
    printf '\n  按任意键继续…'
    ui_key || :
    if [[ ${TERM:-dumb} == dumb ]]; then printf '\n'; else printf '\r\033[2K'; fi
}
# 操作确认后显式登记结果。标记跨子进程和管道，回到 ui_run 后才等待，此时已释放管理锁。
UI_NOTICE=''
UI_FEEDBACK=''
ui_report() {
    if [[ -n ${UI_NOTICE:-} ]]; then : >"$UI_NOTICE"; fi
}
ui_receipt() {
    if [[ -n ${UI_NOTICE:-} && -f $UI_NOTICE ]]; then
        rm -f -- "$UI_NOTICE"
        ui_pause
    fi
}
ui_result() {
    local UI_VIEW=1
    ui_screen
    if [[ $1 == -t ]]; then ui_title "$2"; shift 2; fi
    ui_run "$@"
    ui_pause
}
# 标签和值之间留两格。说明紧跟值，宽度不足时缩进到下一行。
ui_row() {
    local label=$1 body=$2 detail=${3:-} width=${UI_LABEL_WIDTH:-14} cols=${UI_COLS:-80} used
    if ((cols<68)) && [[ -z ${UI_LABEL_WIDTH:-} ]]; then width=10; fi
    ui_cells "$label"
    if ((UI_WIDTH+2>width)); then width=$((UI_WIDTH+2)); fi
    ui_cells "$body"
    used=$((2+width+UI_WIDTH))
    if ((used>=cols && width>10)); then
        ui_cells "$label"
        width=$((UI_WIDTH+2))
        ui_cells "$body"
        used=$((2+width+UI_WIDTH))
    fi
    printf '  '
    ui_pad "$label" "$width"
    printf '%s' "$body"
    if [[ -n $detail ]]; then
        ui_cells "$detail"
        if ((used+2+UI_WIDTH>=cols)); then
            printf '\n    %s' "$detail"
        else
            printf '  %s' "$detail"
        fi
    fi
    printf '\n'
}
# 不随窗口宽度改变操作顺序。每一项独占一行，键位和文字有固定的阅读起点。
# 宽字符不能从最后一个单元格开始。只对需要折行的混排文本逐字累计。
ui_physical_rows() {
    local LC_ALL=C.UTF-8 text=$1 cols=$2 i cells=0 size esc=$'\033''\[[0-9;]*m'
    ui_cells "$text"
    UI_LINE_ROWS=1
    ((UI_WIDTH>cols)) || return 0
    while [[ $text =~ $esc ]]; do text=${text/"${BASH_REMATCH[0]}"/}; done
    if ((UI_WIDTH==${#text})); then UI_LINE_ROWS=$(((UI_WIDTH-1)/cols+1)); return 0; fi
    for ((i=0;i<${#text};i++)); do
        case ${text:i:1} in [⺀-鿿가-힣豈-﫿！-～￠-￦]) size=2 ;; *) size=1 ;; esac
        if ((cells+size>cols && cells)); then UI_LINE_ROWS=$((UI_LINE_ROWS+1)); cells=0; fi
        cells=$((cells+size))
    done
}
# 每页只登记可操作行的键和实际起始位置。说明、空行和折行也占用终端行数。
ui_nav_line() {
    local key=$1 text=$2 line
    if [[ -t 0 && -t 1 && ${UI_NAV_HEIGHT:-0} == 0 ]]; then
        # ui_run 在子进程中运行，进入新页面时重新接管窗口变化。
        trap 'UI_RESIZED=1' WINCH
        if ((${UI_RESIZED:-0} && !${UI_FIXED_LAYOUT:-0})); then ui_size; fi
    fi
    printf '%s\n' "$text"
    [[ -t 0 && -t 1 ]] || return 0
    if [[ -n $key ]]; then
        UI_NAV_KEYS+=("$key")
        UI_NAV_AT+=("${UI_NAV_HEIGHT:-0}")
    fi
    while IFS= read -r line; do
        ui_physical_rows "$line" "${UI_COLS:-80}"
        UI_NAV_HEIGHT=$((${UI_NAV_HEIGHT:-0}+UI_LINE_ROWS))
    done <<<"$text"
}
ui_options() {
    local key hot line fmt='  %*s  %s' width=${UI_KEY_WIDTH:-1}
    if [[ ${UI_COLOR_ON:-0} == 1 ]]; then fmt=$'  \033[1m%*s\033[0m  %s'; fi
    while (($#>=2)); do
        key=$1 hot=$1
        if [[ -t 0 ]]; then
            case $key in 10) hot=A ;; 11) hot=B ;; 12) hot=C ;; 13) hot=D ;; esac
        fi
        # shellcheck disable=SC2059
        printf -v line "$fmt" "$width" "$hot" "$2"
        if [[ $2 == '[-] '* ]]; then key=''; fi
        ui_nav_line "$key" "$line"
        shift 2
    done
}

# 首行为表头。按实际内容计算各列宽度；窄屏按记录分组，不裁掉值。
ui_table() {
    local n=$1 i col full=2 value
    shift
    local -a cells=("$@") widths=()
    ((n>0 && ${#cells[@]}>=n && ${#cells[@]}%n==0)) || return 1
    for i in "${!cells[@]}"; do
        col=$((i%n))
        ui_cells "${cells[i]}"
        if ((UI_WIDTH>${widths[col]:-0})); then widths[col]=$UI_WIDTH; fi
    done
    for ((col=0;col<n;col++)); do full=$((full+${widths[col]:-0}+2)); done
    if ((full-2>=${UI_COLS:-80})); then
        for ((i=n;i<${#cells[@]};i+=n)); do
            if ((i>n)); then printf '\n'; fi
            printf '  %s %s\n' "${cells[0]}" "${cells[i]}"
            for ((col=1;col<n;col++)); do
                printf '    %s %s\n' "${cells[col]}" "${cells[i+col]}"
            done
        done
        return 0
    fi
    for i in "${!cells[@]}"; do
        col=$((i%n))
        value=${cells[i]}
        if ((col==0)); then printf '  '; fi
        if ((col+1==n)); then printf '%s\n' "$value"
        else ui_pad "$value" "$((${widths[col]:-0}+2))"; fi
    done
}
# 仅在交互终端启用强调，关闭颜色时依然有完整的文字状态。
ui_color() {
    if [[ ${UI_COLOR_ON:-0} == 1 ]]; then
        printf '\033[%sm%s\033[0m' "$1" "$2"
    else
        printf '%s' "$2"
    fi
}
# 只切换当前可见页。标题也用于同一页内的分组，不在 ui_title 中擦屏。
ui_screen() {
    [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] || return 0
    printf '\033[H\033[2J'
}
ui_page() {
    ui_screen
    ui_title "$@"
}
# 短提示由下一次等待选择时消费。加载画面和分段标题不能提前消耗它。
ui_feedback() {
    if [[ -n ${UI_FEEDBACK:-} && ${UI_VIEW:-0} != 1 ]]; then
        printf '  %s\n' "$*" >>"$UI_FEEDBACK"
    else
        printf '%s\n' "$*" >&2
    fi
}
ui_title() {
    local title=$1
    if [[ ${2:-} != compact ]]; then printf '\n'; fi
    if [[ $title == *' > '* ]]; then
        local parent=${title% > *}
        printf '%s › ' "${parent// > / › }"
        title=${title##* > }
    fi
    ui_color '1;36' "$title"
    printf '\n'
}
ui_warn() { ui_color '1;33' "  $*" >&2; printf '\n' >&2; }
ui_danger() { ui_color '1;31' "  $*" >&2; printf '\n' >&2; }
