daily_summary() {
    local t=${1:-} rc=0
    # 安装自检已核过计划与组件，传入实际下次时间；空值表示未启用。
    if (($# == 0)) || [[ -n $t ]]; then daily_edit_load || return 1; fi
    if (($# == 0)); then t=$(daily_checked_time) || rc=$?; fi
    if ((rc==2)); then log '每日计划待核对，请在 5 → 3 → 2 检查计划。'
    elif [[ -n $t ]]; then
        log "下次维护北京时间 $t  $(daily_items)"
        if [[ $DAILY_OS == true ]]; then log '系统要求重启时，统一在维护结束后重启。'; fi
    else log '每日维护未启用'; fi
}
# 选项、确认和实际切换共用同一组名称与开关。
daily_switch_info() {
    local item_title item_key
    case $1 in
        3) item_title='系统更新及按需重启' item_key=DAILY_OS ;;
        4) item_title='AdGuard Home' item_key=DAILY_AGH ;;
        5) item_title='Xray 核心' item_key=DAILY_XRAY ;;
        6) item_title='GeoIP 和 GeoSite' item_key=DAILY_GEO ;;
        7) item_title='ACME 续期检查' item_key=DAILY_ACME ;;
        8) item_title='Bark' item_key=DAILY_BARK ;;
        *) return 1 ;;
    esac
    printf -v "$2" '%s' "$item_title"
    printf -v "$3" '%s' "$item_key"
}
# 从原开关开始编辑，尚未安装的已选项目也能取消。只有统一时间页可以显式接管独立任务。
daily_pick_items() {
    local UI_FOCUS='' op number key label mark last=8
    local -a UI_ITEMS=([0]=取消并返回 [9]=预览并确认)
    if light_installed; then last=6; fi
    while :; do
        for ((number=3;number<=last;number++)); do
            daily_switch_info "$number" label key
            mark=0
            if [[ ${!key} == true ]]; then
                mark=1
                if ! daily_require_installed "$key" >/dev/null 2>&1; then label+='（组件缺失）'; fi
            fi
            UI_ITEMS[number]="$(ui_mark "$mark") $label"
        done
        ui_multi op '自动更新计划 > 选择维护项目' '  勾选需要启用的项目，确认前不更改计划。'
        case $op in
            [3-8])
                ((op<=last)) || continue
                daily_switch_info "$op" label key
                if [[ ${!key} == true ]]; then printf -v "$key" false
                elif daily_require_installed "$key"; then printf -v "$key" true
                else ui_pause; fi ;;
            9) if ! daily_enabled; then ui_feedback '请至少勾选一项维护项目。'
               elif daily_require_components; then return 0
               else ui_pause; fi ;;
            0) return 1 ;;
        esac
    done
}
daily_toggle() {
    local switch_label key at previous before old new remaining mode='' next
    daily_edit_load || return 1
    daily_switch_info "$1" switch_label key || return 1
    previous=$(xm_schedule_time) || previous=''
    at=${previous:-03:15}
    before=$(daily_json)
    old=${!key}
    if [[ $old == true ]]; then new=false; else new=true; fi
    if [[ $new == true && ( $key == DAILY_ACME || $key == DAILY_BARK ) ]] &&
        light_installed; then
        ui_feedback '轻量模式不支持此维护项目。'; return 0
    fi
    if [[ $new == true ]]; then daily_require_installed "$key" || return 1; fi
    printf -v "$key" '%s' "$new"
    remaining=$(daily_items)
    printf -v "$key" '%s' "$old"
    if [[ -n $remaining ]] && daily_enabled; then
        next=$(daily_checked_time) || { log '无法确认原维护时间，请先在 5 → 3 → 2 核对。'; return 1; }
        mode=items
    elif [[ -n $remaining ]]; then
        daily_verify show || { daily_off_warning; return 1; }
    fi
    if [[ -z $remaining ]]; then
        log '  将移除每日计划，后续不再自动维护或推送结果。'
    elif [[ -z $previous ]]; then
        log "  每日时间  未设置 → $at（北京时间）"
        log "  从下次维护起执行  $remaining"
    else
        log "  保留原计划时间，下次维护北京时间 $next。"
    fi
    if [[ $key == DAILY_ACME && $new == false ]]; then log '  关闭后须手动检查证书续期。'; fi
    if [[ $key == DAILY_OS && $new == true ]] ||
       [[ -z $previous && $key != DAILY_OS && $DAILY_OS == true ]]; then
        log '  系统要求重启时，在维护结束后重启整机。'
    fi
    if [[ $new == true ]]; then
        case $key in
            DAILY_BARK) log '  只在发现新版时更新，按需重启正在运行的 Bark。' ;;
            DAILY_AGH) log '  更新时 DNS 解析可能短暂中断。' ;;
            DAILY_XRAY) log '  核心有更新时按需重启 Xray。' ;;
            DAILY_GEO) log '  即使未引用也会更新，仅已引用的规则变化时需重启 Xray。' ;;
            DAILY_ACME) log '  进入续期窗口后才续签，换证后按需刷新关联服务。' ;;
        esac
    fi
    if ! ui_toggle_confirm "$switch_label" "$old"; then ui_feedback '已取消，维护计划未修改。'; return 0; fi
    ui_report
    lock_manager
    daily_edit_load || return 1
    [[ $before == "$(daily_json)" && $previous == "$(xm_schedule_time || :)" ]] || die '计划已变化，请重新选择'
    if [[ $new == true ]]; then daily_require_installed "$key" || return 1; fi
    printf -v "$key" '%s' "$new"
    daily_commit "$at" "$mode" || return 1
    log '维护计划已保存。'
}
daily_off_warning() {
    ui_warn '每日维护待核对。项目均已关闭，请在 5 → 3 → 2 选择项目并确认接管。仅需清理残留任务时，核对后可执行 bash /root/config_xray.sh --schedule 03:15 none。'
}
daily_ui() {
    local UI_FOCUS=''
    local op='' t switch_label key editable light
    while :; do
        ui_page '系统维护 > 自动更新计划'
        light=0
        if light_installed; then light=1; fi
        editable=1
        if ! daily_edit_load; then
            editable=0
            ui_row '每日维护' '设置异常' '可查看历史和巡检，暂不能修改'
        elif t=$(daily_checked_time); then ui_row '每日时间' "$t" '北京时间'
        elif [[ $? == 2 ]]; then
            if daily_enabled; then ui_row '每日时间' '待核对' '选择 1 查看原因，选择 2 修复'
            else daily_off_warning; fi
        elif ! daily_enabled; then ui_row '每日时间' '重新启用时默认北京时间 03:15'
        else log '  统一计划未设置或需要合并，以下为预选项目，选择 2 保存时间'; fi
        printf '\n'
        ui_options 1 '最近结果和详细计划'
        if ((editable)); then
            ui_options 2 '设置统一维护时间'
            if ((light)) && [[ $DAILY_ACME == true || $DAILY_BARK == true ]]; then
                ui_warn '计划含轻量模式不支持的项目。请用 --schedule HH:MM all 或指定项目修复。'
            fi
            for op in 3 4 5 6 7 8; do
                if ((light)); then
                    if ((op>=7)); then continue; fi
                    if ((op==4)) && [[ $DAILY_AGH == false && ! -x $AGH_BIN ]]; then continue; fi
                fi
                daily_switch_info "$op" switch_label key
                ui_options "$op" "$(ui_toggle "$switch_label" "${!key}")"
            done
        fi
        ui_options 9 '仅运行健康巡检（不更新、不推送）'
        ui_options 0 '返回上一级'
        ui_choice op
        if ((!editable)) && [[ $op == [2-8] ]]; then ui_warn '维护设置异常，暂不能修改'; continue; fi
        case $op in
            1) ui_result -t '系统维护 > 维护计划与执行情况' job_status ;;
            2) ui_run schedule_prompt ;;
            [3-8]) ui_run daily_toggle "$op" ;;
            9) ui_result patrol_cli ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
