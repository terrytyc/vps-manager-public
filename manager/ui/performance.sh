performance_overview() {
    local cc qdisc mem cores cap='—' depth='—' goal='—' current nr max
    local -a live=()
    mapfile -t live < <(performance_read)
    cc=$(tuning_read net.ipv4.tcp_congestion_control) || cc=''
    qdisc=$(tuning_read net.core.default_qdisc) || qdisc=''
    nr=$(tuning_read fs.nr_open) || nr=''
    max=$(tuning_read fs.file-max) || max=''
    [[ $cc != bbr ]] || cc=BBR
    current=$(tuning_match "${live[@]}")
    if read -r mem cores < <(tuning_capacity "$(tuning_root)"); then
        read -r cap depth < <(tuning_profile "$mem" "$cores")
        goal=$(tuning_grade "$depth" "$((cap*1048576))")
        [[ $goal != 自定义 ]] || goal='按配额'
        cap="$cap MiB"
        printf '  %s MiB / %s 核\n' "$mem" "$cores"
    fi
    ui_table 3 '网络参数' '当前' '本机建议' \
        '调优档位' "$current" "$goal" \
        '拥塞控制 / 排队' "${cc:-未知} / ${qdisc:-未知}" 'BBR / fq' \
        '全连接队列上限' "${live[0]} 个" "$depth 个" \
        '半连接队列上限' "${live[1]} 个" "$depth 个" \
        '收包积压上限' "${live[2]} 包" "$depth 包" \
        'TCP 接收上限' "$(tuning_mib "${live[3]}")" "$cap" \
        'TCP 发送上限' "$(tuning_mib "${live[4]}")" "$cap"
    printf '\n'
    ui_table 3 '文件描述符限制' '当前' '参考下限' \
        'fs.nr_open' "${nr:-未知}" '1048576' 'fs.file-max' "${max:-未知}" '1000000'
    printf '\n'
}

performance_presets() {
    local UI_FOCUS=''
    local i cap depth mem cores suggested='' current mark choice
    local -a live=() rows=()
    mapfile -t live < <(performance_read)
    current=$(tuning_match "${live[@]}")
    if read -r mem cores < <(tuning_capacity "$(tuning_root)"); then
        suggested=$(tuning_profile "$mem" "$cores")
    fi
    ui_page '性能调优 > 选择档位'
    for i in 1 2 3 4 5; do
        read -r cap depth < <(tuning_values "$i")
        mark=''
        if [[ $current == "$i 档" ]]; then mark='当前'; fi
        if [[ $suggested == "$cap $depth" ]]; then mark="${mark:+$mark · }建议"; fi
        rows+=("$i" "$depth" "$cap MiB" "$mark")
    done
    if [[ $current != *档 ]]; then ui_row '当前值' "$current"; fi
    if [[ $suggested == '16 16384' ]]; then ui_row '单核建议' '先选 3 档，再手动将 TCP 上限设为 16 MiB'; fi
    printf '\n  只调队列与 TCP 上限，保留拥塞控制、排队规则和文件描述符限制。\n'
    while :; do
        for ((i=0;i<${#rows[@]};i+=4)); do
            ui_options "${rows[i]}" "队列 $(ui_pad "${rows[i+1]}" 8)TCP 收发各 $(ui_pad "${rows[i+2]}" 8)${rows[i+3]}"
        done
        ui_options 0 '返回上一级'
        ui_choice choice
        case $choice in
            0) return 0 ;;
            [1-5]) tuning_preset "$choice"; return ;;
            *) ui_warn '请选择 1–5 档，或输入 0 返回' ;;
        esac
    done
}

performance_details() {
    tuning_audit details || :
}

performance_menu() {
    local UI_FOCUS=''
    local op=0
    while :; do
        ui_page '系统维护 > 性能调优'
        performance_overview
        ui_options 1 '一键自动调优' 2 '查看详细参数与建议值'
        ui_options 3 '手动设置 TCP 缓冲' 4 '恢复原始 TCP 缓冲'
        ui_options 5 '检查并整理主机配置' 6 '选择队列与 TCP 档位'
        ui_options 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_run tuning_prompt ;;
            2) ui_result -t '性能调优 > 当前值与建议值' performance_details ;;
            3) ui_run tuning_manual_tcp set ;;
            4) ui_run tuning_manual_tcp restore ;;
            5) ui_run host_align ;;
            6) ui_run performance_presets ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
