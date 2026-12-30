# 读取全部处理器的时间增量，guest 已包含在 user/nice 中。等待 I/O 不计入忙碌时间。
cpu_sample() {
    local user nice kernel idle wait irq soft steal total rest elapsed used
    CPU_USAGE='--'
    read -r _ user nice kernel idle wait irq soft steal _ < /proc/stat || return 0
    total=$((user+nice+kernel+idle+wait+irq+soft+steal))
    rest=$((idle+wait))
    elapsed=$((total-${CPU_PREV_TOTAL:-0}))
    used=$((elapsed-rest+${CPU_PREV_REST:-0}))
    if ((${CPU_PREV_TOTAL:-0}>0 && elapsed>0 && used>=0 && used<=elapsed)); then
        used=$(((used*1000+elapsed/2)/elapsed))
        printf -v CPU_USAGE '%d.%d%%' "$((used/10))" "$((used%10))"
    fi
    CPU_PREV_TOTAL=$total CPU_PREV_REST=$rest
}
resource_line() {
    local load='--' mem='--' line cols=${UI_COLS:-80} k value total=0
    cpu_sample
    read -r load _ < /proc/loadavg || load='--'
    while read -r k value _; do
        case $k in
            MemTotal:) total=$value ;;
            MemAvailable:) if ((total>0)); then mem="$(((100*(total-value)+total/2)/total))%"; fi; break ;;
        esac
    done < /proc/meminfo
    local fmt gap='    '
    if ((cols>=68)); then gap='          '; fi
    # shellcheck disable=SC2059
    for fmt in "  资源${gap}CPU %-6s 负载 %s/%s核  内存 %s  磁盘 %s" \
               '  CPU %s  负载 %s/%s核  内存 %s  磁盘 %s' \
               '  CPU %s 负载 %s/%s核 内存%s 磁盘%s' \
               '  CPU %s 负载 %s/%s核 内存%s 盘%s' \
               'CPU%s L%s/%s M%s D%s'; do
        printf -v line "$fmt" "$CPU_USAGE" "$load" "$HOST_CPUS" "$mem" "$HOST_DISK"
        ui_cells "$line"; if ((UI_WIDTH<cols)); then break; fi
    done
    if ((UI_WIDTH>=cols)); then
        line="CPU$CPU_USAGE"
        if ((${#line}>cols)); then line=''; fi
    fi
    printf '%s\n' "$line"
}
system_brief() {
    local os width=8
    if ((${UI_COLS:-80}>=68)); then width=14; fi
    os=$(awk -F= '$1=="PRETTY_NAME"{gsub(/"/,"",$2);print $2}' /etc/os-release)
    HOST_CPUS=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null) || HOST_CPUS='?'
    HOST_DISK=$(df -P / |awk 'NR==2{print $5}')
    if [[ ${1:-} == compact ]]; then
        if ((${UI_ROWS:-24}>=26)); then printf '\n'; fi
        ui_color '1;36' 主机状态
        printf '%*s%s\n' "$((width-6))" '' "$os"
    else
        ui_title 主机状态
        UI_LABEL_WIDTH=$width ui_row 系统 "$os"
    fi
}
stack_badges_collect() {
    local status
    if [[ ${OVERVIEW[mode]:-full} == light ]]; then OVERVIEW[bark_state]=absent OVERVIEW[bark_version]=''
    else bark_brief_collect; fi
    OVERVIEW[ufw_state]=inactive
    if command -v ufw >/dev/null; then
        OVERVIEW[ufw_state]=unknown
        if status=$(LC_ALL=C ufw status 2>/dev/null); then
            case ${status%%$'\n'*} in
                'Status: active') OVERVIEW[ufw_state]=active ;;
                'Status: inactive') OVERVIEW[ufw_state]=inactive ;;
            esac
        fi
    fi
}
stack_badges() {
    local uf hint=${1:-}
    if [[ ${OVERVIEW[mode]:-full} != light ]]; then bark_brief_render component; fi
    case ${OVERVIEW[ufw_state]:-} in
        active) uf=$(ui_color 32 '● 已启用') ;;
        inactive) uf=$(ui_color 33 '○ 未启用') ;;
        *) uf=$(ui_color 33 '○ 待核对') ;;
    esac
    # 矮屏没有组件标题，借用 UFW 的版本栏，窄屏时收紧间距。
    if [[ -n $hint ]]; then
        ui_cells "$hint"
        if ((UI_WIDTH+28>=${UI_COLS:-80})); then printf '  UFW  %s  %s\n' "$uf" "$hint"; return; fi
    fi
    ui_component UFW "$uf" "$hint"
}
