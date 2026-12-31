components_install_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '组件安装与卸载 > 安装与重装'
        ui_options 1 '一键部署整机应用' 2 '自定义安装参数'
        ui_options 3 '选择组件与覆盖范围' 4 '切换部署模式' 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_run stack_wizard ;;
            2) ui_run install_flow custom ;;
            3) ui_run install_flow components ;;
            4) ui_run mode_switch ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

# 编号和动作只由调用方传入。用户输入先按十进制编号校验，避免把表达式当数组下标。
components_picker() {
    local title=$1 action=$2 handler=$3 hint=$4 op i count total toggle submit
    shift 4
    local UI_FOCUS=''
    local -a picked=(0) UI_ITEMS=([0]=返回上一级) names=('' "$@")
    total=$#
    toggle=$((total+1))
    submit=$((total+2))
    local UI_KEY_WIDTH=${#submit}
    for ((i=1; i<=total; i++)); do picked[i]=0; done
    while :; do
        count=0
        for ((i=1; i<=total; i++)); do
            UI_ITEMS[i]="$(ui_mark "${picked[i]}") ${names[i]}"
            count=$((count+picked[i]))
        done
        UI_ITEMS[toggle]='全选'
        if ((count==total)); then UI_ITEMS[toggle]='取消全选'; fi
        UI_ITEMS[submit]="预览并确认$action（已选 $count/$total）"
        ui_multi op "组件安装与卸载 > $title" "${hint:+  $hint}" "$toggle"
        case $op in
            0) return 0 ;;
            "$toggle") for ((i=1; i<=total; i++)); do picked[i]=$((count!=total)); done ;;
            "$submit")
                if ((!count)); then ui_feedback '请先勾选组件'; continue; fi
                ui_run "$handler" "${picked[@]:1}"
                return 0 ;;
            [1-9]|1[0-9])
                if ((op<=total)); then picked[op]=$((1-picked[op]))
                else ui_warn '无效选项'; fi ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

light_remove_core() { uninstall_menu "$@" 0 0 0 0 0 0; }
light_remove_apps() { stack_uninstall_apps "$1" 0 "$2" 0; }
components_select_remove() {
    if light_installed; then
        components_picker '卸载 > 轻量代理' '卸载' light_remove_core '保留网站、证书及其他服务。' \
            'Xray 服务和程序' 'Xray 配置' 'Geo 数据库' 'Xray 和 Geo 定时维护' '管理参数'
        return
    fi
    components_picker '卸载 > 代理与站点' '卸载' uninstall_menu \
        '删除部署证书和私钥时保留 ACME 归档。' \
        'Xray 服务和程序' 'Xray 配置' 'Geo 数据库' 'Xray 和 Geo 定时维护' \
        '管理参数' '受管代理站点' '默认网页' 'Nginx 软件包' \
        'acme.sh 和续期任务' '部署证书及私钥' 'Bark 反代站点'
}
components_select_remove_apps() {
    if light_installed; then
        components_picker '卸载 > 附加组件及任务' '卸载' light_remove_apps '保留应用数据及备份。' \
            'AdGuard Home' '系统和 AGH 定时维护'
        return
    fi
    components_picker '卸载 > 附加组件及任务' '卸载' stack_uninstall_apps \
        '保留应用数据、证书及备份。' \
        'AdGuard Home' 'Bark 程序及服务' '系统、AGH 和 Bark 定时维护' '关闭定时通知（保留共用令牌）'
}

components_uninstall_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '组件安装与卸载 > 卸载'
        ui_options 1 '自选代理与站点组件' 2 '自选附加组件及任务'
        ui_options 3 '全部卸载受管组件' 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_run components_select_remove ;;
            2) ui_run components_select_remove_apps ;;
            3) ui_run uninstall_menu all ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

install_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page '组件安装与卸载'
        ui_options 1 '安装与重装' 2 '组件状态与路径'
        ui_options 3 '卸载' 4 '组件自检'
        ui_options 5 '预览并校验配置' 6 '按已保存参数修复'
        ui_options 0 '返回主菜单'
        ui_choice op
        case $op in
            1) ui_run components_install_ui ;;
            2) ui_result component_paths_ui ;;
            3) ui_run components_uninstall_ui ;;
            4) ui_result service_action audit ;;
            5) ui_result -t '组件安装与卸载 > 配置预览' preview_config ;;
            6) ui_run repair_config ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}


# 同一份内存草稿用于自定义安装、覆盖重装和恢复默认。选择期间不安装系统软件。
install_preview_jq() {
    command -v jq >/dev/null && return 0
    local tmp_jq=$WORK/preview-jq pkg
    ui_warn '读取已有参数或编辑 DNS 需要 jq。临时工具仅存放在本次向导目录。'
    yesno '临时下载 jq 供本次预览使用？' n || die '已退出，没有安装软件包'
    mkdir -p "$tmp_jq"
    (
        cd "$tmp_jq"
        run_checked '下载预览工具' apt-get download jq libjq1 libonig5
        for pkg in ./*.deb; do dpkg-deb -x "$pkg" .; done
        local lib
        lib=$(find "$tmp_jq/usr/lib" -name libjq.so.1 -printf '%h' -quit)
        [[ -n $lib ]] || die '临时 jq 未就绪'
        printf '#!/bin/bash\nLD_LIBRARY_PATH=%q exec %q "$@"\n' "$lib" "$tmp_jq/usr/bin/jq" > "$tmp_jq/jq"
        chmod 0700 "$tmp_jq/jq"
        "$tmp_jq/jq" -n 'true' >/dev/null
    )
    export PATH="$tmp_jq:$PATH"
}
# 预览用的 jq 在向导退出时会随工作目录一起删除，不能参与正式依赖检测。
install_end_preview() {
    if [[ $PATH == "$WORK/preview-jq:"* ]]; then
        PATH=${PATH#"$WORK/preview-jq:"}
        hash -r
    fi
}
install_read_components() {
    local revision='' model=none
    local -a found=(0 0 0 0 0 0)
    if [[ -x $XRAY ]]; then found[1]=1; fi
    if command -v nginx >/dev/null; then found[2]=1; fi
    if [[ -x $ACME ]]; then found[3]=1; fi
    if [[ -x $AGH_BIN ]]; then found[4]=1; fi
    if bark_exists; then
        found[5]=1
        if bark_managed; then
            model=managed
            revision=$(bark_revision) || die '无法核对 Bark 服务和程序，未修改组件'
            [[ -n $revision ]] || die '未读到 Bark 状态，未修改组件'
        else model=external; fi
    fi
    printf '%s %s %s\n' "${found[*]}" "$model" "${revision:--}"
}
# 在预览和取得管理锁后各检查一次。新机可能尚未安装 ss，程序安装前仍会再次检查监听。
install_bark_ready() {
    local listeners
    bark_guard_install || { ui_warn 'Bark 同名程序、服务或路径异常，无法安装。'; return 1; }
    if [[ -e $BARK_DATA ]] && ! bark_data_layout guard; then
        ui_warn 'Bark 数据目录或注册库权限异常，保留现有数据。'; return 1
    fi
    if command -v ss >/dev/null; then
        listeners=$(ss -H -lnt 'sport = :8111') || { ui_warn '无法核对 Bark 监听端口。'; return 1; }
        if awk '$4 ~ /:8111$/ {used=1} END{exit !used}' <<<"$listeners"; then
            ui_warn '本机 8111 端口已被其他程序使用，未安装 Bark。'; return 1
        fi
    fi
}
# 切换来源只替换本次草稿。取消或校验失败时可继续使用原草稿。
install_profile() {
    local UI_FOCUS='' op file field n policy
    local -a names=("${FIELDS[@]}" DNS_JSON LAST_P_VIS LAST_P_REAL LAST_P_TLS MODE SERVER_IP LIGHT_AGH
                    TLS_WAS_DISABLED INITIAL_READY INITIAL_TARGET_FILE INSTALL_AGH_HASH INSTALL_AGH_PASSWORD
                    INSTALL_BARK_TOKEN INSTALL_BARK_ENABLED "${INITIAL_SECTIONS[@]}") saved=()
    for field in "${names[@]}"; do saved+=("${!field-}"); done
    while :; do
        ui_page '安装与重装 > 配置来源'
        if is_light; then ui_row '轻量模式' '客户端连接公网 IP，另需授权的 REALITY 目标'
        else ui_row '域名' '请使用已指向本机的真实域名'; fi
        if ((has_saved)); then
            ui_row '已有部署' '更换来源会替换代理草稿，保留现有账号、通知和维护计划'
        fi
        ui_options 1 '读取配置文件（JSON）' 2 '随机生成身份与密钥'
        ui_options 3 '手工输入配置'
        if ((has_saved || INITIAL_READY)); then ui_options 4 '编辑当前草稿（含 DNS）'; fi
        if ((has_saved)); then ui_options 5 '保留当前配置'
        elif ((INITIAL_READY)) && [[ -n ${retained_policy:-} ]]; then ui_options 5 "放弃草稿，$retained_policy"; fi
        ui_options 0 '返回，不改变草稿'
        ui_choice op
        case $op in
            1)
                file=$INITIAL_FILE
                ask file '初装配置文件路径'
                if initial_read "$file" "$MODE"; then
                    # 已部署时允许明确更换代理草稿，初装专用的系统配置不参与后续补装。
                    if ((has_saved)); then
                        initial_reset_sections
                        INSTALL_AGH_HASH='' INSTALL_AGH_PASSWORD='' INSTALL_BARK_TOKEN=''
                    fi
                    config_policy=读取配置文件
                    return 0
                fi ;;
            2|3)
                defaults "$MODE"
                if is_light; then
                    light_ip_ui
                    if [[ -n $SERVER_IP ]]; then light_target_ui; fi
                else ask DOMAIN '站点与客户端域名（回车取消）'; fi
                if [[ -n $DOMAIN ]]; then
                    policy=随机生成
                    if [[ $op == 3 ]]; then policy=手工输入; fi
                    if (validate_domain) && { [[ $op == 2 ]] || initial_manual; } &&
                       initial_random && (validate_settings fields); then
                        INITIAL_READY=1 config_policy=$policy
                        return 0
                    fi
                fi ;;
            4) if ((has_saved || INITIAL_READY)); then install_editor; return 0; fi; continue ;;
            5)
                if ((has_saved)); then defaults; load_config; config_policy=保留当前配置; return 0; fi
                if ((INITIAL_READY)) && [[ -n ${retained_policy:-} ]]; then
                    defaults
                    config_policy=$retained_policy
                    return 0
                fi
                continue ;;
            0) return 0 ;;
            *) ui_warn '无效选项'; continue ;;
        esac
        n=0
        for field in "${names[@]}"; do printf -v "$field" '%s' "${saved[n]}"; n=$((n+1)); done
        ui_pause
    done
}
install_editor() {
    if is_light; then light_editor; return; fi
    local UI_FOCUS=''
    local op field n=0 old_policy=$config_policy
    local -a names=("${FIELDS[@]}" DNS_JSON LAST_P_VIS LAST_P_REAL LAST_P_TLS) editor_values=()
    for field in "${names[@]}"; do editor_values+=("${!field-}"); done
    while :; do
        ui_page '安装与重装 > 自定义参数'
        ui_row '编辑方式' '输入时回车保留所示值'
        ui_row 参数来源 "$config_policy"
        printf '\n'
        ui_options 1 "域名      $DOMAIN" 2 '身份      ID、ShortID、REALITY 私钥（隐藏）'
        ui_options 3 "独立端口  $(ui_ports)"
        ui_options 4 "请求路径  REALITY $REAL_PATH  TLS $TLS_PATH"
        ui_options 5 "DNS 分流  $DOMAIN_STRATEGY  通用 DNS、规则与回退"
        ui_options s '保留草稿，选择组件和覆盖范围' 0 '放弃本页编辑'
        ui_choice op
        case $op in
            1) ask DOMAIN '站点与客户端域名' ;;
            2) ask_identity ;;
            3) ask_ports ;;
            4) ask_paths ;;
            5) install_preview_jq; dns_menu install ;;
            s|S)
                if ! (validate_settings fields); then ui_pause; continue; fi
                config_policy=自定义参数
                return 0 ;;
            0)
                for field in "${names[@]}"; do printf -v "$field" '%s' "${editor_values[n]}"; n=$((n+1)); done
                config_policy=$old_policy
                return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
install_cover_ui() {
    local i op count UI_FOCUS=''
    local -a eligible=(0 0 0 0 0 0) UI_ITEMS=([0]=返回组件清单 [6]=覆盖所有可选组件 [7]=全部保留原程序)
    # 单选和全选共用可覆盖范围。仅保留后端时，系统上的 Nginx 未必有受管站点。
    for i in {1..5}; do
        ((available[i] && plan_want[i])) || continue
        if ((retained_apps && i<=3)); then continue; fi
        if ((retained_apps && i==4)) && ! component_agh_managed >/dev/null 2>&1; then continue; fi
        if [[ $i == 5 && $ownership == external ]]; then continue; fi
        eligible[i]=1
    done
    while :; do
        count=0
        for i in {1..5}; do
            if ((eligible[i])); then
                UI_ITEMS[i]="$(ui_mark "${replace[i]}") ${programs[i]}"
                count=$((count+1))
            fi
        done
        if ((!count)); then ui_feedback '没有需要覆盖的已有组件。'; return 0; fi
        ui_multi op '安装与重装 > 覆盖范围' '  勾选后覆盖安装，未勾选则保留原程序。' '6 7'
        case $op in
            [1-5]) if ((eligible[op])); then
                       replace[op]=$((1-replace[op]))
                   else ui_feedback '该组件不在覆盖范围'; fi ;;
            6|7) for i in {1..5}; do replace[i]=$((op==6 && eligible[i])); done ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
install_options_ui() {
    local op UI_FOCUS='' info
    local -a UI_ITEMS=([0]=返回组件清单)
    if ((has_jobs)); then info='  保留已有维护计划，卸载时关闭对应任务。'
    elif [[ -n ${INITIAL_MAINTENANCE:-} ]]; then info='  勾选后按初装文件设置时间和项目，取消则关闭每日维护。'
    else info='  新建计划默认北京时间 03:15，系统更新后按需重启。'; fi
    while :; do
        UI_ITEMS[1]="$(ui_mark "$with_fw") 启用并同步 UFW（先放行 SSH）"
        if ((!has_jobs)); then UI_ITEMS[2]="$(ui_mark "$with_jobs") 新建每日维护计划"; fi
        UI_ITEMS[3]="$(ui_mark "$with_tuning") 自动调优 BBR、TCP 缓冲和文件上限"
        if ((!has_jobs)) && [[ -n ${INITIAL_MAINTENANCE:-} ]]; then UI_ITEMS[2]="$(ui_mark "$with_jobs") 按初装文件设置每日维护"; fi
        if [[ -n ${INITIAL_TUNING:-} ]]; then UI_ITEMS[3]="$(ui_mark "$with_tuning") 按初装文件设置网络调优"; fi
        ui_multi op '安装与重装 > 系统选项' "$info"
        case $op in
            1) with_fw=$((1-with_fw)) ;;
            2) if ((!has_jobs)); then with_jobs=$((1-with_jobs)); else ui_feedback '已有计划，请在 5 → 3 调整'; fi ;;
            3) with_tuning=$((1-with_tuning)) ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

install_plan() {
    local entrance=$1 config_policy=未选择 resume_bark=0 has_saved=0 has_jobs=0 with_jobs=0 with_tuning=0 with_fw=0
    local i op mark planned have disposition ownership observed status finished=0 retained_policy='' retained_apps=0 UI_FOCUS=''
    local -a UI_ITEMS=([0]=取消并返回 [9]=预览并确认)
    local -a programs=('' Xray Nginx acme.sh 'AdGuard Home' Bark) available=() plan_want=() replace=(0 0 0 0 0 0)
    if [[ -s $STATE_DIR/settings.json ]]; then
        config_policy=保留当前配置 has_saved=1
    else defaults; fi
    # 旧版卸载后可能没有 xray.removed。无站点时按实际受管程序判断。
    if ((!has_saved)) && [[ ! -e $UNIT && ! -L $UNIT && ! -e $XRAY && ! -L $XRAY ]]; then
        if ! light_paths_clear; then
            if xray_intentionally_absent; then retained_policy=保留现有站点; fi
        elif [[ $entrance == components ]] && managed_backend_present; then
            retained_policy=保留现有组件 retained_apps=1
        fi
    fi
    if ((!has_saved)) && [[ -z $retained_policy ]]; then
        choose_mode || return 0
        if is_light; then
            install_profile
            if ((!INITIAL_READY)); then return 0; fi
        fi
    fi
    if is_light; then
        light_plan "$entrance"
        return
    fi
    observed=$(install_read_components)
    read -r _ 'available[1]' 'available[2]' 'available[3]' 'available[4]' 'available[5]' ownership _ <<<"$observed"
    if stack_plan_exists; then has_jobs=1; fi
    for i in {1..5}; do plan_want[i]=${available[i]}; done
    if [[ ${INITIAL_PLAN:-} == selected ]]; then
        # 程序已下载不代表配置、服务也已就绪。只复核上次明确新增的组件，不推断卸载项。
        local want_acme resume_agh
        read -r want_acme resume_agh resume_bark with_fw with_jobs with_tuning <<<"$INITIAL_CHOICES"
        plan_want[1]=1 plan_want[2]=1
        if ((want_acme)); then plan_want[3]=1; fi
        if ((resume_agh)); then plan_want[4]=1 available[4]=0; fi
        if ((resume_bark)); then
            [[ $ownership != external ]] || die 'Bark 未完成安装或归属不明，请核对程序和服务后续装。'
            plan_want[5]=1
        fi
        config_policy=继续上次初装 has_saved=0
        install_review
        return
    fi
    if [[ -n $retained_policy && $entrance == components ]]; then
        config_policy=$retained_policy
    elif ((!has_saved)); then
        plan_want[1]=1 plan_want[2]=1 plan_want[3]=1 plan_want[4]=1 plan_want[5]=1
        with_fw=1 with_tuning=1 with_jobs=$((1-has_jobs))
    fi
    if [[ $config_policy == 未选择 ]]; then
        install_profile
        if ((!INITIAL_READY)); then return 0; fi
    fi
    if [[ $entrance == custom ]]; then
        install_editor
        if [[ $config_policy != 自定义参数 ]]; then return 0; fi
    fi
    while :; do
        for i in {1..5}; do
            mark=$(ui_mark "${plan_want[i]}"); have=未安装; disposition=跳过
            if ((plan_want[i])); then disposition=安装; fi
            if ((available[i])); then
                have=已安装
                if ((!plan_want[i])); then disposition=卸载
                elif ((replace[i])); then disposition=覆盖重装
                else disposition=保留; fi
            fi
            if ((i==5)) && [[ $ownership == external ]]; then have='非受管'; mark='[-]'; fi
            UI_ITEMS[i]="$mark $(ui_pad "${programs[i]}" 14)$have → $disposition"
        done
        planned=''
        for i in {1..5}; do if ((replace[i])); then planned+="、${programs[i]}"; fi; done
        status=''
        if ((with_fw)); then status+='、UFW'; fi
        if ((with_jobs)); then
            if [[ -n ${INITIAL_MAINTENANCE:-} ]]; then status+='、维护按文件'; else status+='、新建计划'; fi
        fi
        if ((with_tuning)); then
            if [[ -n ${INITIAL_TUNING:-} ]]; then status+='、调优按文件'; else status+='、自动调优'; fi
        fi
        if [[ -n $planned ]]; then planned=${planned:1}; else planned=不覆盖; fi
        if [[ -n $status ]]; then status=${status:1}; else status=保留现有设置; fi
        UI_ITEMS[6]="覆盖范围  $planned"
        UI_ITEMS[7]="配置方式  $config_policy"
        UI_ITEMS[8]="系统选项  $status"
        ui_multi op '安装与重装 > 组件清单' '  勾选表示保留或安装，取消已安装的组件将列入卸载。'
        case $op in
            [1-5])
                if [[ $op == 5 && $ownership == external ]]; then ui_feedback '该 Bark 服务不受脚本管理，保持原状。'; continue; fi
                plan_want[op]=$((1-plan_want[op])); replace[op]=0 ;;
            6) install_cover_ui ;;
            7) install_profile ;;
            8) install_options_ui ;;
            9)
                install_review
                if ((finished)); then return 0; fi ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
# 此预览只读取线上状态。卸载和覆盖预检与实际执行共用检查逻辑。
install_review() {
    local i confirmation='' setup=0 change=0 any_remove=0 any_replace=0 any_add=0 include_site=0
    local defer=0 new_acme=0 remove_site=0 bark_proxy=0 STAGE='' QUIET_REALITY=1
    local -a add=(0) drop=(0) remove_args=()
    finished=0
    ui_page '安装与重装 > 变更预览'
    if [[ $(config_revision) != "$EDIT_REVISION" || $(install_read_components) != "$observed" ]]; then die '组件或配置已变化，请重新进入安装向导'; fi
    for i in {1..5}; do
        add[i]=$((plan_want[i] && !available[i]))
        drop[i]=$((available[i] && !plan_want[i]))
        if ((add[i])); then any_add=1; ui_row '安装' "${programs[i]}"; fi
        if ((drop[i])); then any_remove=1; ui_row '卸载' "${programs[i]}"; fi
        if ((replace[i])); then any_replace=1; fi
    done
    if ((!has_saved && (any_remove || any_replace))) &&
       { ((any_remove || plan_want[1])) || [[ -z ${retained_policy:-} ]]; }; then
        ui_feedback '尚无受管配置，现有程序只能保留。请先完成安装。'
        return 0
    fi
    if ((plan_want[1] && !has_saved && !INITIAL_READY)); then
        ui_feedback '请先在 7 选择初装配置来源。'; return 0
    fi
    if ((plan_want[1] && !plan_want[2])); then ui_feedback '共享 443 入口依赖 Nginx，请保留 Nginx。'; return 0; fi
    # 读取初装文件后仍可编辑域名。按最终域名复核新建面板的上游，避免指向自身。
    if ((add[4])) && [[ -n ${INITIAL_AGH_DNS:-} && ! -e $AGH_CONF ]]; then
        profile_dns_validate || { ui_pause; return 0; }
    fi
    # 显式安装 Bark 包含反代。保留已有后端时，仅随 Xray 修复意外丢失的反代。
    if ((plan_want[5])); then
        if [[ -e $BARK_SITE || -L $BARK_SITE ]]; then bark_proxy=1
        elif [[ $ownership != external ]] &&
             { ((add[5])) || { ((plan_want[1])) && ! bark_site_removed; }; }; then
            include_site=1 bark_proxy=1
        fi
    fi
    if ((!plan_want[2] && (plan_want[3] || bark_proxy))); then ui_feedback 'ACME 和 Bark 反代需要 Nginx。'; return 0; fi
    if ((!plan_want[1] && (any_add || with_jobs || with_tuning || with_fw))); then ui_feedback '安装新组件或配置系统选项需要保留 Xray 和站点。'; return 0; fi
    if ((!plan_want[1] && !plan_want[2] && !plan_want[3] && !plan_want[4] && !plan_want[5])); then
        ui_feedback '全部移除请用 1 → 3 → 3，需单独确认 REMOVE-ALL。'; return 0
    fi
    if ((plan_want[1] && !plan_want[3])) && ! cert_ready; then ui_feedback '没有匹配域名的有效证书，请勾选 acme.sh。'; return 0; fi
    # 已安装的 AdGuard Home 是否引用受管证书，由下方卸载预检按当前配置核对。
    if ((drop[3] && (add[4] || bark_proxy))); then ui_feedback '保留共用证书的应用时请保留 acme.sh。'; return 0; fi
    if ((add[5] || drop[5] || replace[5])) && [[ $ownership == external ]]; then
        ui_feedback 'Bark 程序或服务不受脚本管理，请先核对归属。'; return 0
    fi
    if ((${resume_bark:-0} && !add[5])); then ui_row Bark '复核上次安装的服务和反向代理'; fi
    if ((add[5])); then
        install_bark_ready || { ui_pause; return 0; }
        ui_row 'Bark 后端' 'systemd 服务  127.0.0.1:8111  保留已有注册数据'
    fi
    if ((drop[5] || drop[2] || drop[3])) && managed_bark; then remove_site=1; fi
    if ((plan_want[1])); then
        if ((!has_saved || add[1] || add[2])) || [[ ! -s $UNIT || ! -s $CONF/01_reality_vision_443.json || ! -s $SITE ]]; then setup=1; fi
        if config_apply_pending && ((!setup)); then config_apply_hint; ui_pause; return 0; fi
        validate_settings fields
        check_domain_change
        if ((has_saved)); then
            save_state "$WORK/planned.json"
            (load_config; save_state "$WORK/before.json")
            if ! jq -es '.[0]==.[1]' "$WORK/before.json" "$WORK/planned.json" >/dev/null; then change=1; fi
        fi
        if ((setup || change)); then
            ui_row '配置方式' "$config_policy"
            if ((has_saved && available[1] && available[2])) && [[ -s $CONF/01_reality_vision_443.json ]]; then
                STAGE=$(mktemp -d "$WORK/review.XXXXXXXX")
                render_all
                describe_changes "$setup" 0 "$include_site"
                install_candidate_check preview "$setup"
                if jq -e '.xray=="restart"' "$STAGE/.plan.json" >/dev/null; then defer=1; fi
            else
                install_candidate_check preview "$setup"
                ui_row 站点域名 "$DOMAIN"
                ui_row 独立端口 "Vision $(ui_port "$P_VIS")  REALITY $(ui_port "$P_REAL")  TLS $(ui_port "$P_TLS")"
                ui_row 请求路径 "$REAL_PATH" "$TLS_PATH"
                ui_row DNS "$DOMAIN_STRATEGY" '提交前将用 Xray 检查完整配置'
                ui_row '准备环境' '确认后补齐缺少的依赖、程序和规则库'
            fi
        fi
        if ((plan_want[3])) && { ((setup || add[3])) || cert_setup_incomplete; }; then
            new_acme=1
            ui_row '证书' '优先复用 EC-384，缺失时按需申请' '需公网 HTTP 80 可达'
        fi
        if ((!has_saved)); then
            local notify_bark=${plan_want[5]}
            if [[ $ownership == external ]]; then notify_bark=0; fi
            initial_summary "${add[4]}" "$notify_bark"
        fi
    elif [[ $config_policy == 自定义参数 || $INITIAL_READY == 1 ]]; then
        if ((has_saved)); then ui_feedback '应用代理参数需要保留 Xray。可在 7 选择保留当前配置。'
        elif [[ -n ${retained_policy:-} ]]; then ui_feedback '应用代理参数需要保留 Xray。可在 7 → 5 放弃草稿。'
        else ui_feedback '应用代理参数需要安装 Xray。'; fi
        return 0
    fi
    if ((any_replace)); then
        if ((!setup && !change)); then ui_row '配置方式' "$config_policy"; fi
        reinstall_flow --preview "${replace[@]:1}"
    fi
    if ((any_remove)); then
        if ((drop[1])); then remove_args+=(core cron); fi
        if ((drop[2])); then remove_args+=(site nginx); fi
        if ((drop[3])); then remove_args+=(acme); fi
        if ((drop[4])); then remove_args+=(agh); fi
        if ((drop[5])); then remove_args+=(backend); fi
        if ((remove_site)); then remove_args+=(bark); fi
        uninstall_menu --preview "${remove_args[@]}"
    fi
    if ((with_fw)); then ui_row UFW '放行 SSH 后启用，并同步受管端口'
    elif ((any_add || any_remove || setup || change || include_site)); then ui_row UFW '仅同步已启用防火墙中的受管端口'; fi
    if ((with_tuning)); then
        if [[ -n ${INITIAL_TUNING:-} ]]; then profile_tuning_row || { ui_pause; return 0; }
        else ui_row 网络调优 '按资源应用 BBR 和 TCP 建议值'; fi
    fi
    if ((with_jobs && !has_jobs)); then
        if [[ -n ${INITIAL_MAINTENANCE:-} ]]; then profile_schedule_row selected || { ui_pause; return 0; }
        else ui_row 新建维护计划 '北京时间 03:15，系统更新后按需重启'; fi
    elif ((has_jobs && any_add)); then ui_row 每日维护 '保留已有开关，补装后请在 5 → 3 核对对应项目'
    elif ((!has_jobs && new_acme)); then ui_warn '未启用维护计划，需要自行安排证书续期。'; fi
    if ((include_site)); then ui_row Bark '补齐反向代理站点，平滑重载 Nginx'; fi
    if ((!setup && !change && !new_acme && !any_add && !any_remove && !any_replace && !with_fw && !with_tuning && !with_jobs && !include_site)); then
        ui_feedback '没有需要应用的变更'; return 0
    fi
    if ((setup && with_fw && with_jobs)); then initial_security_summary || { ui_pause; return 0; }
    elif [[ -n ${INITIAL_SECURITY:-} ]]; then ui_row 安全防护 '当前组件选择不应用防护配置'; fi
    if ((plan_want[1] && !plan_want[4])); then
        if ((setup || change)); then dns_agh_preflight planned || { ui_pause; return 0; }
        elif ((drop[4])); then dns_agh_preflight || { ui_pause; return 0; }; fi
    fi
    if ((any_remove)); then
        ask confirmation '输入 REMOVE 确认以上变更及卸载，回车取消'
        if [[ $confirmation != REMOVE ]]; then ui_feedback '已取消，未写入'; return 0; fi
    elif ((any_replace)); then
        ask confirmation '输入 REINSTALL 确认覆盖范围和配置，回车取消'
        if [[ $confirmation != REINSTALL ]]; then ui_feedback '已取消，未写入'; return 0; fi
    elif ! yesno '确认应用上述变更？' n; then ui_feedback '已取消，未写入'; return 0
    fi
    install_apply_plan
    finished=1
}

install_new_schedule() {
    local DAILY_AGH DAILY_ACME DAILY_BARK
    if [[ ${INITIAL_READY:-0} == 1 && -n ${INITIAL_MAINTENANCE:-} ]]; then
        daily_ensure '' selected || return 1
        job_rotation ensure
        return
    fi
    daily_load
    DAILY_AGH=false DAILY_ACME=false DAILY_BARK=false
    if ((plan_want[4])); then DAILY_AGH=true; fi
    if ((plan_want[5])) && [[ $ownership != external ]]; then DAILY_BARK=true; fi
    if ((plan_want[3])) && [[ -s $CERT_DIR/.acme/active ]]; then DAILY_ACME=true; fi
    daily_commit 03:15
    job_rotation ensure
}
