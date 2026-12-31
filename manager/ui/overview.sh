service_display_state() {
    local state rc=0
    state=$(systemctl is-active "$1" 2>/dev/null) || rc=$?
    if ((rc)) && [[ $state != inactive && $state != failed && $state != activating && $state != deactivating ]]; then
        state=unknown
    fi
    if [[ $1 == AdGuardHome && $state == inactive ]] && service_paused AdGuardHome; then state=paused; fi
    printf '%s' "${state:-unknown}"
}
service_badge() {
    local state=${2:-}
    if [[ -z $state ]]; then state=$(service_display_state "$1"); fi
    if [[ $1 == xray && $state == inactive ]] && xray_intentionally_absent; then state=removed; fi
    service_state_badge "$state"
}
service_state_badge() {
    local state=$1
    case $state in
        active) ui_color 32 '● 运行中' ;;
        paused) ui_color 33 '○ 临时停止' ;;
        removed) ui_color 33 '○ 已卸载' ;;
        failed) ui_color 31 '● 运行失败' ;;
        inactive) ui_color 33 '○ 未运行' ;;
        unknown) ui_color 33 '○ 未知' ;;
        *) ui_color 33 "○ ${state:-未知}" ;;
    esac
}
ui_component() {
    printf '  '
    ui_pad "$1" 14
    local col=12
    if [[ -n ${3:-} ]]; then ui_pad "$2" "$col"; printf '%s\n' "$3"
    else printf '%s\n' "$2"; fi
}
# 概览只读取一次管理参数，域名或端口无效不妨碍展示其余字段。
overview_settings() {
    jq -er '[(if .version==2 and .MODE=="light" then 1 else 0 end),
        ((.DOMAIN | strings | select(test("^[A-Za-z0-9.-]{1,253}$"))) // "读取失败"),
        ((.SERVER_IP | strings | select(test("^[0-9A-Fa-f:.]{2,45}$"))) // "待核对"),
        ((try ([.P_VIS,.P_REAL,.P_TLS] | map(tonumber) |
            select(all(.[]; .>=0 and .<=65535 and .==floor)) | join(" "))) // "")] | @tsv' "$1" 2>/dev/null
}
# 只取一次监听快照，按进程和实际依赖计数。完整 TLS/配置检查由 --health 执行。
ui_entry_status() {
    local ports=$1 snapshot tls_port=${1##* } shared=0 direct=0 proxy=0 light=${2:-0}
    [[ -n $ports ]] || return 1
    if ((light)); then
        [[ $tls_port == 0 ]] || return 1
    else
        if site_h3 "$SITE"; then shared=1; fi
        if tls_proxy_layout "$CONF" "$SITE" "$tls_port"; then proxy=1; fi
        if xray_h3 "$CONF" "$tls_port"; then direct=1; fi
    fi
    snapshot=$(ss -H -lntup 2>/dev/null) || return 1
    awk -v ports="$ports" -v shared="$shared" -v direct="$direct" -v proxy="$proxy" -v light="$light" '
        $1=="udp" && $2=="UNCONN" {
            n=$5; sub(/^.*:/,"",n)
            if (index($0,"\"xray\"")) ux[n]=1
            if (index($0,"\"nginx\"")) un[n]=1
        }
        $1=="tcp" && $2=="LISTEN" {
            n=$5; sub(/^.*:/,"",n)
            if (index($0,"\"xray\"")) x[n]=1
            if (index($0,"\"nginx\"")) ng[n]=1
        }
        END {
            if (split(ports,p)!=3) exit 1
            if (light) {
                ok=x[443]+0
                total=1
            } else {
                front=x[443] && ng[8444]
                ok=front+(front && x[18081])+(front && x[18082] && (!shared || un[443]))
                total=3
            }
            for (i=1;i<=2;i++) if (p[i]>0) {
                total++
                if (x[p[i]] && (light || ng[8443])) ok++
            }
            if (p[3]>0) {
                total++
                tls=proxy ? (ng[p[3]] && x[18083]) : x[p[3]]
                if (tls && (!direct || ux[p[3]])) ok++
            }
            printf "%d/%d %s",ok,total,(ok==total?"已监听":"待检查")
        }' <<<"$snapshot"
}
ui_last_maintenance() {
    local line='' file result
    file=$(daily_result_file)
    if [[ $file == "$STATE_DIR/daily.last" && -f $LOG_LINK_DIR/daily.last.failed ]]; then printf '记录保存失败'; return; fi
    if [[ ! -s $file ]]; then printf '暂无'; return; fi
    IFS= read -r line <"$file" || :
    if [[ $line =~ ^北京时间[[:space:]]+[0-9]{4}-([0-9]{2}-[0-9]{2})[[:space:]]+([0-9]{2}:[0-9]{2}):[0-9]{2}[[:space:]]+(部分失败|失败|无变化|待应用|成功)([[:space:]]|$) ]]; then
        if ((${UI_COLS:-80}>=51)); then printf '%s ' "${BASH_REMATCH[1]}"; fi
        printf '%s ' "${BASH_REMATCH[2]}"
        result=${BASH_REMATCH[3]}
        if [[ $result == 待应用 ]] && xm_reboot_applied "$file" "$line" 2>/dev/null; then result=已生效; fi
        printf '%s' "$result"
    else printf '待核对'; fi
}
ui_backup_brief() {
    # 由存储层区分目录尚未创建与路径异常，概览不解包归档。
    cb_engine overview 2>/dev/null
}
# 发行版和构建渠道可能在版本号后附加括号说明。
nginx_display_version() {
    local text
    text=$(nginx -v 2>&1) || return 1
    [[ $text =~ nginx[[:space:]]version:[[:space:]]+nginx/([0-9]+([.][0-9]+)+[a-zA-Z0-9._+~-]*)([[:space:]]|$) ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}
agh_display_version() {
    local text
    text=$("$1" --version 2>&1) || return 1
    [[ $text =~ (^|version[[:space:]]+)(v?[0-9]+[.][0-9]+[.][0-9]+[a-zA-Z0-9._+~-]*)([[:space:]]|$) ]] || return 1
    printf '%s' "${BASH_REMATCH[2]}"
}
# 调用方提供 local -A OVERVIEW。只保留无颜色、与终端尺寸无关的可展示字段。
overview_collect() {
    local xr='' ng='' ac='' av='' geo='无数据' at expiry='' domain='未部署' listeners='未部署' backups
    local settings=$STATE_DIR/settings.json crt=$CERT_DIR/fullchain.crt ac_state=absent xray_state key light=0
    local DAILY_OS DAILY_AGH DAILY_XRAY DAILY_GEO DAILY_ACME DAILY_BARK
    OVERVIEW=()
    if [[ -x $XRAY ]]; then xr=$("$XRAY" version 2>/dev/null | awk 'NR==1{print $2}') || xr=''; fi
    xray_state=$(service_display_state xray)
    local row host=读取失败 ip ports=''
    if [[ -s $settings && ! -L $settings ]] && row=$(overview_settings "$settings"); then
        read -r light host ip ports <<<"$row"
    fi
    if ((light)); then
        OVERVIEW[mode]=light OVERVIEW[nginx_state]=unknown OVERVIEW[server_ip]=$ip
    else
        if command -v nginx >/dev/null; then ng=$(nginx_display_version) || ng=''; fi
        OVERVIEW[nginx_state]=$(service_display_state nginx)
    fi
    if [[ -x $AGH_BIN ]]; then av=$(agh_display_version "$AGH_BIN") || av=''; fi
    if ((light)) && ! patrol_agh_expected; then OVERVIEW[agh_state]=absent
    else OVERVIEW[agh_state]=$(service_display_state AdGuardHome); fi
    stack_badges_collect
    local schedule_ready=0
    if at=$(daily_checked_time inspect); then
        if [[ $at =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then schedule_ready=1; else at='待核对'; fi
    else
        case $? in
            1) at='未启用' ;;
            3) at='待核对'; schedule_ready=1 ;;
            *) at='待核对' ;;
        esac
    fi
    if ((!light)) && [[ -x $ACME ]]; then
        ac=$(awk -F= '/^VER=/{gsub(/[^0-9.]/,"",$2); print $2; exit}' "$ACME") || ac=''
        ac_state=unknown
        if [[ -s $CERT_DIR/.acme/active ]] && daily_load >/dev/null 2>&1; then
            if [[ ${DAILY_ACME:-} == false ]]; then ac_state=disabled
            elif ((schedule_ready)) && [[ ${DAILY_ACME:-} == true ]]; then ac_state=active; fi
        fi
    fi
    if xray_intentionally_absent; then
        if [[ $xray_state == inactive ]]; then xray_state=removed; listeners='Xray 已卸载'
        else listeners='Xray 卸载状态异常'; fi
        if ((!light)); then domain=$(site_cert_domain 2>/dev/null) || domain=未部署; fi
    elif [[ -s $settings && -s $CONF/01_reality_vision_443.json ]]; then
        domain=$host
        listeners=$(ui_entry_status "$ports" "$light") || listeners=待核对
    elif [[ -e $settings || -e $CONF/01_reality_vision_443.json ]]; then
        domain=配置不完整; listeners=待核对
    fi
    if [[ -s $SHARE/geo_ver.txt ]]; then
        geo=$(<"$SHARE/geo_ver.txt") || geo=待核对
        [[ ${#geo} -le 64 && $geo =~ ^v?[0-9]+([.][0-9]+)*$ ]] || geo=待核对
    fi
    if ((!light)) && [[ -s $crt ]]; then expiry=$(cert_expiry_epoch) || expiry=error; fi
    backups=$(ui_backup_brief) || backups=待核对
    if [[ -z $backups || ${#backups} -gt 64 ]]; then backups=待核对; fi
    OVERVIEW[xray_state]=$xray_state OVERVIEW[xray_version]=$xr OVERVIEW[nginx_version]=$ng
    OVERVIEW[agh_version]=$av OVERVIEW[acme_state]=$ac_state OVERVIEW[acme_version]=$ac
    OVERVIEW[domain]=$domain OVERVIEW[listeners]=$listeners OVERVIEW[geo]=$geo
    OVERVIEW[daily]=$at OVERVIEW[expiry]=$expiry OVERVIEW[backups]=$backups
    for key in xray_version nginx_version agh_version bark_version acme_version; do
        [[ ${#OVERVIEW[$key]} -le 64 && ${OVERVIEW[$key]} =~ ^v?[0-9][A-Za-z0-9.+_~-]*$ ]] || OVERVIEW[$key]=''
    done
    for key in xray_state nginx_state agh_state bark_state; do
        case $key:${OVERVIEW[$key]} in
            *:active|*:inactive|*:failed|*:activating|*:deactivating|*:reloading|*:refreshing|*:maintenance|*:unknown|\
            xray_state:removed|agh_state:paused|agh_state:absent|bark_state:paused|bark_state:missing|bark_state:unmanaged|bark_state:absent|bark_state:unhealthy) ;;
            *) OVERVIEW[$key]=unknown ;;
        esac
    done
    for key in "${!OVERVIEW[@]}"; do
        if [[ ${OVERVIEW[$key]} =~ [[:cntrl:]] ]]; then OVERVIEW[$key]=待核对; fi
    done
}
overview_pending() {
    local callbacks
    if initial_pending; then printf '%s\n' "$(initial_status)"; fi
    if config_apply_pending; then printf '%s\n' "$(config_apply_status)"; fi
    if [[ -e $STATE_DIR/xray.pending-update || -L $STATE_DIR/xray.pending-update ]] && ! xray_intentionally_absent; then
        case $(xray_update_state) in
            core) printf '  Xray 更新待生效\n' ;;
            geo) printf '  Geo 更新待生效\n' ;;
            both) printf '  Xray 与 Geo 更新待生效\n' ;;
            restarted) : ;;
            *) printf '  Xray 更新记录待核对\n' ;;
        esac
    fi
    if [[ ${OVERVIEW[mode]:-full} != light && -d $CERT_DIR/.acme ]]; then
        callbacks=$(cert_pending_services)
        if [[ -n $callbacks ]]; then printf '  %s 证书回调待重试\n' "$callbacks"; fi
    fi
}
overview_render() {
    local UI_LABEL_WIDTH=10 hint=${2:-} acinfo expiry='' recent light=0 heading=组件状态
    local domain=${OVERVIEW[domain]:-待核对} listeners=${OVERVIEW[listeners]:-待核对}
    local at=${OVERVIEW[daily]:-待核对} geo=${OVERVIEW[geo]:-待核对} backups=${OVERVIEW[backups]:-待核对}
    if [[ ${OVERVIEW[mode]:-full} == light ]]; then light=1 heading='轻量模式'; fi
    if ((${UI_ROWS:-24}>=25)); then
        ui_title "$heading${hint:+  $hint}" "${1:-}"
        hint=''
    fi
    # 版本随正在运行的脚本交付，不读旧缓存或访问网络。
    if (("${UI_ROWS:-24}"<=24 && "${UI_COLS:-80}">=58)); then
        # 矮屏借用 UFW 右侧空栏，保留原有的两行实时网速。
        hint="${hint:+$hint   }管理脚本  $SCRIPT_VERSION"
    else
        ui_component '管理脚本' '当前版本' "$SCRIPT_VERSION"
    fi
    ui_component Xray "$(service_state_badge "${OVERVIEW[xray_state]:-unknown}")" "${OVERVIEW[xray_version]:-}"
    if ((!light)); then ui_component Nginx "$(service_state_badge "${OVERVIEW[nginx_state]:-unknown}")" "${OVERVIEW[nginx_version]:-}"; fi
    if [[ ${OVERVIEW[agh_state]:-} != absent ]]; then
        ui_component "AdGuard Home" "$(service_state_badge "${OVERVIEW[agh_state]:-unknown}")" "${OVERVIEW[agh_version]:-}"
    fi
    stack_badges "$hint"
    if ((!light)); then
        case ${OVERVIEW[acme_state]:-} in
            active) acinfo=$(ui_color 32 '● 自动续期') ;;
            disabled) acinfo=$(ui_color 33 '○ 续期关闭') ;;
            absent) acinfo=$(ui_color 33 '○ 未安装') ;;
            *) acinfo=$(ui_color 33 '○ 待核对') ;;
        esac
        ui_component acme.sh "$acinfo" "${OVERVIEW[acme_version]:-}"
        if [[ ! ${OVERVIEW[expiry]+set} ]]; then expiry=待核对
        elif [[ -n ${OVERVIEW[expiry]} ]]; then expiry=$(cert_expiry_text "${OVERVIEW[expiry]}") || expiry=无效; fi
    fi
    if [[ $at == ??:?? ]]; then at+="（北京时间）"; fi
    recent=$(ui_last_maintenance) || recent=待核对
    if ((${UI_ROWS:-24}>=31)); then ui_title 运行概览
    elif ((${UI_ROWS:-24}>=28)); then printf '\n'; fi
    if ((${UI_COLS:-80}>=68)); then
        UI_LABEL_WIDTH=14
        if ((light)); then
            ui_row '服务器 IP' "${OVERVIEW[server_ip]:-待核对}" "入口 $listeners"
            ui_row 'REALITY 目标' "$domain"
        else
            printf '  '; ui_pad 域名 14; ui_pad "$domain" 21; printf '入口  %s\n' "$listeners"
            ui_row 证书到期 "${expiry:-未检测到有效日期}"
        fi
        printf '  '; ui_pad 每日维护 14; ui_pad "$at" 21; printf 'Geo   %s\n' "$geo"
        printf '  '; ui_pad 最近维护 14; ui_pad "$recent" 21; printf '恢复点  %s\n' "$backups"
    else
        UI_LABEL_WIDTH=6
        expiry=${expiry/ 北京时间，剩余 / 北京  余 }
        expiry=${expiry/ 北京时间，已过期/ 北京  已过期}
        at=${at/（北京时间）/ 北京}
        if ((${UI_COLS:-80}<51)); then
            listeners=${listeners/ 已监听/}
            backups=${backups// /}
        fi
        if ((light)); then
            ui_row IP "${OVERVIEW[server_ip]:-待核对}" "入口 $listeners"
            ui_row 目标 "$domain"
        else
            ui_row 域名 "$domain" "入口 $listeners"
            ui_row 证书 "${expiry:-未检测到有效日期}"
        fi
        ui_row 维护 "$at" "最近 $recent"
        ui_row 恢复点 "$backups" "Geo $geo"
    fi
    overview_pending
}
ui_overview() {
    local OVERVIEW_STARTED=''
    local -A OVERVIEW=()
    if [[ ${OVERVIEW_SAVE_LIVE:-0} == 1 ]]; then
        OVERVIEW_STARTED=$(overview_begin "$STATE_DIR") || OVERVIEW_STARTED=''
    fi
    overview_collect || return 1
    if [[ -n $OVERVIEW_STARTED ]]; then overview_store || :; fi
    overview_render "${1:-}"
}
