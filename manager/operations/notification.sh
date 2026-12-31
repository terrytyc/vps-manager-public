agh_filter_ui() {
    local UI_FOCUS=''
    local op action url name REPLY payload listing
    while :; do
        agh_edit_begin || return 0
        ui_page 'DNS 管理 > 过滤订阅'
        listing=$(agh_edit_view filter list </dev/null) || return 1
        printf '%s\n\n' "${listing#*$'\n'}"
        ui_options 1 '添加并启用 HTTPS 订阅' 2 '切换订阅状态'
        ui_options 3 '移除订阅' 0 '返回上一级'
        ui_choice op
        case $op in
            1)
                ui_row '订阅来源' '由 AdGuard Home 下载，请使用可信来源。'
                IFS= read -rs -p "$(ui_prompt 'HTTPS 地址（隐藏输入，回车取消）')" url || return 0
                if [[ -t 0 ]]; then printf '\n'; fi
                if [[ -z $url ]]; then ui_feedback '已取消添加。'; continue; fi
                IFS= read -r -p "$(ui_prompt '名称（回车使用来源主机名）')" name || return 0
                action=add
                payload=$url$'\n'$name ;;
            2|3)
                ui_index '订阅编号，0 取消' "${listing%%$'\n'*}"
                if [[ $REPLY == 0 ]]; then ui_feedback '已取消。'; continue; fi
                action=toggle
                if [[ $op == 3 ]]; then action=remove; fi
                payload=$REPLY ;;
            0) return 0 ;;
            *) ui_warn '无效选项'; continue ;;
        esac
        agh_edit_apply filter "$action" <<<"$payload"
        ui_receipt
        url='' name='' payload=''
    done
}


# 本机 Bark。令牌只通过标准输入交给 jq 和 curl，消息只包含预定义字段。
notify_valid() { [[ $1 =~ ^[A-Za-z0-9_-]{8,128}$ ]]; }
# local 只核对备份里的设置。定时任务关闭时，不为它读取独立的初装文件。
# 老版空令牌指向默认设备。新装可以显式拒绝引用，避免使用未选择的初装文件。
notify_read() {
    local file=$STATE_DIR/notify.json row mode=${1:-all} saved=0
    bn_enabled=false bn_custom='' bn_token='' bn_use_default=true
    if [[ -e $file || -L $file ]]; then
        [[ -f $file && ! -L $file && $(stat -c %a "$file") == 600 ]] || return 1
        row=$(jq -ers 'select(length==1) | .[0] |
            select((.enabled|type)=="boolean" and (.token|type)=="string" and
                ((has("use_default")|not) or (.use_default|type)=="boolean") and
                (.token=="" or (.token|test("^[A-Za-z0-9_-]{8,128}$")))) |
            [.enabled, (.use_default!=false), .token] | @tsv' "$file" 2>/dev/null) || return 1
        IFS=$'\t' read -r bn_enabled bn_use_default bn_custom <<<"$row"
        saved=1
        bn_token=$bn_custom
        if [[ -n $bn_custom ]]; then notify_valid "$bn_custom"; return; fi
        if [[ $bn_use_default == false || ( $mode == scheduled && $bn_enabled == false ) ]]; then return 0; fi
    fi
    if [[ $mode == local ]]; then return 0; fi
    # 旧部署可能没有 notify.json。一次读取令牌及其初始开关，已有开关始终优先。
    local preset
    row=$(initial_bark_token bark_notify) || return 1
    IFS=$'\t' read -r bn_token preset <<<"$row"
    if [[ -n $bn_token ]]; then
        notify_valid "$bn_token" || return 1
        if ((!saved)); then bn_enabled=${preset:-true}; fi
    fi
}
# 定时维护和安全通知共用设备。关闭定时通知只改 enabled，保留自定义令牌或默认值引用。
notify_candidate() {
    printf '%s\n' "$bn_custom" | jq -Rn --argjson enabled "$bn_enabled" --argjson use_default "$bn_use_default" '
        {enabled:$enabled,token:input} |
        if $use_default then . else .use_default=false end' >"$WORK/notification"
}
# 反代和组件清单都能证明本机需要后端。只有确实未安装且未主动配置通知时才默认跳过。
notify_backend_state() {
    if bark_exists; then echo present
    elif bark_backend_required; then echo missing
    elif [[ ! -e $STATE_DIR/notify.json && ! -L $STATE_DIR/notify.json ]] &&
        { [[ ! -e $STATE_DIR/stack.json ]] || jq -e '.bark==false' "$STATE_DIR/stack.json" >/dev/null 2>&1; }; then echo absent
    else echo missing; fi
}
notify_default_skipped() { [[ $(notify_backend_state) == absent ]]; }
notify_status() (
    set +x
    local bn_enabled bn_custom bn_token bn_use_default masked='未配置' state='关闭'
    notify_read || { log 'Bark 设置不可读，请核对 notify.json 和初装文件'; return 0; }
    if notify_valid "$bn_token"; then masked="****${bn_token: -4}"; fi
    if [[ $bn_enabled == true && -z $bn_token ]]; then state='未配置令牌，跳过'
    elif [[ $bn_enabled == true ]]; then
        case $(notify_backend_state) in
            missing) state='Bark 后端缺失，无法推送' ;;
            absent) state='未安装 Bark，跳过' ;;
            *) state='开启' ;;
        esac
    fi
    if [[ ${1:-} == menu ]]; then
        if [[ -n $bn_custom ]]; then ui_row '定时通知' "$state" "自定义令牌 $masked"
        elif [[ $bn_use_default == false ]]; then ui_row '定时通知' "$state" '未配置令牌'
        else ui_row '定时通知' "$state" "默认令牌 $masked"; fi
    else log "Bark 定时通知  $state  令牌 $masked"; fi
)
notify_push() (
    set +x
    set -o pipefail
    local title=$1 body=$2 response
    notify_valid "$bn_token" || return 1
    # 手动、定时、安全事件共用。令牌和正文只交给当前受管服务的本地监听。
    bark_managed && bark_running && bark_listener notify || return 1
    response=$(printf '%s\n' "$bn_token" |
        jq -Rn --arg title "$title" --arg body "$body" \
            '{device_key:input,title:$title,body:$body,group:"VPS 维护"}' 2>/dev/null |
        curl -qfs --noproxy '*' --proto '=http' --connect-timeout 2 --max-time 6 --max-filesize 65536 \
            -H 'Content-Type: application/json' --data-binary @- -w '\n%{http_code}' \
            http://127.0.0.1:8111/push 2>/dev/null) || return 1
    [[ ${response##*$'\n'} == 200 ]] &&
        jq -es 'length==1 and .[0].code==200' <<<"${response%$'\n'*}" >/dev/null 2>&1
)
# 单次读取同时生成令牌摘要与开关，确保两者来自同一份设置。
notify_options() {
    local -
    set +x
    local bn_enabled bn_custom bn_token bn_use_default masked=未配置 origin=默认令牌 toggle='定时通知  状态未知'
    if notify_read; then
        if [[ -n $bn_custom ]]; then origin=自定义令牌
        elif [[ $bn_use_default == false ]]; then origin=设备令牌; fi
        if notify_valid "$bn_token"; then masked="****${bn_token: -4}"; fi
        ui_row "$origin" "$masked"
        toggle=$(ui_toggle '定时通知' "$bn_enabled")
        if [[ $bn_enabled == true && -z $bn_token ]]; then ui_row '定时推送' '未配置令牌，已跳过'
        elif [[ $bn_enabled == true ]]; then
            case $(notify_backend_state) in
                missing) ui_row '定时推送' 'Bark 后端缺失，无法推送' ;;
                absent) ui_row '定时推送' '未安装 Bark，默认跳过' ;;
            esac
        fi
    else
        log 'Bark 设置不可读，请核对 notify.json 和初装文件'
    fi
    printf '\n'
    ui_options 1 '修改令牌' 2 "$toggle"
    ui_options 3 '发送测试消息' 4 '恢复默认令牌'
    ui_options 0 '返回上一级'
}
notify_action() (
    set +x
    local op=$1 file=$STATE_DIR/notify.json bn_token bn_enabled bn_custom bn_use_default new='' old mode=all
    local from=未配置 to=未配置 target='' source=默认 destination=自定义
    if ! notify_read; then
        # 默认来源损坏时仍可改用本机令牌，不覆盖损坏的本机配置。
        mode=local
        if [[ $op != 1 ]] || ! notify_read local; then die '通知设置异常，保留原文件'; fi
    fi
    old="$bn_enabled $bn_custom $bn_use_default $bn_token"
    if notify_valid "$bn_token"; then from="****${bn_token: -4}"; fi
    if [[ -n $bn_custom ]]; then source=自定义
    elif [[ $bn_use_default == false ]]; then source=设备; fi
    case $op in
        1)
            IFS= read -rs -p "$(ui_prompt '新 Bark 令牌，回车取消')" new || new=''
            if [[ -t 0 ]]; then log ''; fi
            if [[ -z $new ]]; then ui_feedback '已取消，令牌未修改。'; return 0; fi
            notify_valid "$new" || die '令牌应为 8–128 个字母、数字、下划线或短横线'
            if [[ $new == "$bn_custom" ]]; then ui_feedback '令牌无变化。'; return 0; fi
            target=$new ;;
        2)
            if [[ $bn_enabled != true ]]; then notify_valid "$bn_token" || die '请先设置有效令牌'; fi
            log '  下次定时维护起生效，维护项目和时间保持不变。' ;;
        3)
            if [[ -z $bn_token ]]; then ui_feedback '请先设置有效令牌，未发送测试消息。'; return 0; fi
            if ! yesno "向令牌 $from 发送一条真实 Bark 测试消息？" n; then
                ui_feedback '已取消，未发送测试消息。'; return 0
            fi
            if service_paused "$BARK_SERVICE"; then ui_feedback 'Bark 已临时停止，未发送测试消息。'; return 0; fi
            ui_report
            notify_push 'VPS 维护 · 手动测试' "$(notify_services)"$'\n'"$(TZ=Asia/Shanghai date '+%m-%d %H:%M') 北京时间" ||
                die 'Bark 测试失败，请在 4 → 5 检查受管服务、本地监听和令牌。'
            log '本机 Bark 服务已受理测试消息。'
            return 0 ;;
        4)
            if [[ -z $bn_custom && $bn_use_default == true ]]; then target=$bn_token
            else target=$(initial_bark_token) || die '初装文件不可读，通知设置未修改'; fi
            if ! notify_valid "$target"; then ui_feedback '未配置有效默认令牌，通知设置未修改。'; return 0; fi
            if [[ -z $bn_custom && $bn_use_default == true ]]; then ui_feedback '正在使用默认令牌，无变化。'; return 0; fi
            destination=默认 ;;
        *) die '无效选项' ;;
    esac
    if [[ $op == 1 || $op == 4 ]]; then
        to="****${target: -4}"
        log "  Bark 令牌  $source $from → $destination $to"
        log '  更换令牌也会更改安全通知的接收设备，各通知开关保持不变。'
        if [[ $from == "$to" && $target != "$bn_token" ]]; then log '  两个令牌尾号相同，内容不同。'; fi
        if [[ $bn_enabled == true ]]; then log '  下次定时维护起使用新令牌，不发送测试消息。'
        else log '  保存后可手动测试，定时通知仍关闭。'; fi
    fi
    if [[ $op == 2 ]]; then
        if ! ui_toggle_confirm 'Bark 定时通知' "$bn_enabled"; then ui_feedback '已取消，通知设置未修改。'; return 0; fi
    elif ! yesno '确认保存通知变更？' n; then ui_feedback '已取消，通知设置未修改。'; return 0; fi
    ui_report
    lock_manager
    if ! notify_read "$mode" || [[ $old != "$bn_enabled $bn_custom $bn_use_default $bn_token" ]]; then
        die '通知设置已改变，请重新确认'
    fi
    case $op in
        1) bn_custom=$new bn_token=$new ;;
        2) if [[ $bn_enabled == true ]]; then bn_enabled=false; else bn_enabled=true; fi ;;
        4)
            if ! bn_token=$(initial_bark_token) || [[ $target != "$bn_token" ]]; then die '默认令牌已改变，请重新确认'; fi
            bn_custom='' bn_use_default=true ;;
    esac
    if [[ $bn_enabled == true ]]; then notify_valid "$bn_token" || die '请先设置有效令牌'; fi
    mkdir -p "$STATE_DIR"
    notify_candidate
    cb_before edit bark || die '通知设置备份失败，未修改'
    xm_install "$WORK/notification" "$file" 0600
    log '通知设置已保存。'
)
notify_menu() {
    local UI_FOCUS=''
    local op=0
    while :; do
        ui_page '系统维护 > 通知设置'
        notify_options
        ui_choice op
        case $op in
            [1-4]) ui_run notify_action "$op" ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

# 同一入口也可从交互终端做诊断。仅由 cron 启动的任务自动推送。
notify_from_cron() {
    local pid=$PPID i comm
    for ((i=0;i<8 && pid>1;i++)); do
        [[ -r /proc/$pid/comm ]] || return 1
        comm=$(<"/proc/$pid/comm") || return 1
        case $comm in cron|crond|CRON|CROND) return 0 ;; esac
        pid=$(awk '/^PPid:/ {print $2}' "/proc/$pid/status" 2>/dev/null) || return 1
        [[ $pid =~ ^[0-9]+$ ]] || return 1
    done
    return 1
}
notify_services() {
    local svc name state out='' running=0
    for svc in xray nginx AdGuardHome bark-server; do
        state=$(systemctl is-active "$svc" 2>/dev/null) || :
        case $svc in xray) name=Xray ;; nginx) name=Nginx ;; AdGuardHome) name='AdGuard Home' ;; bark-server) name=Bark ;; esac
        case $state in
            active) running=$((running+1)); continue ;;
            inactive)
                # 可选服务沿用巡检依据。清单或反代仍要求的后端缺失时继续告警。
                case $svc in
                    xray) if xray_absent_for_apps; then continue; fi ;;
                    nginx) if ! retained_nginx && xray_absent_for_apps; then continue; fi ;;
                    AdGuardHome) patrol_agh_expected || continue ;;
                    bark-server) if notify_default_skipped; then continue; fi ;;
                esac
                if service_paused "$svc"; then state=临时停止; else state=未运行; fi ;;
            failed) state=运行失败 ;; activating) state=启动中 ;;
            deactivating) state=停止中 ;; reloading) state=重载中 ;; *) state=状态未知 ;;
        esac
        out+="${out:+、}$name $state"
    done
    if [[ -z $out ]]; then printf '%s 项服务运行中' "$running"; else printf '%s' "$out"; fi
}
# 同一轮只排版一次，文件首行是 Bark 标题，余下逐字作为正文发送。
notify_render() (
    local origin=$1 status=$2 detail=$3 stamp
    if [[ $status == 无变化 ]]; then status='成功（无变化）'; fi
    if [[ $origin == *更正 ]]; then status+='（更正）'; fi
    stamp=${notice_stamp:-$(TZ=Asia/Shanghai date '+%F %T')}
    printf '【VPS】维护日志\n%s\n%s（北京时间）\n\n%s' "$status" "$stamp" "$detail"
    if [[ -z ${PATROL_REPORT:-} ]]; then printf '\n\n【服务状态】\n%s' "$(notify_services)"; fi
)
notify_scheduled() (
    set +x
    local bn_token='' bn_custom='' bn_enabled='' bn_use_default message=${4:-} result backend
    if ! notify_from_cron; then result='手动执行，未推送'
    elif ! notify_read scheduled; then
        result='配置异常，未发送'
        log 'Bark 通知配置异常，已跳过'
    elif [[ $bn_enabled != true ]]; then result='已关闭'
    elif [[ -z $bn_token ]]; then result='未配置令牌，已跳过'
    elif backend=$(notify_backend_state) && [[ $backend == missing ]]; then
        result='发送失败，Bark 后端缺失'
    elif [[ $backend == absent ]]; then
        result='Bark 未安装，已跳过'
    elif service_paused "$BARK_SERVICE"; then
        result='Bark 临时停止，已暂停推送'
    else
        if [[ -z $message ]]; then message=$(notify_render "$1" "$2" "$3") || return 1; fi
        if notify_push "${message%%$'\n'*}" "${message#*$'\n'}"; then result='服务已受理'
        else result='发送失败，未确认受理'; fi
    fi
    printf '%s' "$result"
)
notify_hash() {
    if [[ -s $1 ]]; then sha256sum < "$1" | cut -d' ' -f1; else printf 'missing'; fi
}
