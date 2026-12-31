# 保持向导只读，选择参数、组件和预览期间不持管理锁。
install_flow() {
    begin_edit
    if [[ -f $STATE_DIR/settings.json ]] && ! command -v jq >/dev/null; then install_preview_jq; fi
    load_config preflight
    if initial_pending; then stack_wizard; return; fi
    install_plan "${1:-custom}"
}



# 队列和缓冲分别读取，只有五项都一致时才标为某一档。
performance_read() {
    local key value
    for key in net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.core.netdev_max_backlog \
               net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do
        value=$(tuning_read "$key") || value=''
        printf '%s\n' "${value:-未知}"
    done
}
