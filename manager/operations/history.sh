# 磁盘证书单独检查。ACME 接管记录和实际 TLS 握手使用证书诊断菜单。
xm_service_report() {
    local xr ng state=0 listen=unchecked cert=unchecked domain light=0
    xr=$(systemctl is-active xray 2>/dev/null || :)
    if declare -F light_installed >/dev/null && light_installed; then light=1 ng=absent
    else ng=$(systemctl is-active nginx 2>/dev/null || :); fi
    xr=${xr:-unknown}
    ng=${ng:-unknown}
    if [[ -f $STATE_DIR/xray.removed ]] && xray_intentionally_absent; then
        # 分项卸载可以保留管理参数和分片。只检查仍在使用的站点与证书。
        if [[ $xr == inactive ]]; then xr=removed; listen=removed
        else state=2; listen=failed; fi
        if ((!light)) && retained_nginx; then
            if [[ $ng == active ]] && (patrol_ports nginx) >&2; then listen=nginx
            else listen=failed; state=2; fi
        fi
        if ((!light)) && retained_tls; then
            if domain=$(site_cert_domain) && cert_ready "$CERT_DIR" "$domain"; then cert=valid
            else cert=invalid; state=2; fi
        fi
    elif [[ -f $STATE_DIR/settings.json || -f $CONF/01_reality_vision_443.json ]]; then
        if ((light)); then cert=absent
        elif domain=$(jq -er '.DOMAIN | strings | select(length>0)' "$STATE_DIR/settings.json" 2>/dev/null) &&
            cert_ready "$CERT_DIR" "$domain"; then
            cert=valid
        else
            cert=invalid
            state=2
        fi
        if [[ $xr != active || ( $light == 0 && $ng != active ) ]]; then
            state=2
        elif [[ ! -f $STATE_DIR/settings.json || ! -f $CONF/01_reality_vision_443.json ]]; then
            listen=incomplete
            state=2
        elif xm_update_health >&2; then
            listen=ok
        else
            listen=failed
            state=2
        fi
    elif [[ $xr != active && $xr != inactive ]]; then
        state=2
    fi
    if [[ ${1:-} == menu ]]; then
        case $listen in
            ok) listen=正常 ;; nginx) listen='Nginx 正常' ;; removed) listen='Xray 已卸载' ;;
            incomplete) listen=配置不完整 ;; failed) listen=检查失败 ;; *) listen=未检查 ;;
        esac
        case $cert in valid) cert=有效 ;; invalid) cert='校验失败，请在 4 → 4 → 3 检查' ;; *) cert=未检查 ;; esac
        if ((light)); then ui_row '服务状态' "Xray $(service_badge xray "$xr")"
        else ui_row '服务状态' "Xray $(service_badge xray "$xr")" "Nginx $(service_badge nginx "$ng")"; fi
        ui_row '入口监听' "$listen"
        if ((!light)); then ui_row '磁盘证书' "$cert"; fi
        return "$state"
    fi
    if ((light)); then printf 'xray=%s listen=%s' "$xr" "$listen"
    else printf 'xray=%s nginx=%s listen=%s cert_disk=%s' "$xr" "$ng" "$listen" "$cert"; fi
    return "$state"
}

# 受管目录写入失败时，旧记录仍保留。在日志目录留一个无内容的故障标记，下一次成功后移除。
xm_result_store() {
    local file=$1 source=$2 flag=$LOG_LINK_DIR/$1${3:+.$3}.failed
    if [[ -s $source ]] && xm_install "$source" "$STATE_DIR/$file" 0600; then
        if [[ -e $flag || -L $flag ]]; then rm -f -- "$flag" || return 1; fi
        return 0
    fi
    # 连续失败也要刷新时间，避免更早的等锁超时记录盖过本次写入失败。
    (
        if [[ -f $flag && ! -L $flag ]]; then touch -h -- "$flag"
        else
            [[ ! -e $flag && ! -L $flag ]] || exit 1
            umask 077; set -C; : >"$flag"
        fi
    ) 2>/dev/null || log "维护记录和故障标记均无法写入，请检查磁盘和权限"
    return 1
}
xm_maintenance_result() {
    local operation=$1 outcome=$2 update_rc=$3 restart_status=$4 state=0 fields rc now summary other=scheduled
    fields=$(xm_service_report) || state=$?
    if [[ " $fields " == *' cert_disk=invalid '* ]]; then state=2; fi
    if [[ $restart_status == requested ]]; then
        if ((state)) && [[ $fields != *'listen=ok cert_disk=invalid'* ]]; then restart_status=failed
        else restart_status=ok; fi
    fi
    if [[ -v verified_restart ]]; then
        verified_restart=$restart_status
        if [[ $fields == *cert_disk=invalid* ]]; then verified_cert=invalid; fi
        if ((state)) && [[ $fields != *'listen=ok cert_disk=invalid'* ]]; then verified_service=failed; fi
    fi
    rc=$update_rc
    if [[ $state != 0 || $restart_status == failed || $restart_status == skipped ||
          $restart_status == pending || -n ${pending_error:-} ]]; then rc=2; fi
    now=$(TZ=Asia/Shanghai date -Is)
    summary="$now source=${XM_SOURCE:-manual} action=$operation update=$outcome update_rc=$update_rc restart=$restart_status $fields exit=$rc"
    # 原始字段写入结果文件，合并维护只展示一份可读摘要。
    if [[ -z ${batch_origin:-} && -z ${xm_manual_receipt:-} ]]; then log "$summary"; fi
    if [[ $fields == *cert_disk=invalid* ]]; then log "磁盘证书校验失败，请在菜单 4 检查证书"; fi
    if ((state && ! ${install_missing:-0})) && [[ $fields != *'listen=ok cert_disk=invalid'* ]]; then
        log "服务或监听检查异常，请手动核对服务状态和日志，未自动启动停用服务"
    fi
    if ! printf '%s\n' "$summary" > "$WORK/last"; then
        xm_result_store maintenance.last '' "${XM_SOURCE:-manual}" || xm_record_failed=1
    elif [[ -d $STATE_DIR ]]; then
        # 首行始终是本次结果。兼容单行记录，至多再保留一条另一来源的结果。
        if [[ ${XM_SOURCE:-manual} == scheduled ]]; then other=manual; fi
        if [[ -f $STATE_DIR/maintenance.last && ! -L $STATE_DIR/maintenance.last ]]; then
            awk -v src="source=$other" '
                $2==src && $1~/^[0-9-]+T[0-9:+Z-]+$/ && $NF~/^exit=[0-9]+$/ {print; exit}
            ' "$STATE_DIR/maintenance.last" >> "$WORK/last" || log "未能读取上一条维护结果"
        fi
        xm_result_store maintenance.last "$WORK/last" "${XM_SOURCE:-manual}" || xm_record_failed=1
    fi
    if [[ ${xm_record_failed:-0} == 1 ]]; then
        log "Xray 维护结果保存失败，请检查磁盘和权限"
        return 2
    fi
    return "$rc"
}

# 只展示本脚本的任务行，避免显示其他 root 作业的内容。
xm_daily_status() {
    local file=$1 unit=cron state hm next bj zone raw at schedule
    [[ ! -x /usr/sbin/crond ]] || unit=crond
    state=$(systemctl is-active "$unit" 2>/dev/null || :)
    daily_load || return 1
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        if [[ $state == active ]]; then ui_row '定时服务' '运行中' "$unit"
        else ui_row '定时服务' '未运行' "$unit"; fi
    fi
    # 项目缺失时仍显示历次执行结果，但不能按安装默认值推算下次任务。
    if [[ ! -e $STATE_DIR/daily.json ]]; then
        if daily_is_scheduled; then daily_missing_hint; return 1
        elif [[ $? != 1 ]]; then log '无法确认维护计划状态，请核对 crontab -l'; return 1; fi
        daily_verify show || return 1
        if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row '每日维护' '尚未设置' '请先在 5 → 3 启用所需项目'
        else log '每日维护  尚未设置，请先在 5 → 3 启用所需项目'; fi
        return 0
    fi
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        if ! daily_enabled; then ui_row '每日维护' '已停用'
        else
            local job_apps job_data
            job_apps=$(daily_items apps)
            job_data=$(daily_items data)
            if [[ -n $job_apps ]]; then ui_row '软件更新' "$job_apps"; fi
            if [[ -n $job_data ]]; then
                if [[ $DAILY_ACME == true ]]; then ui_row '规则与证书' "$job_data"
                else ui_row '规则更新' "$job_data"; fi
            fi
            if [[ $DAILY_OS == true ]]; then ui_row '系统重启' '仅在更新要求时执行'; fi
        fi
    elif ! daily_enabled; then log '每日维护  已关闭所有项目'
    else log "每日维护  $(daily_items)"; fi
    if ! daily_enabled; then
        if ! daily_verify show; then daily_off_warning; return 1; fi
        return 0
    fi
    if raw=$(daily_root_line); then
        if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row '任务位置' 'root crontab' 'crontab -l'
        else log "任务位置  root crontab（crontab -l）  $unit ${state:-未知}"; fi
        if [[ -e $file ]]; then log "请检查 $file 是否存在重复维护任务"; fi
    elif [[ $? == 2 ]]; then
        log '读取失败或存在多个同类任务，请核对 crontab -l'; return 1
    elif [[ -e $file && ! -L $file && -f $file ]] && xm_schedule_parse adopt <"$file" >/dev/null; then
        if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row '旧计划' "$file" '选择 5 → 3 → 2 合并'
        else log "旧计划  $file  $unit ${state:-未知}  选择 5 → 3 → 2 合并"; fi
        return 1
    else
        log '未找到有效的每日维护任务，请在 5 → 3 → 2 核对。'
        return 1
    fi
    # 文件中存在一行任务不代表 cron 能执行。异常时保留最近结果，不推算下次时间。
    if ! schedule=$(daily_verify next) || [[ -z $schedule ]]; then
        ui_warn '每日维护待核对，请在 5 → 3 → 2 检查计划。'
        return 1
    fi
    read -r at next <<<"$schedule"
    bj=$(TZ=Asia/Shanghai date -d "@$next" '+%F %H:%M')
    hm=$(env -u TZ date -d "@$next" +%H:%M)
    zone=$(env -u TZ date -d "@$next" +%z)
    if [[ ${bj##* } != "$at" ]]; then
        ui_warn "旧任务按服务器时间运行。请在 5 → 3 → 2 重新保存，以固定北京时间 $at。"
    fi
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        [[ $zone != +0000 ]] || zone=''
        ui_row '每日维护' "${bj##* } 北京时间" "服务器 $hm UTC$zone"
        ui_row '下次执行' "$bj" '北京时间'
        return 0
    fi
    if [[ $zone == +0000 ]]; then
        log "计划行（UTC） $raw"
    else
        log "计划行（服务器 UTC$zone） $raw"
        log "下次执行对应 UTC $(TZ=UTC date -d "@$next" '+%F %H:%M')"
    fi
    log "设定时间为北京时间 $at，下次计划 $bj（北京时间）"
    if [[ $state != active ]]; then log "定时服务未处于运行状态，任务可能无法按时执行。"; fi
}

# 按来源从结果文件和最近两份日志取最新记录，兼容仅有单行结果的部署。
xm_last_maintenance() {
    local source=$1 source_label=$2 file row stamp action update restart code epoch latest=-1 when result summary=''
    shift 2
    if [[ -f $LOG_LINK_DIR/maintenance.last.$source.failed ]]; then
        if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row "$source_label" '最近结果保存失败'
        else log "$source_label 最近结果保存失败，请检查维护日志"; fi
        return 0
    fi
    for file in "$@"; do
        [[ -f $file && -r $file ]] || continue
        row=$(awk -v src="source=$source" '
            $2==src && $1~/^[0-9-]+T[0-9:+Z-]+$/ {
                a=u=r="-"; e=""
                for (i=3;i<=NF;i++) {
                    if ($i~/^action=[a-z]+$/) a=substr($i,8)
                    if ($i~/^update=[a-z]+$/) u=substr($i,8)
                    if ($i~/^restart=[a-z]+$/) r=substr($i,9)
                    if ($i~/^exit=[0-9]+$/) e=substr($i,6)
                }
                if (e!="") last=$1" "a" "u" "r" "e
            }
            END {print last}' "$file" 2>/dev/null) || continue
        [[ -n $row ]] || continue
        epoch=$(date -d "${row%% *}" +%s 2>/dev/null) || continue
        ((epoch >= latest)) || continue
        read -r stamp action update restart code <<<"$row"
        latest=$epoch
        when=$(TZ=Asia/Shanghai date -d "@$epoch" '+%F %T')
        if [[ $update == partial ]]; then result=部分失败
        elif [[ $code != 0 || $update == failed || $update == interrupted ]]; then result=失败
        elif [[ $restart == deferred || $restart == pending ]]; then result=待应用
        elif [[ $update == unchanged && $restart == none ]]; then result=无变化
        else result=成功; fi
        case $action in all) action='核心及规则库';; core) action='核心';; geo) action='GeoIP 和 GeoSite';; esac
        case $update in
            updated) update='已更新';; unchanged) update='已是最新';; partial) update='部分更新';;
            failed) update='更新失败';; interrupted) update='执行中断';;
        esac
        case $restart in
            none) restart='未重启';; ok) restart='已重启';; failed) restart='重启失败';; skipped) restart='跳过重启';; deferred) restart='随整机重启生效';; pending) restart='待应用';;
        esac
        summary="北京时间 $when  $result（exit=$code）  $action $update，Xray $restart"
    done
    if [[ ${UI_VIEW:-0} != 1 ]]; then log "上次维护（$source_label source=$source）  ${summary:-暂无可查记录}"
    elif [[ -z $summary ]]; then ui_row "$source_label" '暂无记录'
    else
        if [[ $code != 0 ]]; then result+="（退出码 $code）"; fi
        ui_row "$source_label" "$when" "$result"
        ui_row '' "$action $update" "Xray $restart"
    fi
}

# 等锁超时没有独占权。独立记录只在比正式结果更新时生效。
daily_result_file() {
    local latest=$STATE_DIR/daily.last skipped=$LOG_LINK_DIR/daily.skipped
    if [[ -f $skipped && ! -L $skipped && -s $skipped && $skipped -nt $latest &&
          $skipped -nt $LOG_LINK_DIR/daily.last.failed ]]; then latest=$skipped; fi
    printf '%s' "$latest"
}
# daily.last 先于提交重启写入。只有本轮请求、启动变化和运行内核三者一致，才确认已生效。
# 仅读本机小文件，保留原始回执和防重复重启标记。旧记录或缺少目标时不推断。
xm_reboot_applied() {
    local file=$1 line=$2 marker=$STATE_DIR/reboot.target record target prior boot running
    [[ $file == "$STATE_DIR/daily.last" && -f $file && ! -L $file &&
       ! -e $LOG_LINK_DIR/daily.last.failed && ! -e /run/reboot-required &&
       -f $marker && ! -L $marker && ! $file -nt $marker && ! $STATE_DIR/os.last -nt $file ]] || return 1
    line=${line%%，巡检 *}
    line=${line%%，Bark 通知 *}
    [[ $line == '北京时间 '*'  待应用  '*，准备请求整机重启 ]] || return 1
    record=$(<"$marker") || return 1
    [[ $record =~ ^([0-9][A-Za-z0-9.+_~-]{1,120})\ ([a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12})\ submitted$ ]] || return 1
    target=${BASH_REMATCH[1]} prior=${BASH_REMATCH[2]}
    [[ $line == *"待加载内核 $target，"* ]] || return 1
    IFS= read -r running </proc/sys/kernel/osrelease || return 1
    boot=$(os_boot_id) || return 1
    [[ $running == "$target" && $boot != "$prior" ]]
}
job_status() {
    xm_job_status /root/log/update.log /etc/cron.d/xray-manager
}

xm_job_status() {
    local logfile=$1 file=${2:-/etc/cron.d/xray-manager}
    local current latest heading='最近执行' label='最近整机维护' schedule_rc=0 light=0 record='' applied=0
    if declare -F light_installed >/dev/null && light_installed; then light=1; fi
    # 计划错误往往正是上次维护失败的原因。保留错误码，仍展示回执、历史和当前状态。
    xm_daily_status "$file" || schedule_rc=$?
    latest=$(daily_result_file)
    if [[ -s $latest ]]; then
        IFS= read -r record <"$latest" || :
        if xm_reboot_applied "$latest" "$record" 2>/dev/null; then applied=1; fi
    fi
    if [[ $latest == "$STATE_DIR/daily.last" && -f $LOG_LINK_DIR/daily.last.failed ]]; then
        ui_warn '上次汇总或通知回执保存失败，请检查维护日志。'
        heading='最后保存的记录' label='最后保存的整机维护记录'
    fi
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        if ((!light)); then notify_status menu; fi
        ui_title "$heading · 北京时间"
        local item stamp receipt='' patrol=''
        local -a job_details=()
        if [[ $record == '北京时间 '* && $record == *'  '* ]]; then
            record=${record#北京时间 }
            stamp=${record%%  *}
            record=${record#*  }
            ui_row '整机维护' "$stamp" "${record%%  *}"
            if [[ $record == *'  '* ]]; then
                # 通知回执也会包含中文逗号，先按字段分开，再拆维护项目。
                record=${record#*  }
                if [[ $record == *'，巡检 '* ]]; then
                    patrol=${record#*，巡检 }
                    record=${record%%，巡检 *}
                fi
                if [[ $record == *'，Bark 通知 '* ]]; then
                    receipt=${record#*，Bark 通知 }
                    record=${record%%，Bark 通知 *}
                fi
                LC_ALL=C.UTF-8 IFS=， read -r -a job_details <<<"$record"
                for item in "${job_details[@]}"; do ui_row '' "$item"; done
                if [[ -n $receipt ]]; then ui_row 'Bark 通知' "$receipt"; fi
                if [[ -n $patrol ]]; then ui_row '巡检' "$patrol"; fi
            fi
        else ui_row '整机维护' "${record:-暂无记录}"; fi
        xm_last_maintenance scheduled 'Xray 定时' "$logfile.1" "$logfile" "$STATE_DIR/maintenance.last"
        xm_last_maintenance manual 'Xray 手动' "$logfile.1" "$logfile" "$STATE_DIR/maintenance.last"
        ui_title '当前状态'
        if ((applied)); then ui_row '内核更新' '整机重启后已生效'; fi
        xm_service_report menu || ui_warn '服务异常，请在 5 → 1 检查。'
        return "$schedule_rc"
    fi
    if [[ -n $record ]]; then log "$label  $record"; else log "暂无统一维护记录"; fi
    if ((applied)); then log '当前内核更新  整机重启后已生效'; fi
    xm_last_maintenance scheduled Xray定时 "$logfile.1" "$logfile" "$STATE_DIR/maintenance.last"
    xm_last_maintenance manual Xray手动 "$logfile.1" "$logfile" "$STATE_DIR/maintenance.last"
    if current=$(xm_service_report); then
        log "当前服务 $current"
    else
        log "当前服务异常 $current，请在菜单 5 → 1 检查"
    fi
    if [[ $current == *cert_disk=invalid* ]]; then log "磁盘证书校验失败，请在菜单 4 检查证书"; fi
    if ((!light)); then notify_status || return 1; fi
    return "$schedule_rc"
}
