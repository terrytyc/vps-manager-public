agh_admin_control() {
    case $1 in
        service-1) agh_action agh-4 ;;
        service-2) agh_action agh-6 ;;
        service-3) agh_action agh-5 ;;
        *) die '无效的 AdGuard Home 服务操作' ;;
    esac
}
agh_admin_show() {
    local op=$1 bin=$AGH_BIN label value target='' autostart=未启用 state
    if [[ ! -x $bin ]]; then
        ui_feedback 'AdGuard Home 未安装，请先在 1 → 1 安装。'
        return 0
    fi
    agh_config_safe || die 'AdGuard Home 配置缺失或路径异常'
    case $op in
        1)
            if service_autostart_enabled AdGuardHome; then autostart=已启用; fi
            state=$(service_display_state AdGuardHome)
            ui_row 'AdGuard Home' "$(service_badge AdGuardHome "$state")" "开机启动 $autostart"
            if [[ $state == active ]]; then
                if agh_runtime_check; then ui_row '进程用户' "$AGH_USER"
                else ui_warn '进程身份或路径与受管单元不符，请检查 --audit。'; fi
            fi
            agh_show_version "$bin"
            agh_admin_data summary | while IFS=$'\t' read -r label value; do ui_row "$label" "$value"; done
            printf '\n'
            agh_admin_data panel | while IFS=$'\t' read -r label value; do ui_row "$label" "$value"; done
            if [[ $state == paused ]]; then ui_row '恢复运行' '可通过 3 → 5 启动。'
            elif [[ $state != active ]]; then ui_warn '服务未运行，可通过 3 → 5 启动。'; fi
            log '请通过 HTTPS 或 SSH 隧道登录。可在 3 → 4 查看账号或重置密码。' ;;
        2)
            target=$(agh_admin_data domain) || return 1
            ask target '查询域名（A 记录，0 返回）'
            [[ $target != 0 ]] || return 0
            ui_title 'DNS 管理 > 解析检测'
            agh_lookup "${target%.}" | while IFS=$'\t' read -r label value; do ui_row "$label" "$value"; done || return 1
            ui_pause ;;
        3)
            lock_manager read
            agh_check_as_user ||
                die '配置校验失败，请检查配置格式、证书与监听地址'
            local users
            users=$(agh_cert_users) || return 1
            if [[ $users == @agh* ]]; then
                agh_cert_access_ready || die 'AdGuard Home 无法只读访问部署证书，请先修复权限。'
                agh_cert_name_ready "$users" || return 1
                ui_row '证书权限' "$AGH_USER 可只读访问"
            fi
            ui_row '配置校验' '通过'
            if light_installed; then
                light_agh_probe "$STATE_DIR/settings.json" || return 1
                ui_row '本机 DNS' '已应答'
            else
                target=$(agh_admin_data domain) || return 1
                local DOMAIN=$target
                agh_health || return 1
                ui_row '本机解析' "$target 正常"
            fi ;;
        *) die '无效的 DNS 操作' ;;
    esac
}
dns_admin_ui() {
    if light_installed && [[ ! -x $AGH_BIN ]]; then edit_dns; return; fi
    local UI_FOCUS=''
    local op
    while :; do
        ui_page 'DNS 管理'
        ui_options 1 '运行与配置摘要' 2 'DNS 解析检测'
        ui_options 3 '配置与健康检查' 4 'AdGuardHome 账号管理'
        ui_options 5 '服务控制' 6 'DNS 参数设置'
        ui_options 7 '过滤规则订阅' 0 '返回主菜单'
        ui_choice op
        case $op in
            1) ui_result -t 'DNS 管理 > 运行与配置摘要' agh_admin_show 1 ;;
            3) ui_result -t 'DNS 管理 > 配置与健康检查' agh_admin_show 3 ;;
            4) ui_run agh_accounts_ui ;;
            2) ui_run agh_admin_show "$op" ;;
            6) ui_run agh_settings_ui ;;
            7) ui_run agh_filter_ui ;;
            5) ui_actions 'DNS 管理 > 服务控制' agh_admin_control service '启动 AdGuard Home' '停止 AdGuard Home' '重启 AdGuard Home' ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
