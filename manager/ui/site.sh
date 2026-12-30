website_ui() {
    if light_installed; then ui_feedback '轻量模式未启用站点与证书。需要时请在 1 → 1 → 4 切换。'; return 0; fi
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '站点管理'
        ui_options 1 'Nginx 管理' 2 '查看或修改域名'
        ui_options 3 '证书信息' 4 'ACME 管理'
        ui_options 5 'Bark 管理' 0 '返回主菜单'
        ui_choice op
        case $op in
            1) ui_actions '站点管理 > Nginx 管理' website_nginx_action nginx \
                '查看服务状态' '校验配置' '平滑重载' '替换站点首页' ;;
            2) ui_run cert_action domain ;;
            3) ui_result -t '站点管理 > 证书信息' cert_action info ;;
            4) ui_actions '站点管理 > ACME 管理' site_acme_action acme \
                '复用或申请 EC-384 证书' '重试证书部署回调' '续期与证书诊断' ;;
            5) ui_run updates_bark_ui ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
website_nginx_action() {
    local version autostart=未启用
    case $1 in
        nginx-1)
            if ! command -v nginx >/dev/null; then ui_row 'Nginx' '未安装'; return 0; fi
            version=$(nginx_display_version) || version=''
            if service_autostart_enabled nginx; then autostart=已启用; fi
            ui_row 'Nginx' "$(service_badge nginx)" "$version"
            ui_row '开机启动' "$autostart" ;;
        nginx-2) lock_manager read; nginx_check; log 'Nginx 配置校验通过。' ;;
        nginx-3) service_action control-2 ;;
        nginx-4) web_menu ;;
        *) die '无效 Nginx 操作' ;;
    esac
}
updates_manual_ui() {
    local UI_FOCUS=''
    local op light agh
    while :; do
        light=0 agh=1
        if light_installed; then
            light=1
            if [[ ! -x $AGH_BIN || ! -f $AGH_UNIT || ! -s $AGH_CONF ]]; then agh=0; fi
        fi
        ui_page '系统维护 > 手动更新'
        ui_row '更新影响' '按需重启关联服务，可能短暂中断连接。'
        printf '\n'
        ui_options 1 'Xray 核心' 2 'GeoIP 和 GeoSite'
        ui_options 3 'Xray 和 Geo 合并更新'
        if ((agh)); then ui_options 4 'AdGuard Home'; fi
        if ((!light)); then ui_options 5 'Bark 后端' 6 'ACME 按需续期'; fi
        ui_options 7 '系统软件包与内核（按需重启整机）'
        ui_options 0 '返回上一级'
        ui_choice op
        case $op in
            [1-3]) if yesno '检查并应用所选更新？需要时会重启 Xray。' n; then ui_run service_action "update-$op"
                   else ui_feedback '已取消更新。'; fi ;;
            4) if ((!agh)); then ui_warn '无效选项'
               elif ((light)) && ! light_agh_check; then ui_warn '请先核对本机 DNS 配置。'
               else ui_run agh_action agh-3; fi ;;
            5) if ((!light)); then ui_run cert_action bark-5; else ui_warn '无效选项'; fi ;;
            6) if ((!light)); then ui_run cert_action acme-2; else ui_warn '无效选项'; fi ;;
            7) if yesno '升级系统软件包，可能重启整机并中断连接，继续？' n; then ui_run batch_run os menu
               else ui_feedback '已取消系统更新。'; fi ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
# 首页、--status 和 Bark 菜单共用同一份后端状态判定。只在采集时探测监听及版本。
bark_brief_collect() {
    local state ver=''
    state=$(bark_backend_state) || state=unknown
    case $state in
        missing|absent|unmanaged|unknown) ;;
        *)
            ver=$(bark_version 2>/dev/null) || ver=''
            if [[ $state == active ]] && ! bark_health brief "$ver" 2>/dev/null; then state=unhealthy; fi ;;
    esac
    OVERVIEW[bark_state]=${state:-unknown}
    OVERVIEW[bark_version]=$ver
}
bark_brief_render() {
    local text state=${OVERVIEW[bark_state]:-unknown} ver=${OVERVIEW[bark_version]:-}
    case $state in
        missing) text=$(ui_color 31 '● 后端缺失') ;;
        absent) text=$(ui_color 33 '○ 未安装') ;;
        unmanaged) text=$(ui_color 33 '○ 未受管') ;;
        unhealthy) text=$(ui_color 31 '● 运行异常') ;;
        *) text=$(service_state_badge "$state") ;;
    esac
    if [[ ${1:-} == component ]]; then ui_component Bark "$text" "$ver"
    else ui_row 'Bark 服务' "$text" "$ver"; fi
}
bark_backend_brief() {
    local -A OVERVIEW=()
    bark_brief_collect
    bark_brief_render "${1:-}"
}
updates_bark_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '站点管理 > Bark 管理'
        bark_backend_brief
        if managed_bark; then ui_row '受管反代' 'HTTPS 65432 → 127.0.0.1:8111'
        elif bark_site_removed; then ui_row '受管反代' '已移除，选择 2 可恢复'
        elif [[ -e $BARK_SITE || -L $BARK_SITE ]]; then ui_row '反代站点' '不受管，脚本不会覆盖'
        else ui_row '受管反代' '未配置'; fi
        printf '\n'
        ui_options 1 '反代配置（只读）' 2 '同步受管站点'
        ui_options 3 '后端状态（只读）' 4 '修复后端（缺失时安装）'
        ui_options 5 '启动后端' 6 '停止后端'
        ui_options 7 '重启后端' 8 '检查并更新 Bark'
        ui_options 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_result -t 'Bark > 反向代理配置' cert_action bark-1 ;;
            3) ui_result -t 'Bark > 后端状态' cert_action bark-3 ;;
            2|4) ui_run cert_action "bark-$op" ;;
            [5-7]) ui_run cert_action "bark-$((op+1))" ;;
            8) ui_run cert_action bark-5 ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}


schedule_prompt() (
    local at old before draft independent prompt='保存新的维护时间？'
    old=$(xm_schedule_time adopt) || old=''
    at=${old:-03:15}
    ask at '统一维护时间（北京时间 HH:MM）'
    [[ $at =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die '时间格式应为 HH:MM'
    daily_edit_load || return 1
    before=$(daily_json)
    draft=$(mktemp -d "$WORK/schedule.XXXXXXXX") || return 1
    trap 'rm -rf -- "$draft"' EXIT
    daily_plan "$draft" adopt || return 1
    # 正常改时间不多问。接管独立任务或修复缺失组件时，保留原勾选供用户调整。
    if ! daily_enabled || [[ -s $draft/before.independent ]] || ! daily_require_components >/dev/null 2>&1; then
        daily_pick_items || return 0
    fi
    if [[ $old == "$at" ]]; then
        if [[ $(daily_json) == "$before" ]] && daily_verify current >/dev/null 2>&1; then
            ui_feedback '维护时间未改变。'; return 0
        fi
        ui_row 每日维护 "$at（北京时间）" '计划需要修复或合并'
        prompt='保留当前时间并修复维护计划？'
    else
        ui_row 每日维护 "${old:-未设置} → $at（北京时间）"
    fi
    ui_row 启用项目 "$(daily_items)"
    if [[ $DAILY_OS == true ]]; then log '系统要求重启时，维护结束后会自动重启。'; fi
    if [[ -s $draft/before.independent ]]; then
        independent=$(<"$draft/before.independent")
        if [[ $independent == *acme* ]]; then
            if [[ $DAILY_ACME == true ]]; then ui_row '独立 ACME 任务' '改由统一计划检查续期'
            else ui_warn '将移除独立 ACME 任务，未启用自动续期检查。'; fi
        fi
        if [[ $independent == *os* ]]; then
            if [[ $DAILY_OS == true ]]; then ui_row '独立系统更新' '改由统一计划执行'
            else ui_warn '将移除独立系统更新任务，未启用自动系统更新。'; fi
        fi
        prompt='确认接管以上独立任务并保存统一计划？'
    fi
    yesno "$prompt" n || { ui_feedback "已取消，维护时间未改变。"; return 0; }
    ui_report
    lock_manager
    # 复读原开关时不能覆盖本次在内存中勾选的项目。
    (daily_edit_load && [[ $(xm_schedule_time adopt || :) == "$old" && $(daily_json) == "$before" ]]) ||
        die '原计划已被修改，请重新确认'
    daily_adopt "$at" "$draft"
)
require_v2() {
    if [[ ${1:-} == site ]] && light_installed; then die '轻量模式未启用站点。'; fi
    # 分项卸载可同时删除管理参数和分片，站点操作只使用保留站点的实际域名。
    if [[ ${1:-} == site ]] && xray_intentionally_absent; then
        DOMAIN=$(site_cert_domain) || die '无法确认保留站点的域名，请先核对 Nginx 与 ACME。'
        P_TLS=0
        return 0
    fi
    [[ -f $STATE_DIR/settings.json && -f $CONF/01_reality_vision_443.json ]] || die "未检测到完整的 V2 部署。全新安装请选 1 → 1，修复配置请选 1 → 6。"
    load_config
}
