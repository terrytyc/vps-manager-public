# 站点和系统维护菜单分派现有业务操作，锁、校验与确认由组件负责。
system_ui() {
    local UI_FOCUS=''
    local op light
    local -a log_options
    while :; do
        light=0
        if light_installed; then light=1; fi
        ui_page '系统维护'
        ui_options 1 '状态与诊断' 2 '手动更新'
        ui_options 3 '自动更新计划' 4 '性能调优'
        ui_options 5 '防火墙' 6 '日志管理'
        if ((!light)); then ui_options 7 '通知设置'; fi
        ui_options 8 '更新管理脚本（公开仓库）'
        ui_options 0 '返回主菜单'
        ui_choice op
        case $op in
            1) ui_result service_action diagnose ;;
            2) ui_run updates_manual_ui ;;
            3) ui_run daily_ui ;;
            4) ui_run performance_menu ;;
            5) firewall_ui ;;
            6) log_options=('Xray 服务日志' '维护汇总' '检查日志轮转' '应用与规则更新详情' '系统更新详情')
               if ((!light)); then log_options[0]='Xray / Nginx 服务日志'; log_options+=('ACME 证书详情'); fi
               ui_actions '系统维护 > 日志管理' service_action logs "${log_options[@]}" ;;
            7) if ((!light)); then ui_run notify_menu; else ui_warn '无效选项'; fi ;;
            8) ui_run script_update menu ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
firewall_ui() {
    local UI_FOCUS=''
    local op status action
    while :; do
        ui_page '系统维护 > 防火墙'
        # 同步操作只会启用 UFW，不提供停用开关。每次返回都按最新状态展示。
        if ! command -v ufw >/dev/null; then action='未安装 → 安装、启用并同步规则'
        elif ! status=$(LC_ALL=C ufw status 2>/dev/null); then action='状态未知，启用并同步规则'
        else
            case $status in
                'Status: active'*) action='已开启，同步受管规则' ;;
                'Status: inactive'*) action='关闭 → 开启并同步规则' ;;
                *) action='状态未知，启用并同步规则' ;;
            esac
        fi
        ui_options 1 '查看 UFW' 2 "$action" 3 '核对端口' 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_result -t '系统维护 > 防火墙 > 查看 UFW' stack_manage fw-1 ;;
            2) ui_run stack_manage fw-2 ;;
            3) ui_result -t '系统维护 > 防火墙 > 核对端口' stack_manage fw-3 ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
