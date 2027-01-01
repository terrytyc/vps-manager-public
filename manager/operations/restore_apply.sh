# 仅恢复组件时，只允许同步关联的受管端口。未启用 UFW 的机器维持原状。
restore_port() {
    local port=$1
    [[ $port =~ ^[1-9][0-9]{0,4}/(tcp|udp)$ && ${port%/*} -le 65535 ]] || return 1
    if [[ -n ${cb_host:-} ]] || ! type -P ufw >/dev/null; then
        ui_warn "未选择系统设置，未操作 UFW，请核对 $port。"
        return 0
    fi
    if [[ -z $restore_ufw_status ]]; then restore_ufw_status=$(LC_ALL=C ufw status) || return 1; fi
    if [[ $restore_ufw_status == 'Status: inactive'* ]]; then ui_warn "UFW 未开启，保持原状 $port"; return 0; fi
    [[ $restore_ufw_status == 'Status: active'* ]] || return 1
    case ",${CB_SVC[ports]:-}," in *",$port,"*) return 0 ;; esac
    CB_SVC[ports]="${CB_SVC[ports]:+${CB_SVC[ports]},}$port"
}
cb_preflight() {
    local target=$1 cb_host tmp cb_service_scope override=${UNIT%/*}/nginx.service.d/override.conf
    local f svc old new pair=0 item h3=0 restore_ufw_status=''
    local -a plan=()
    shift
    cb_service_scope=" $* "
    cb_host=$(cb_root) || return 1
    [[ -d $target && ! -L $target && $# -gt 0 ]] || return 1
    declare -gA CB_SVC=()
    declare -ga CB_SVC_PARAMS=()
    tmp=$(mktemp -d "$WORK/restore-check.XXXXXXXX") || return 1
    cb_svc_validate "$cb_host" "$target" "$tmp" "$cb_service_scope" || return 1
    if [[ -f $tmp/light/live-agh ]]; then CB_SVC[live_agh]=$(<"$tmp/light/live-agh") || return 1; fi
    if [[ -f $tmp/agh-tls ]]; then
        CB_SVC[agh_tls]=1
        CB_SVC[agh_host]=$(<"$tmp/agh-host") || return 1
    fi
    if [[ $cb_service_scope == *' system '* ]]; then
        mapfile -t CB_SVC_PARAMS <"$tmp/parameters" || return 1
        CB_SVC[ufw]=1
    fi
    if [[ $cb_service_scope == *' acme '* ]]; then
        CB_SVC[acme]=1
        if cb_svc_diff "$target$CERT_DIR/fullchain.crt" "$cb_host$CERT_DIR/fullchain.crt" ||
           cb_svc_diff "$target$CERT_DIR/private.key" "$cb_host$CERT_DIR/private.key"; then pair=1; fi
    fi
    if [[ $cb_service_scope == *' xray '* ]]; then
        if cb_svc_diff "$target$UNIT" "$cb_host$UNIT"; then CB_SVC[daemon]=1; CB_SVC[xray]=restart; fi
        if ! diff -qr -- "$target$CONF" "$cb_host$CONF" >/dev/null 2>&1; then CB_SVC[xray]=restart; fi
        old=$(jq -rc '[.P_VIS,.P_REAL,.P_TLS]' "$cb_host$STATE_DIR/settings.json" 2>/dev/null) || old=''
        new=$(jq -rc '[.P_VIS,.P_REAL,.P_TLS]' "$target$STATE_DIR/settings.json") || return 1
        if [[ $old == "$new" || ${restore_mode:-with-system} != with-system ]] &&
           ufw_h3_changed xray_h3 "$cb_host$CONF" "$target$CONF"; then h3=1; fi
        if [[ $old != "$new" ]] || ((h3)); then
            if [[ $old != "$new" ]]; then ui_row '独立端口' "${old:-未知} → $new"
            else ui_row '独立端口' 'TLS XHTTP 的 HTTP/3 监听将变化'; fi
            if [[ ${restore_mode:-with-system} == with-system ]]; then
                CB_SVC[ufw]=1
            else
                local number columns
                columns=$(jq -nr --argjson h3 "$h3" --argjson a "${old:-[]}" --argjson b "$new" '
                    ($a, ($b | select(.!=$a))) | to_entries[] | select(.value!=null and .value!="0") |
                    select($a[.key]!=$b[.key] or (.key==2 and $h3==1)) |
                    (if $a[.key]!=$b[.key] then .value+"/tcp" else empty end),
                    (if .key==2 then .value+"/udp" else empty end)') || return 1
                while read -r number; do
                    if [[ -n $number ]]; then restore_port "$number" || return 1; fi
                done <<<"$columns"
            fi
        fi
    fi
    if ((pair)); then
        CB_SVC[pair]=1
        CB_SVC[nginx]=reload
        f=$cb_host$CONF
        if [[ $cb_service_scope == *' xray '* ]]; then f=$target$CONF; fi
        if [[ -f $f/06_tls_xhttp_standalone.json ]] && ! cb_xray_removed "$cb_host"; then CB_SVC[xray]=restart; fi
        if [[ ${CB_SVC[agh_tls]:-} ]]; then CB_SVC[AdGuardHome]=restart; fi
        log '  证书将变更，仅重新加载运行中且引用该证书的服务。'
    fi
    if [[ $cb_service_scope == *' nginx '* ]]; then
        if cb_svc_diff "$target$NG_MAIN" "$cb_host$NG_MAIN" || cb_svc_diff "$target$SITE" "$cb_host$SITE"; then
            CB_SVC[nginx]=reload
        fi
        if ufw_h3_changed site_h3 "$cb_host$SITE" "$target$SITE"; then
            if [[ ${restore_mode:-with-system} == with-system ]]; then CB_SVC[ufw]=1
            else restore_port 443/udp || return 1; fi
        fi
        # 组合恢复中，即使所选系统备份没有文件变化，反代增删仍会改变应放行的端口。
        if cb_svc_diff "$target$BARK_SITE" "$cb_host$BARK_SITE"; then
            CB_SVC[nginx]=reload
            if BARK_SITE=$target$BARK_SITE managed_bark || BARK_SITE=$cb_host$BARK_SITE managed_bark; then
                if [[ ${restore_mode:-with-system} == with-system ]]; then CB_SVC[ufw]=1
                else restore_port 65432/tcp || return 1; fi
            fi
        fi
        if cb_svc_diff "$target$override" "$cb_host$override"; then CB_SVC[daemon]=1; CB_SVC[nginx]=restart; fi
    fi
    if [[ $cb_service_scope == *' agh '* ]]; then
        if [[ -e $target$AGH_UNIT ]] && cb_svc_diff "$target$AGH_UNIT" "$cb_host$AGH_UNIT"; then CB_SVC[daemon]=1; fi
        CB_SVC[AdGuardHome]=pause
        if [[ -f $tmp/agh-users ]]; then
            CB_SVC[users]=1
            log '  AdGuard Home 账号设置将由恢复点替换。'
        fi
    fi
    if [[ $cb_service_scope == *' bark '* ]]; then
        # 仅通知参数变更时，归档引擎不会替换注册库，服务可以保持运行。
        if [[ -f ${target%/*}/plan.json ]] &&
           jq -e '.diff.bark==["etc/xray/manager/notify.json"]' "${target%/*}/plan.json" >/dev/null; then
            log '  仅恢复 Bark 通知设置，设备注册库保持不变。'
        else
            if [[ -e $target$BARK_UNIT ]] && cb_svc_diff "$target$BARK_UNIT" "$cb_host$BARK_UNIT"; then CB_SVC[daemon]=1; fi
            CB_SVC[$BARK_SERVICE]=pause
            log '  将替换 Bark 设备注册库，请确认所选时间。'
        fi
    fi
    for svc in xray nginx AdGuardHome "$BARK_SERVICE"; do
        [[ -n ${CB_SVC[$svc]:-} ]] || continue
        if ! systemctl is-active --quiet "$svc"; then
            # 发布前中断后，区分上次尝试暂停的服务和原本就停用的服务。
            if [[ ${replan:-0} == 1 && ${CB_SVC[$svc]} == pause ]] &&
               jq -e --arg svc "$svc" '.services[$svc]=="pause"' "${target%/*}/pending" >/dev/null; then
                jq -e --arg svc "$svc" '(.pausing // []) | index($svc)!=null' "${target%/*}/pending" >/dev/null ||
                    { log "$svc 当前已停用，无法确认由上次恢复暂停，未自动启动。如需继续，请先手动启动该服务，再按原范围重试。"; return 1; }
                CB_SVC[resume_$svc]=1
                plan+=("$svc 上次暂停 → 恢复后启动")
                continue
            fi
            if [[ $svc == AdGuardHome && -f $tmp/light/agh-impact ]]; then
                if [[ $(<"$tmp/light/agh-impact") == shared ]]; then
                    ui_warn 'AdGuard Home 将保持停用，请核对 Xray 的备用 DNS。'
                else
                    log 'Xray DNS 依赖本机 AdGuard Home，恢复后该服务仍将停用。请先启动服务或改选含可用备用 DNS 的恢复点。'
                    return 1
                fi
            fi
            CB_SVC[$svc]=inactive; plan+=("$svc 未运行 → 保持停用")
        else
            case ${CB_SVC[$svc]} in
                reload) plan+=("$svc 运行中 → 重载") ;;
                pause) plan+=("$svc 运行中 → 先停服务，写入后启动") ;;
                *) plan+=("$svc 运行中 → 重启") ;;
            esac
        fi
    done
    if [[ -n ${CB_SVC[ports]:-} ]]; then ui_row 防火墙 "仅同步关联的受管规则  ${CB_SVC[ports]}"; fi
    if ((${#plan[@]})); then
        for item in "${plan[@]}"; do ui_row '服务计划' "$item"; done
    else ui_row '服务计划' '无需重启'; fi
    if [[ ${CB_SVC[ufw]:-} ]]; then log '  若已启用 UFW，按当前 SSH 及服务端口同步受管放行规则，保留其他规则。'; fi
    if ((${#CB_SVC_PARAMS[@]})); then ui_row '内核参数' "应用 ${#CB_SVC_PARAMS[@]} 项受管设置"; fi
    CB_SVC[cb_service_scope]=$cb_service_scope
}
cb_quiesce() {
    local svc
    [[ ${CB_SVC[cb_service_scope]:-} == " $* " ]] || return 1
    for svc in xray nginx AdGuardHome "$BARK_SERVICE"; do
        [[ -n ${CB_SVC[$svc]:-} ]] || continue
        if systemctl is-active --quiet "$svc"; then
            [[ ${CB_SVC[$svc]} != inactive && ! ${CB_SVC[resume_$svc]:-} ]] || { log "$svc 已启动，请重新预览。"; return 1; }
        else
            [[ ${CB_SVC[$svc]} == inactive || ${CB_SVC[resume_$svc]:-} ]] || { log "$svc 已停止，请重新预览。"; return 1; }
        fi
    done
    for svc in "$BARK_SERVICE" AdGuardHome; do
        if [[ ${CB_SVC[resume_$svc]:-} ]]; then CB_SVC[stopped_$svc]=1; fi
    done
    for svc in "$BARK_SERVICE" AdGuardHome; do
        [[ ${CB_SVC[$svc]:-} == pause ]] || continue
        [[ ! ${CB_SVC[stopped_$svc]:-} ]] || continue
        # 在发出 stop 前持久化意图，避免请求已生效但进程中断时丢失运行状态。
        if [[ -n ${pending:-} ]]; then
            cb_pending_update --arg svc "$svc" '.pausing = ((.pausing // []) + [$svc] | unique)' || return 1
        fi
        CB_SVC[stopped_$svc]=1
        systemctl stop "$svc" || return 1
    done
}
# 无论后续写入是否成功，均只重新启动本次暂停的服务。可重复调用。
cb_resume() {
    local svc failed=0
    if ! declare -p CB_SVC >/dev/null 2>&1; then return 0; fi
    local pending=${CB_SVC[prepare_record]:-}
    # 归档进程被单独强杀时 shell 仍会执行 EXIT，不能让服务写入半套文件。
    if [[ $pending ]] && ! jq -e '.phase=="preparing" and (has("publishing")|not)' "$pending" >/dev/null; then
        log '文件发布尚待核对，已暂停的服务暂不启动，请按原范围重试恢复。'
        return 1
    fi
    for svc in AdGuardHome "$BARK_SERVICE"; do
        [[ ${CB_SVC[stopped_$svc]:-} ]] || continue
        if [[ $svc == AdGuardHome && ${CB_SVC[agh_check_pending]:-} ]]; then failed=1; continue; fi
        if systemctl is-active --quiet "$svc" || { systemctl start "$svc" && systemctl is-active --quiet "$svc"; }; then
            CB_SVC[stopped_$svc]=''
            # 只撤销已确认运行的服务，保留仍需启动的同批服务。
            if [[ $pending ]] && ! cb_pending_update --arg svc "$svc" '
                .pausing = ((.pausing // []) - [$svc]) | if .pausing==[] then del(.pausing) else . end'; then
                log "$svc 已运行，但暂停记录未清除。请核对备份目录并保持服务运行，再按原范围重试。"
                failed=1
            fi
        else log "$svc 启动失败，请核对服务状态。"; failed=1; fi
    done
    return "$failed"
}
# systemd 报告 active 时端口可能尚未就绪。只核对当前 Xray 进程，允许 Nginx 保持停用。
cb_xray_listeners() (
    local CONF=$1$CONF SITE=$1$SITE pid attempt detail
    read_state "$1$STATE_DIR/settings.json" || exit 1
    pid=$(systemctl show -p MainPID --value xray) && [[ $pid =~ ^[1-9][0-9]*$ ]] || die '无法确认 Xray 主进程。'
    for attempt in {1..6}; do
        if detail=$(health "$pid" 2>&1); then
            [[ $(systemctl show -p MainPID --value xray) == "$pid" ]] || die '监听核验期间 Xray 主进程已变化。'
            exit 0
        fi
        if ((attempt<6)); then sleep 0.5; fi
    done
    log "${detail:-Xray 监听核验失败。}"
    exit 1
)
cb_activate() {
    local svc cb_host key value line detached=0 users
    local -a stamps=()
    [[ ${CB_SVC[cb_service_scope]:-} == " $* " ]] || return 1
    cb_host=$(cb_root) || return 1
    if [[ ${CB_SVC[daemon]:-} ]]; then systemctl daemon-reload || return 1; fi
    if [[ ${CB_SVC[cb_service_scope]} != *' xray '* ]] && cb_xray_removed "$cb_host"; then detached=1; fi
    if [[ ${CB_SVC[acme]:-} ]]; then
        if ((detached)); then
            # 归档不含本机续期锁。只补锁文件，不再授予已卸载的程序读取权限。
            local lock=$cb_host$CERT_DIR/.acme/reload.lock
            [[ -d ${lock%/*} && ! -L ${lock%/*} && ! -L $lock && ( ! -e $lock || -f $lock ) ]] || return 1
            (umask 077; : >>"$lock") || return 1
        else
            ensure_xray_cert_access || return 1
        fi
    fi
    # 证书备份只携带内容与模式。即使叶证书未变，替换过的目录也需要重新授权。
    if [[ -z $cb_host && ( ${CB_SVC[cb_service_scope]} == *' agh '* || ${CB_SVC[agh_tls]:-} ) ]]; then
        agh_guard_unit || return 1
        if [[ ${CB_SVC[cb_service_scope]} == *' agh '* ]]; then agh_fix_permissions || return 1; fi
        if [[ ${CB_SVC[agh_tls]:-} ]]; then agh_ensure_cert_access || return 1
        elif [[ ${MODE:-full} != light ]]; then agh_release_cert_access || return 1; fi
        agh_check_as_user "$AGH_BIN" "$AGH_CONF" || { log 'AdGuard Home 恢复后服务账号无法通过配置校验。'; return 1; }
    fi
    CB_SVC[agh_check_pending]=''
    if [[ ${CB_SVC[users]:-} && -f $cb_host$STATE_DIR/agh-initial.txt && ! -L $cb_host$STATE_DIR/agh-initial.txt ]]; then
        rm -f -- "$cb_host$STATE_DIR/agh-initial.txt" || return 1
    fi
    cb_resume || return 1
    local DOMAIN='' P_TLS=''
    for svc in nginx xray AdGuardHome "$BARK_SERVICE"; do
        case ${CB_SVC[$svc]:-} in
            ''|inactive) continue ;;
            pause|verify) ;;
            restart|reload|start)
                if [[ ${CB_SVC[$svc]} != start ]]; then systemctl is-active --quiet "$svc" || return 1; fi
                if [[ $svc == nginx ]]; then nginx_check || return 1; fi
                systemctl "${CB_SVC[$svc]}" "$svc" || return 1 ;;
            *) return 1 ;;
        esac
        systemctl is-active --quiet "$svc" || return 1
        case $svc in
            xray|nginx)
                # 进程已运行、磁盘摘要未变都不能证明重载成功。先核对实际监听，再记录应用进度。
                if [[ $svc == xray ]]; then cb_xray_listeners "$cb_host" || return 1; fi
                if [[ -z $DOMAIN ]]; then
                    if ((detached)); then
                        DOMAIN=$(SITE=$cb_host$SITE CERT_DIR=$cb_host$CERT_DIR site_cert_domain) || return 1
                    else
                        DOMAIN=$(jq -er '.DOMAIN' "$cb_host$STATE_DIR/settings.json") || return 1
                        P_TLS=$(jq -er '.P_TLS' "$cb_host$STATE_DIR/settings.json") || return 1
                    fi
                fi
                if [[ $svc == nginx ]]; then
                    users=$(nginx_cert_users) || return 1
                    if [[ $users == @nginx* ]]; then cert_live_check "$users" "$DOMAIN" || return 1
                    elif [[ -e $BARK_SITE || -L $BARK_SITE ]] || ! retained_http_only; then
                        log 'Nginx 未引用受管证书。'; return 1
                    fi
                elif [[ $P_TLS != 0 ]]; then
                    cert_live_check $'@xray\n@port='"$P_TLS $DOMAIN" "$DOMAIN" || return 1
                fi
                if [[ ${MODE:-full} != light ]]; then stamps+=("$svc"); fi
                if [[ ${CB_SVC[$svc]} != verify ]]; then
                    cb_service_done "$svc" || log "  $svc 运行正常，但未能记录进度。重试时可能再次应用。"
                fi ;;
            AdGuardHome)
                # TLS 关闭时从已发布的配置选择探针域名，不能把探针域名记为证书使用者。
                AGH_CONF=$cb_host$AGH_CONF STATE_DIR=$cb_host$STATE_DIR SITE=$cb_host$SITE CERT_DIR=$cb_host$CERT_DIR \
                    UNIT=$cb_host$UNIT XRAY=$cb_host$XRAY agh_wait_configured "${CB_SVC[agh_host]:-}" || return 1
                if [[ -z $cb_host ]]; then agh_runtime_check || return 1; fi
                if [[ ${CB_SVC[agh_tls]:-} ]]; then
                    users=$(agh_cert_users) && [[ $users == @agh* ]] || return 1
                    cert_live_check "$users" "${CB_SVC[agh_host]}" || return 1
                    if [[ -z $DOMAIN ]]; then DOMAIN=${CB_SVC[agh_host]}; fi
                    stamps+=(agh)
                fi ;;
            "$BARK_SERVICE") bark_wait || return 1 ;;
        esac
    done
    if [[ -n ${CB_SVC[ufw]:-} ]]; then (firewall_sync existing) || return 1
    elif [[ -n ${CB_SVC[ports]:-} ]]; then (firewall_sync existing linked "${CB_SVC[ports]}") || return 1; fi
    for line in "${CB_SVC_PARAMS[@]}"; do
        read -r key value <<<"$line"
        tuning_set "$key" "$value" || { log "内核未接受 $key，请核对调优配置。"; return 1; }
    done
    if ((${#stamps[@]})) && [[ -s $cb_host$CERT_DIR/.acme/active ]]; then
        cert_stamps sync "${stamps[@]}" || return 1
    fi
    return 0
}
