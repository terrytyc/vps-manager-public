# 交互面板只显示结果。详细模式和失败时保留必要的原始诊断。
cert_expiry_epoch() {
    local until
    until=$(openssl x509 -in "$CERT_DIR/fullchain.crt" -noout -enddate 2>/dev/null) || { printf invalid; return; }
    LC_ALL=C date -d "${until#*=}" +%s 2>/dev/null
}
# 缓存只保存到期时间，每次展示用当前时间计算剩余天数。
cert_expiry_text() {
    local epoch now
    if (($#)); then epoch=$1
    else epoch=$(cert_expiry_epoch) || return 1; fi
    if [[ $epoch == invalid ]]; then printf '无有效证书'; return; fi
    [[ $epoch =~ ^(0|[1-9][0-9]{0,11})$ ]] || return 1
    printf -v now '%(%s)T' -1
    TZ=Asia/Shanghai printf '%(%F %H:%M)T 北京时间' "$epoch" || return 1
    if ((epoch<=now)); then printf '，已过期'; else printf '，剩余 %d 天' "$(((epoch-now)/86400))"; fi
}
speed_sample() {
    local iface=$1 dir=$2 parent=$3 line rx tx r0=0 t0=0 r1=0 t1=0 t now start=0 prev=0 elapsed span down up dpk=0 upk=0
    local interval=0.25
    local -a counters
    while [[ -d $dir ]] && kill -0 "$parent" 2>/dev/null; do
        read -r t _ </proc/uptime || break
        now=${t/./}
        line=$(awk -v nic="$iface:" '$1==nic {print $2,$10;exit}' /proc/net/dev)
        read -ra counters <<<"$line"
        [[ ${#counters[@]} == 2 ]] || break
        rx=${counters[0]} tx=${counters[1]}
        if ((prev==0 || rx<r1 || tx<t1)); then
            start=$now r0=$rx t0=$tx dpk=0 upk=0
        elif ((now>prev)); then
            elapsed=$((now-prev)) span=$((now-start))
            down=$(((rx-r1)*800/elapsed)) up=$(((tx-t1)*800/elapsed))
            ((down<=dpk)) || dpk=$down
            ((up<=upk)) || upk=$up
            LC_ALL=C awk -v ni="$iface" -v d="$down" -v u="$up" -v ad="$(((rx-r0)*800/span))" \
              -v au="$(((tx-t0)*800/span))" -v pd="$dpk" -v pu="$upk" \
              'BEGIN {printf "%.2f %.2f %.2f %.2f %.2f %.2f %s\n",d/1e6,u/1e6,ad/1e6,au/1e6,pd/1e6,pu/1e6,ni}' \
              > "$dir/.network" || break
            mv -fT "$dir/.network" "$dir/network" || break
        fi
        prev=$now r1=$rx t1=$tx
        sleep "$interval"
        interval=1
    done
}
speed_begin() {
    local iface parent=$BASHPID
    [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] || return 0
    iface=$(ip -o route show default 2>/dev/null | awk '/ dev / {for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);exit}}') || iface=''
    if [[ -z $iface ]]; then iface=$(awk -F: 'NR>2{gsub(/[[:space:]]/,"",$1);if($1!="lo"){print $1;exit}}' /proc/net/dev); fi
    [[ -n $iface ]] || return 0
    SPEED_IFACE=$iface
    SPEED_ROOT=$WORK
    speed_sample "$iface" "$SPEED_ROOT" "$parent" </dev/null 2>/dev/null &
    SPEED_PID=$!
}
speed_finish() {
    if [[ -n ${SPEED_PID:-} ]]; then
        kill "$SPEED_PID" 2>/dev/null || :
        wait "$SPEED_PID" 2>/dev/null || :
        SPEED_PID=''
    fi
}
# 每项数值与单位组成一个整体。为两行预留相同的宽度，多出的空格留在单位后面。
speed_lines() {
    local d='--' u='--' ad='--' au='--' pd='--' pu='--' down='↓' up='↑'
    local cols=${UI_COLS:-80} row1 row2 pad=12 fmt gap=2
    if [[ -s ${SPEED_ROOT:-/dev/null}/network ]]; then
        read -r d u ad au pd pu _ < "$SPEED_ROOT/network" || return 1
        SPEED_PENDING=0
    else
        SPEED_PENDING=1
    fi
    if [[ ${UI_COLOR_ON:-0} == 1 ]]; then
        down=$'\033[36m↓\033[0m'
        up=$'\033[36m↑\033[0m'
    fi
    local value
    for value in "$d" "$u" "$ad" "$au"; do
        if ((${#value}+6>pad)); then pad=$((${#value}+6)); fi
    done
    # 方向标签占 6 格，常规终端补足 14 格，与资源、系统和组件的起点一致。
    if ((cols>=68)); then gap=8; fi
    printf -v row1 '  %s 下载%*s当前 %-*s均值 %-*s峰值 %s Mbps' "$down" "$gap" '' "$pad" "$d Mbps" "$pad" "$ad Mbps" "$pd"
    printf -v row2 '  %s 上传%*s当前 %-*s均值 %-*s峰值 %s Mbps' "$up" "$gap" '' "$pad" "$u Mbps" "$pad" "$au Mbps" "$pu"
    ui_cells "$row1"
    if ((UI_WIDTH<cols)); then ui_cells "$row2"; fi
    if ((UI_WIDTH>=cols && cols>=68)); then
        # 千兆以上速率在 68 列窗口可能差一两格，优先保留完整指标、数值及单位。
        row1=${row1// Mbps/Mbps}
        row2=${row2// Mbps/Mbps}
        ui_cells "$row1"
        if ((UI_WIDTH<cols)); then ui_cells "$row2"; fi
    fi
    if ((UI_WIDTH>=cols)); then
        # 仅当完整单位排不下时，将共用单位提前标在方向旁。两行始终使用同一版式。
        local now=0 avg=0
        for value in "$d" "$u"; do
            if ((${#value}>=now)); then now=$((${#value}+1)); fi
        done
        for value in "$ad" "$au"; do
            if ((${#value}>=avg)); then avg=$((${#value}+1)); fi
        done
        # shellcheck disable=SC2059
        for fmt in '  %s %s (Mbps) 当前 %-*s均值 %-*s峰值 %s' \
                   '  %s %s Mbps  现 %-*s均 %-*s峰 %s' \
                   '  %s %s Mbps  现%-*s均%-*s峰%s' \
                   '%s%s Mbps 现%-*s均%-*s峰%s' \
                   '%s%sMbps 现%-*s均%-*s峰%s' \
                   '  %s%.0s Mbps  现 %-*s均 %-*s峰 %s' \
                   '%s%.0s Mbps 现%-*s均%-*s峰%s'; do
            printf -v row1 "$fmt" "$down" 下载 "$now" "$d" "$avg" "$ad" "$pd"
            printf -v row2 "$fmt" "$up" 上传 "$now" "$u" "$avg" "$au" "$pu"
            ui_cells "$row1"; if ((UI_WIDTH>=cols)); then continue; fi
            ui_cells "$row2"; if ((UI_WIDTH<cols)); then break; fi
        done
        if ((UI_WIDTH>=cols)) && [[ $d != -- ]]; then
            LC_ALL=C printf -v row1 '%s Mbps 现%.0f 均%.0f 峰%.0f' "$down" "$d" "$ad" "$pd"
            LC_ALL=C printf -v row2 '%s Mbps 现%.0f 均%.0f 峰%.0f' "$up" "$u" "$au" "$pu"
            ui_cells "$row1"
            if ((UI_WIDTH<cols)); then ui_cells "$row2"; fi
        fi
        # 极窄终端只显示当前值，避免一行折成两行覆盖下方菜单。
        if ((UI_WIDTH>=cols)); then
            row1="$down $d Mbps" row2="$up $u Mbps"
            if ((${#d}+7>cols || ${#u}+7>cols)); then row1=$down row2=$up; fi
        fi
    fi
    if [[ ${1:-} != upload ]]; then printf '\r\033[2K%s\n' "$row1"; fi
    printf '\r\033[2K%s\n' "$row2"
}
# 光标位于输入提示行。即使资源行或下载行已滚出屏幕，也更新仍可见的行。
speed_redraw() {
    local top=$1 download=$1
    if [[ $2 != monitor ]]; then download=$((download-1)); fi
    if ((top>=UI_ROWS)); then top=$((UI_ROWS-1)); fi
    ((top>=download-1)) || return 0
    printf '\0337\r\033[%dA' "$top"
    if ((top>download)); then printf '\033[2K'; resource_line; fi
    if ((top<download)); then speed_lines upload; else speed_lines; fi
    printf '\0338'
}
speed_input() {
    local UI_REFRESH='' REPLY prompt
    if [[ -n ${SPEED_PID:-} ]]; then
        if [[ $1 == monitor ]]; then UI_REFRESH=2; else UI_REFRESH=${3:-3}; fi
    fi
    if [[ $1 != monitor ]]; then ui_choice "$1" "${2:-}"; return; fi
    if [[ -z $UI_REFRESH ]]; then ui_feedback "实时网速需要交互终端"; return; fi
    while :; do
        ui_size
        ui_page "实时网速  ${SPEED_IFACE:-}"
        speed_lines
        prompt=$2
        ui_cells "$prompt"
        if ((UI_WIDTH>=UI_COLS)); then prompt='  Esc/q 退出'; fi
        if ((UI_COLS<13)); then prompt=q; fi
        printf '%s' "$prompt"
        while ui_wait_key monitor; do
            case $REPLY in
                resize) continue 2 ;;
                ''|esc|q|Q) break ;;
            esac
        done
        break
    done
    printf '\n'
}
speed_monitor() (
    local SPEED_PENDING=0
    trap 'printf "\n"; exit 0' INT
    speed_input monitor '  回车、Esc 或 q 结束实时监控 '
)
