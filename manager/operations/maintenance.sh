patrol_cli() {
    local PATROL_FAILED=0 PATROL_CRITICAL=0 PATROL_REPORT=''
    lock_manager read
    ui_title '每日维护 › 健康巡检'
    patrol_run show
    printf '\n  %s\n' "$PATROL_REPORT"
    if ((PATROL_FAILED)); then return 3; fi
}

# 每日维护只获取一次管理锁。每项独立计入结果，通知在最后汇总。
batch_log_prepare() {
    [[ ! -L $1 && ( ! -e $1 || ( -f $1 && $(stat -c %h "$1") == 1 ) ) ]] &&
        touch "$1" && chmod 0600 "$1"
}
batch_log_heading() {
    local gap=''
    if [[ -s $1 ]]; then gap=$'\n'; fi
    printf '%s%s 北京时间 · %s · %s\n' "$gap" "$(TZ=Asia/Shanghai date '+%F %T')" "$2" "$batch_origin" >>"$1"
}
batch_event() {
    batch_components+=("$1")
    batch_kinds+=("$2")
    batch_values+=("${3-}")
}
batch_add() {
    details+="${details:+，}$1"
    if ((${2:-0})); then failed=$((failed+1)); else completed=$((completed+1)); fi
    if [[ ${3:-} == recorded ]]; then return 0; fi
    local kind=${4:-note}
    if ((${2:-0})); then kind=failed; fi
    batch_event "${3:-general}" "$kind" "${5:-$1}"
}
batch_row() {
    [[ -n $2 ]] || return 0
    case $1 in
        说明|异常) printf '%s\n' "$2" ;;
        *) printf '%s　%s\n' "$1" "$2" ;;
    esac
}
batch_section() {
    if ((printed)); then printf '\n'; fi
    printf '【%s】\n' "$1"
    printed=1
}
batch_summary() {
    local style=$1 raw=$2 i kind note='' part printed=1
    if [[ $style == unchanged ]]; then
        ((${#batch_kinds[@]})) || return 1
        for kind in "${batch_kinds[@]}"; do [[ $kind == unchanged ]] || return 1; done
        return 0
    fi
    if [[ ${reboot_result:-} == requested ]]; then note=即将请求重启
    elif [[ ${reboot_result:-} == none ]]; then note=未重启; fi
    {
        for i in "${!batch_kinds[@]}"; do
            printf '%s\0%s\0%s\0' "${batch_components[i]}" "${batch_kinds[i]}" "${batch_values[i]}"
        done
        if [[ -n ${report_error:-} ]]; then printf '%s\0%s\0%s\0' general failed "$report_error"; fi
        if [[ ${interrupted:-0} == 1 ]]; then printf '%s\0%s\0%s\0' general failed "$raw"; fi
        if [[ ${reboot_result:-} == failed ]]; then printf '%s\0%s\0%s\0' general failed '整机重启请求失败，请手动核对'; fi
    } | vps_engine report || return 1
    batch_row 整机 "$note"
    batch_row 用时 "$((SECONDS-batch_start)) 秒"
    if [[ -n ${PATROL_REPORT:-} ]]; then
        batch_section 健康巡检
        while IFS= read -r part; do
            case $part in
                证书\ *) batch_row 证书 "剩余 ${part#证书 }" ;;
                可用\ *) batch_row 磁盘 "$part" ;;
                系统盘可用*) batch_row 系统盘 "${part#系统盘}" ;;
                恢复点\ *) batch_row 恢复点 "${part#恢复点 }" ;;
                策略\ *) continue ;;
                异常\ *) batch_row 未通过 "${part#异常 }" ;;
                */*\ 通过) batch_row 巡检 "$part" ;;
                *) batch_row 说明 "$part" ;;
            esac
        done <<<"${PATROL_REPORT// · /$'\n'}"
    fi
}
batch_record() {
    local summary
    if ((!locked)) && [[ -z ${skipped_file:-} ]]; then return 0; fi
    summary="北京时间 $notice_stamp"
    summary+="  $1  $2${delivery:+，Bark 通知 $delivery}"
    if [[ -n ${PATROL_REPORT:-} ]]; then summary+="，巡检 $PATROL_REPORT"; fi
    if [[ -n ${skipped_file:-} ]]; then
        # 等锁超时或计划已变化。只在现有计划仍在且无新回执时单独留痕，不写正式结果。
        # 定时推送前已有汇总日志；跳过记录只写一次，连同实际通知回执保存。
        local start=$WORK/daily.start
        if [[ $delivery == 待确认 || ! -f $STATE_DIR/daily.json || -L $STATE_DIR/daily.json ||
              $STATE_DIR/daily.last -nt $start || $LOG_LINK_DIR/daily.last.failed -nt $start ||
              $skipped_file -nt $start ]]; then return 0; fi
        [[ ! -L $skipped_file && ( ! -e $skipped_file || -f $skipped_file ) ]] &&
            printf '%s\n' "$summary" >"$WORK/$report_name" &&
            xm_install "$WORK/$report_name" "$skipped_file" 0600
        return
    fi
    if ! printf '%s\n' "$summary" >"$WORK/$report_name"; then
        xm_result_store "$report_name" ''
        return 1
    fi
    xm_result_store "$report_name" "$WORK/$report_name"
}
batch_notice() {
    local status=$1 body=$2 origin='VPS 每日维护' compact recorded=1 push=0
    local notice_stamp message gap='' receipt_error='' retry=0
    notice_stamp=$(TZ=Asia/Shanghai date '+%F %T')
    if [[ ${3:-} == correction ]]; then origin+='更正'; fi
    sent=1
    if declare -F light_installed >/dev/null && light_installed; then
        # 轻量维护只记本机结果。中断前未执行巡检时，不补查整机服务。
        local PATROL_REPORT=${PATROL_REPORT:-未执行}
        delivery=''
    elif [[ $scope == os ]]; then delivery='手动操作未推送'
    elif [[ $XM_SOURCE == scheduled ]]; then push=1; delivery='待确认'
    else delivery='手动执行，未推送'; fi
    # 推送前先落盘。回执单独补记，补记失败只报告本机错误，避免重复推送。
    if ! batch_record "$status" "$body"; then
        recorded=0; rc=2; report_error=维护汇总保存失败，请检查磁盘和权限
        if [[ $status != 失败 ]]; then status=部分失败; fi
        body+='，维护汇总保存失败'
    fi
    compact=$(batch_summary push "$body") || compact=$body
    message=$(notify_render "$origin" "$status" "${compact:-$body}")
    if [[ -s $summary_log ]]; then gap=$'\n'; fi
    if ! batch_log_prepare "$summary_log" || ! printf '%s%s\n' "$gap" "$message" >>"$summary_log"; then
        rc=2; retry=1; report_error=维护汇总保存失败，请检查磁盘和权限
        if [[ $status != 失败 ]]; then status=部分失败; fi
        if [[ $body != *维护汇总保存失败* ]]; then body+='，维护汇总保存失败'; fi
        compact=$(batch_summary push "$body") || compact=$body
        message=$(notify_render "$origin" "$status" "${compact:-$body}")
    fi
    if ((push)); then
        delivery=$(notify_scheduled "$origin" "$status" "${compact:-$body}" "$message") || delivery='发送异常'
    fi
    if ((recorded && (push || retry))) && ! batch_record "$status" "$body"; then
        rc=2
        if [[ $status != 失败 ]]; then status=部分失败; fi
        receipt_error='通知回执保存失败，请检查磁盘和权限'
        body+="，$receipt_error"
    fi
    if [[ -n $batch_versions ]]; then log "核对版本  $batch_versions"; fi
    log "执行结果  $status · $body"
    if [[ -n $delivery ]]; then log "Bark 通知  $delivery"; fi
    if [[ -n $report_fd ]]; then
        printf '%s\n' "$message" >&"$report_fd" || :
        if [[ -n $receipt_error ]]; then printf '%s\n' "$receipt_error" >&"$report_fd" || :; fi
    fi
}
batch_system() {
    local rc=0 i agh_state os_package_rows=''
    exec 8>>/run/lock/auto_update.lock || { batch_add '系统维护锁不可用' 1; return; }
    if ! flock -n 8; then batch_add '已有系统维护运行，本次跳过系统与 AGH' 1; return; fi
    if [[ $DAILY_AGH == true ]]; then
        if [[ ! -e $AGH_BIN && ! -L $AGH_BIN && ! -e $AGH_UNIT && ! -L $AGH_UNIT ]]; then batch_add 'AGH 未安装，请核对维护计划' 1
        elif [[ ! -f $AGH_BIN || ! -x $AGH_BIN ]]; then batch_add 'AGH 程序缺失或不可执行' 1
        elif ((${batch_light:-0})) && ! light_agh_check; then batch_add 'AGH 不符合轻量模式，已跳过更新' 1
        elif ! agh_state=$(agh_update_state); then batch_add 'AGH 服务状态异常，已跳过更新' 1
        elif ! cb_before update agh; then batch_add 'AdGuard Home 更新前备份失败' 1
        else
            TZ=Asia/Shanghai os_log="$file" os_update_agh "$agh_state" || rc=$?
            if ((rc)); then batch_add "AGH 更新失败（$rc）" 1
            elif [[ $agh_state == inactive ]]; then batch_add "$os_agh_result" 0 agh "$agh_kind" "$agh_delta"
            else
                for ((i=0;i<10;i++)); do
                    if systemctl is-active --quiet AdGuardHome; then break; fi
                    sleep 1
                done
                if ((i==10)); then batch_add 'AGH 更新后服务异常' 1
                else batch_add "$os_agh_result" 0 agh "$agh_kind" "$agh_delta"; fi
            fi
        fi
    fi
    if [[ $DAILY_OS == true ]]; then
        os_stage=检查系统环境
        if ! batch_log_prepare "$os_log" || ! batch_log_heading "$os_log" '系统软件包'; then
            batch_add '系统维护日志不可用' 1; return
        fi
        # 更新软件包前分别去重，网站变动不再连带保存相同的系统设置。
        if ! cb_before update system; then batch_add '系统设置备份失败，已跳过系统更新' 1
        elif ((!${batch_light:-0})) && ! cb_before update nginx; then batch_add 'Nginx 备份失败，已跳过系统更新' 1
        elif os_environment >>"$os_log" 2>&1 && TZ=Asia/Shanghai os_update_packages >>"$os_log" 2>&1; then
            if [[ -n $os_package_rows ]]; then
                batch_add "$os_changes" 0 os packages "$os_package_rows"
                if [[ -n ${os_kernel_target:-} ]]; then batch_event os note "待加载内核 $os_kernel_target"; fi
            else batch_add "$os_changes" 0 os "$os_kind"; fi
        else
            rc=$?
            os_pending=0
            batch_add "$os_stage 失败（$rc）" 1
        fi
    fi
}
# 在独立子进程中执行，更新失败也继续其余维护项，最终只汇报一次。
batch_bark() {
    local before after result state stopped=0
    if ! bark_exists; then
        if bark_backend_required; then batch_add 'Bark 反代或组件清单要求的后端缺失' 1
        else batch_add 'Bark 未安装，请核对维护计划' 1; fi
        return
    fi
    if ! bark_managed; then batch_add 'Bark 服务归属检查失败' 1; return; fi
    if ! bark_running; then
        state=$(systemctl is-active "$BARK_SERVICE" 2>/dev/null) || :
        if [[ $state != inactive ]]; then batch_add "Bark 服务异常（${state:-未知}），跳过更新" 1; return; fi
        stopped=1
    fi
    before=$(bark_version) || { batch_add 'Bark 版本读取失败' 1; return; }
    set +e
    (set -Eeuo pipefail; bark_update)
    result=$?
    set -e
    if ((result)); then batch_add "Bark 更新检查失败（$result）" 1; return; fi
    if ! after=$(bark_version); then batch_add 'Bark 版本读取失败' 1
    elif ((stopped)); then
        state=$(systemctl is-active "$BARK_SERVICE" 2>/dev/null) || :
        if [[ $state != inactive ]]; then batch_add 'Bark 停止状态已变化，请检查服务' 1
        elif [[ $before == "$after" ]]; then
            batch_versions+="${batch_versions:+  }Bark $after"
            batch_add "Bark $after 无更新，保持停止" 0 bark unchanged
        else batch_add "Bark $before → $after，保持停止" 0 bark version "$before → $after，保持停止"; fi
    elif ! bark_running || ! bark_health; then batch_add 'Bark 服务检查失败' 1
    elif [[ $before == "$after" ]]; then
        batch_versions+="${batch_versions:+  }Bark $after"
        batch_add "Bark $after 无更新" 0 bark unchanged
    else batch_add "Bark $before → $after，已重启" 0 bark version "$before → $after，已重启"; fi
}
# acme.sh 的前缀来自本机 date，续期时间则是独立的 UTC 字段。
batch_acme_log() {
    TZ=Asia/Shanghai LC_ALL=C python3 -I -u -c '
import datetime as dt, re, sys
def prefix(m):
    try:
        stamp = dt.datetime.strptime(m[1] + m[3], "%b %d %H:%M:%S %Y")
        if m[2] == "UTC": stamp = stamp.replace(tzinfo=dt.timezone.utc).astimezone()
        return stamp.strftime("[%Y-%m-%d %H:%M:%S] ")
    except (ValueError, OverflowError, OSError):
        return m[0]
def local(m):
    try:
        return dt.datetime.fromisoformat(m[0][:-1]+"+00:00").astimezone().strftime("%Y-%m-%d %H:%M:%S 北京时间")
    except (ValueError, OverflowError, OSError):
        return m[0]
for line in sys.stdin:
    line = re.sub(r"^\[[A-Za-z]{3} ([A-Za-z]{3} +\d{1,2} \d\d:\d\d:\d\d )(CST|UTC) (\d{4})\] ", prefix, line)
    sys.stdout.write(re.sub(r"\b\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\b", local, line))
'
}
batch_acme() {
    local name before after rc=0 msg pre_x='' post_x='' callbacks
    if [[ ! -s $CERT_DIR/.acme/active || -L $CERT_DIR/.acme/active ]]; then batch_add 'ACME 已启用但缺少有效接管记录' 1; return; fi
    if [[ ! -x $ACME ]]; then batch_add 'ACME 受管记录缺少程序' 1; return; fi
    if ! batch_log_prepare "$acme_log" || ! batch_log_heading "$acme_log" '证书续期检查'; then
        batch_add 'ACME 日志不可用' 1; return
    fi
    name=$(<"$CERT_DIR/.acme/active")
    if [[ ! $name =~ ^[a-zA-Z0-9.-]+$ || $name == *..* ]]; then batch_add '证书接管记录异常' 1; return; fi
    pre_x=$(systemctl show -p MainPID --value xray 2>/dev/null) || pre_x=''
    before=$(notify_hash "$CERT_DIR/fullchain.crt") || before=''
    cb_before update acme || { batch_add '证书更新前备份失败' 1; return; }
    LC_ALL=C TZ=Asia/Shanghai "$ACME" --cron --home "${ACME%/*}" 8>&- 9>&- 2>&1 |
        batch_acme_log >>"$acme_log" || rc=$?
    after=$(notify_hash "$CERT_DIR/fullchain.crt") || after=''
    if [[ -z $after || $after == missing ]] || ! cert_ready "$CERT_DIR" "$name" ||
        ! cert_record_matches "$name" "$CERT_DIR/fullchain.crt"; then
        msg='证书与受管归档核验失败'
        rc=1
    elif [[ -n $before && $before != "$after" ]]; then msg='已更换证书'
    else msg='证书无变化'; fi
    post_x=$(systemctl show -p MainPID --value xray 2>/dev/null) || post_x=''
    if [[ $pre_x =~ ^[1-9][0-9]*$ && $post_x =~ ^[1-9][0-9]*$ && $pre_x != "$post_x" ]]; then
        cert_restarted=1
        if [[ -z ${action:-} ]]; then msg+='，Xray 已重启'; fi
    fi
    if ((rc)); then msg+="（ACME 检查异常 $rc）"; fi
    callbacks=$(cert_pending_services)
    if [[ -n $callbacks ]]; then
        msg+="，$callbacks 证书回调待重试，请在 4 → 4 → 2 核对"
        rc=1
    fi
    if ! cert_renew_epoch "$name" >/dev/null 2>>"$acme_log"; then
        msg+='，请检查证书有效期和续期窗口'
        rc=1
    fi
    if [[ -n $before && $before != "$after" ]]; then batch_add "$msg" "$rc" cert changed
    elif ((cert_restarted)) && [[ -z ${action:-} ]]; then batch_add "$msg" "$rc" cert note
    else batch_add "$msg" "$rc" cert unchanged; fi
}
# systemd 每次激活都会分配新的 InvocationID，跨重启也能分辨 PID 重用。
# 仅对本轮仍启用的项目补应用。服务已停止时不启动，换过进程时清除旧记录。
batch_xray_pending() {
    local marker=$STATE_DIR/xray.pending-update id pid old_id old_pid kind extra
    if [[ -L $marker || ( -e $marker && ! -f $marker ) ]]; then
        pending_error='Xray 待应用记录路径异常'
        return
    fi
    if ((!restart)) && [[ ! -e $marker ]]; then return 0; fi
    if ! systemctl is-active --quiet xray; then
        if ((restart)); then pending_error='Xray 运行状态已变化'
        elif [[ -e $marker ]]; then pending_error='Xray 未运行，保留待应用记录'; fi
        return 0
    fi
    id=$(systemctl show -p InvocationID --value xray) || id=''
    pid=$(systemctl show -p MainPID --value xray) || pid=''
    if [[ ! $id =~ ^[0-9a-f]{32}$ || ! $pid =~ ^[1-9][0-9]*$ ]]; then
        pending_error='无法核对 Xray 进程标识，未登记待应用记录'
        return
    fi
    before_id=$id
    before_pid=$pid
    if ((restart)); then
        kind=geo
        case ${1:-0} in 1) kind=core ;; both) kind=both ;; esac
        # 同一进程若已有另一类更新待生效，两种入口均可补应用，成功后仍只重启一次。
        local prior=${2:-$marker}
        if [[ -f $prior ]] && read -r old_id old_pid extra <"$prior" &&
           [[ $old_id == "$id" && $old_pid == "$pid" && $extra =~ ^(core|geo|both)$ && $extra != "$kind" ]]; then
            kind=both
        fi
        if ! printf '%s %s %s\n' "$id" "$pid" "$kind" >"$WORK/xray.pending-update" ||
           ! xm_install "$WORK/xray.pending-update" "$marker" 0600; then
            pending_error='无法保存 Xray 待应用记录'
        fi
        return
    fi
    if ! read -r old_id old_pid kind extra <"$marker" ||
       [[ ! $old_id =~ ^[0-9a-f]{32}$ || ! $old_pid =~ ^[1-9][0-9]*$ || ! $kind =~ ^(core|geo|both)$ || -n $extra ]]; then
        pending_error='Xray 待应用记录异常，请人工核对'
        return
    fi
    if [[ $id != "$old_id" || $pid != "$old_pid" ]]; then
        rm -f -- "$marker" || pending_error='Xray 旧待应用记录清理失败'
        return
    fi
    if [[ $kind == core && $DAILY_XRAY != true || $kind == geo && $DAILY_GEO != true ]]; then return 0; fi
    if ! xray_check "$XRAY" "$CONF" "$SHARE"; then
        pending_error='Xray 待应用配置未通过预检，保留现有进程'
        return
    fi
    pending_retry=1
    restart=1
}
batch_xray_files() {
    local dir update_kind=0
    if [[ $DAILY_XRAY == true && $DAILY_GEO == true ]]; then action=all
    elif [[ $DAILY_XRAY == true ]]; then action=core
    else action=geo; fi
    dir=$(mktemp -d "$WORK/upgrade.XXXXXXXX") || { update_rc=1; return; }
    xm_update_files "$action" "$dir" || update_rc=$?
    if [[ $outcome != updated && $outcome != partial ]]; then restart=0; fi
    if [[ -n $pending_error ]]; then return 0; fi
    if ((!restart)); then
        batch_xray_pending
    elif xm_process_changed; then
        # 发布期间外部刚好重启，不能推定新进程已读到全部文件。重新核对并保留待应用记录。
        batch_xray_pending "$update_kind"
    fi
}
xm_process_changed() {
    local pid id
    [[ $before_pid =~ ^[1-9][0-9]*$ ]] || return 1
    pid=$(systemctl show -p MainPID --value xray) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    if [[ $pid != "$before_pid" ]]; then return 0; fi
    [[ -n $before_id ]] || return 1
    id=$(systemctl show -p InvocationID --value xray) || return 1
    [[ $id =~ ^[0-9a-f]{32}$ && $id != "$before_id" ]]
}
batch_xray_apply() {
    local mode=${1:-daily} rc=0 verified_cert=unknown verified_restart=none verified_service=unknown
    local msg='' how=none problem note='' xm_manual_receipt='' xm_record_failed=0
    local -a problems=()
    if [[ $mode == manual ]]; then xm_manual_receipt=1; fi
    if [[ $DAILY_XRAY == true ]]; then msg="Xray $XM_CORE_RESULT"; fi
    if [[ $DAILY_GEO == true ]]; then msg+="${msg:+，}Geo $XM_GEO_RESULT"; fi
    if ((pending_retry)); then
        if [[ $outcome == unchanged ]]; then msg=''; fi
        note='补应用上次 Xray 更新'
    fi
    if ((cert_restarted && !restart)); then how=requested; fi
    if [[ -n $pending_error ]]; then
        if [[ -s $STATE_DIR/xray.pending-update ]]; then how=pending; fi
        if [[ $outcome == unchanged || ${install_missing:-0} == 1 ]]; then msg=''; fi
    elif ((restart)); then
        if ! systemctl is-active --quiet xray; then
            how=skipped; problems+=('Xray 服务未运行')
        elif xm_process_changed; then
            how=requested
        elif [[ $mode == hold ]]; then
            how=pending; problems+=('巡检未通过，Xray 更新待应用')
        elif ((os_pending)); then
            how=deferred; deferred=1; note+="${note:+，}Xray 随整机重启生效"
        elif [[ -e $CERT_DIR/.acme/xray.pending || -L $CERT_DIR/.acme/xray.pending ]] &&
             ! { declare -F light_installed >/dev/null && light_installed; }; then
            how=pending; problems+=('Xray 证书回调待重试')
        elif systemctl restart xray && sleep 3 && systemctl is-active --quiet xray &&
             { [[ -z $before_id ]] || xm_process_changed; }; then
            how=requested
        else
            how=failed; problems+=('Xray 重启失败，更新待应用')
        fi
    fi
    # 只有确认进程已切换时才清理标记。下载失败与服务重启失败分别记录。
    if [[ $how == requested ]] && ((restart)) && [[ -f $STATE_DIR/xray.pending-update && ! -L $STATE_DIR/xray.pending-update ]]; then
        rm -f -- "$STATE_DIR/xray.pending-update" || pending_error='待应用记录清理失败'
    fi
    xm_maintenance_result "$action" "$outcome" "$update_rc" "$how" || rc=$?
    # 发布、应用和核验可同时出错。独立汇总，不能因一个下载源失败就丢掉服务错误。
    if [[ -n $pending_error ]]; then problems+=("$pending_error"); fi
    if ((xm_record_failed)); then problems+=('Xray 维护结果保存失败'); fi
    if [[ $verified_cert == invalid ]]; then problems+=('部署证书无效'); fi
    if [[ $verified_restart == failed && $how == requested ]]; then
        problems+=('Xray 重启后核验异常')
    elif [[ $verified_service == failed && $how != skipped && $how != failed && ${install_missing:-0} != 1 ]]; then
        problems+=('服务核验异常')
    fi
    if [[ -n $note ]]; then msg+="${msg:+，}$note"; fi
    for problem in "${problems[@]}"; do msg+="${msg:+，}$problem"; done
    if [[ $verified_restart == ok ]]; then msg+="${msg:+，}已重启 Xray"; fi
    if [[ $mode == manual ]]; then log "$msg"; return "$rc"; fi
    if [[ $outcome == partial ]]; then completed=$((completed+1)); fi
    if [[ $DAILY_XRAY == true ]]; then
        if [[ $core_state == failed ]]; then core_delta='Xray 更新失败'; fi
        if ((!pending_retry)) || [[ $core_state != unchanged ]]; then
            batch_event xray "$core_state" "$core_delta"
        fi
    fi
    if [[ $DAILY_GEO == true ]]; then
        if [[ $geo_state == failed ]]; then geo_delta='Geo 更新失败'; fi
        batch_event geo "$geo_state" "$geo_delta"
    fi
    for problem in "${problems[@]}"; do batch_event general failed "$problem"; done
    if [[ -n $note ]]; then batch_event general note "$note"; fi
    if [[ $verified_restart == ok ]]; then batch_event xray restart '已重启 Xray'; fi
    batch_add "$msg" "$rc" recorded
}
# 有人恰好在维护启动时保存计划，锁内的最新配置可能已经属于下一轮。
# 只比较受管命令与项目开关。其余任务或注释变化不会误取消本轮。
batch_schedule_stamp() {
    local job settings=missing config=$STATE_DIR/daily.json
    job=$(daily_root_line 2>/dev/null) || job="unavailable-$?"
    if [[ -f $config && ! -L $config ]]; then
        settings=$(sha256sum <"$config") || return 1
    fi
    printf '%s %s' "$job" "$settings"
}
batch_run() (
    local DAILY_OS DAILY_AGH DAILY_XRAY DAILY_GEO DAILY_ACME DAILY_BARK
    local PATROL_FAILED=0 PATROL_CRITICAL=0 PATROL_REPORT=''
    local scope=${1:-daily} report_name=daily.last title=每日维护
    case $scope in
        daily) ;;
        os) report_name=os.last; title=系统更新 ;;
        *) die '未识别的更新范围' ;;
    esac
    local file=/root/log/update.log summary_log=/root/log/maintenance.log
    local acme_log=/root/log/acme.log os_log=/root/log/system.log os_reboot=/usr/sbin/reboot
    local os_id='' os_pending=0 os_stage='' os_changes='' os_agh_result='' os_kernel_target=''
    local action='' XM_SOURCE=manual outcome=failed update_rc=0 restart=0 cert_restarted=0 before_pid=''
    local XM_CORE_RESULT=失败 XM_GEO_RESULT=失败
    local phase=初始化 details='' failed=0 completed=0 locked=0 sent=0 status=成功 rc=0 flag report_fd='' delivery=''
    local deferred=0 pending_retry=0 pre_apply_details='' pending_error='' before_id='' checked=0 apply_mode=daily install_missing=0
    local waiting_plan='' skipped_file='' lock_rc=0 batch_light=0
    local batch_start=$SECONDS batch_versions='' batch_origin=手动 pre_apply_count=0
    local -a batch_components=() batch_kinds=() batch_values=()
    local reboot_result='' interrupted=0 report_error='' os_kind=note agh_kind=note agh_delta=''
    local core_state=failed geo_state=failed core_delta='' geo_delta='' 
    # 菜单操作在重定向日志前尝试加锁，遇忙立即返回，不产生未执行的更新记录。
    if [[ $scope == os && ${2:-} == menu ]]; then
        ui_report
        lock_manager || return 1
        locked=1
    fi
    # shellcheck disable=SC2317
    batch_end() {
        local result=$?
        trap - EXIT
        if ((!sent)); then interrupted=1; batch_notice 失败 "$phase 中断（退出码 $result）"; fi
        log "$(TZ=Asia/Shanghai date '+%F %T') 北京时间 · ${title}结束 · 退出码 $result" || :
        logger -t xray-manager -- "$scope exit=$result log=$summary_log detail=$file" || :
        exit "$result"
    }
    trap batch_end EXIT
    trap 'exit 1' HUP INT TERM
    mkdir -p /run/lock /root/log || exit 1
    batch_log_prepare "$file" || exit 1
    if [[ -t 2 || $scope == os ]]; then exec {report_fd}>&2; log "维护汇总 $summary_log，更新详情 $file"; fi
    exec >>"$file" 2>&1
    if [[ $scope == daily ]] && notify_from_cron; then
        batch_origin=定时; XM_SOURCE=scheduled
        : >"$WORK/daily.start" || exit 1
        waiting_plan=$(batch_schedule_stamp) || exit 1
    fi
    batch_log_heading "$file" "$title" || exit 1
    phase=获取管理锁
    if ((!locked)); then lock_manager 600 || lock_rc=$?; fi
    if ((lock_rc)); then
        if ((lock_rc==75)); then
            phase='管理锁等待超时，本轮维护'
            if [[ $XM_SOURCE == scheduled ]]; then skipped_file=$LOG_LINK_DIR/daily.skipped; fi
        fi
        exit "$lock_rc"
    fi
    if [[ $XM_SOURCE == scheduled && $waiting_plan != "$(batch_schedule_stamp)" ]]; then
        skipped_file=$LOG_LINK_DIR/daily.skipped
        phase='等待管理锁期间计划已变化，本轮维护'
        exit 1
    fi
    locked=1
    phase=读取计划
    if declare -F light_installed >/dev/null && light_installed; then batch_light=1; fi
    if [[ $scope == os ]]; then
        daily_os_only
    else
        # 新机安装默认全开，仅当设置已落盘才允许运行。避免配置丢失时擅自升级系统或重启。
        if [[ ! -f $STATE_DIR/daily.json ]]; then
            phase=每日维护设置缺失
            daily_missing_hint
            exit 1
        fi
        daily_load || exit 1
        # 写入表与开关之间断电时不得按旧开关执行计划外的系统更新或重启。
        if [[ $XM_SOURCE == scheduled ]]; then
            phase=核对计划与开关
            daily_verify plan || die '定时任务与开关不一致，已取消本轮，请在 5 → 3 核对'
        elif ((batch_light)); then
            daily_check_mode plan || exit 1
        fi
    fi
    for flag in "$DAILY_OS" "$DAILY_AGH" "$DAILY_XRAY" "$DAILY_GEO" "$DAILY_ACME" "$DAILY_BARK"; do
        [[ $flag == true || $flag == false ]] || exit 1
    done
    if [[ $XM_SOURCE == scheduled ]]; then
        phase=定时备份
        cb_scheduled || batch_add '定时备份失败' 1
    fi
    if [[ $DAILY_OS == true || $DAILY_AGH == true ]]; then phase=系统维护; batch_system; fi
    if [[ $DAILY_XRAY == true || $DAILY_GEO == true ]]; then phase=核心与规则; batch_xray_files; fi
    if [[ $DAILY_ACME == true ]]; then phase=证书检查; batch_acme; fi
    if [[ $DAILY_BARK == true ]]; then phase=Bark更新; batch_bark; fi
    if [[ -z $action && -z $details ]]; then sent=1; log '  跳过    所有项目已关闭'; exit 0; fi
    phase=应用更新
    if ((os_pending)) && ! os_job_step '同步磁盘' sync >>"$os_log" 2>&1; then
        os_pending=0
        batch_add '磁盘同步失败，取消重启' 1
    fi
    if ((os_pending)) && ! os_reboot_arm; then
        os_pending=0
        batch_add '引导目标异常或无法登记重启记录，取消整机重启' 1
    fi
    # 先核准本轮重启，避免把本应保留的待应用项记录成“随整机重启生效”。
    if ((os_pending)); then
        phase=重启前巡检
        if [[ $scope == daily ]]; then patrol_run; else patrol_run reboot; fi
        checked=1
        if ((PATROL_CRITICAL)); then
            os_pending=0
            apply_mode=hold
            os_reboot_finish cancel || batch_add '重启准备记录未清除，请核对内核状态' 1
            batch_add '关键服务巡检失败，取消整机重启' 1
        fi
    fi
    pre_apply_details=$details
    pre_apply_count=${#batch_kinds[@]}
    if [[ -n $action ]]; then batch_xray_apply "$apply_mode"; fi
    if [[ $scope == daily ]]; then
        phase=健康巡检
        if ((!checked)); then patrol_run; fi
        if ((PATROL_FAILED)); then failed=$((failed+1)); fi
    fi
    if ((failed)); then
        rc=2
        if ((completed)); then status=部分失败; else status=失败; fi
    elif ((os_pending)); then status=待应用
    elif batch_summary unchanged "$details"; then status=无变化
    fi
    if ((os_pending)); then reboot_result=requested; details+='，准备请求整机重启'
    elif [[ $DAILY_OS == true ]]; then reboot_result=none; details+='，不重启整机'; fi
    batch_notice "$status" "$details"
    if ((os_pending)); then
        if ! os_submit_reboot >>"$os_log" 2>&1; then
            details=${details%，准备请求整机重启}
            if ((deferred)); then
                os_pending=0 deferred=0
                details=$pre_apply_details
                batch_components=("${batch_components[@]:0:pre_apply_count}")
                batch_kinds=("${batch_kinds[@]:0:pre_apply_count}")
                batch_values=("${batch_values[@]:0:pre_apply_count}")
                # 再次核实 PID、运行状态与待处理证书，不启动已停用的服务。
                batch_xray_apply
                # 重启请求被拒后已单独补应用，更正通知必须反映补应用后的真实状态。
                if [[ $scope == daily ]]; then patrol_run; fi
            fi
            details+='，整机重启请求失败，请手动核对'
            reboot_result=failed
            batch_notice 部分失败 "$details" correction
            exit 2
        fi
    fi
    exit "$rc"
)
