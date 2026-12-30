show_plan() {
    local UI_LABEL_WIDTH=16
    if is_light; then
        ui_row 服务器地址 "$SERVER_IP" >&2
        ui_row 'REALITY 目标' "$DOMAIN:443" >&2
        ui_row 主入口 '443  REALITY + Vision' >&2
    else
        ui_row 域名 "$DOMAIN" >&2
        ui_row 共享端口 "443  Vision、REALITY XHTTP、TLS XHTTP、网站" >&2
    fi
    ui_row 独立端口 "$(ui_ports)" >&2
    if ! is_light || ((P_REAL)); then ui_row 'XHTTP 服务端' auto >&2; fi
    ui_row DNS "启用 $(render_dns | jq '.dns.servers|length') 个解析服务器  出站 $DOMAIN_STRATEGY" >&2
}
stage() {
    STAGE=$(mktemp -d "$WORK/config.XXXXXXXX")
    render_all
    show_plan
}
# 比较临时生成的文件和实际文件。只打印允许展示的字段，不直接 diff 私密配置。
describe_changes() {
    local mode=$1 cert=$2 current=$STATE_DIR/settings.json xaction=不变 naction=不变
    local f current_strategy diffline missing_home=0 include_site=${3:-}
    local -a parts=()
    if ((mode==1)); then
        # 安装向导明确传入站点范围。配置预览和修复按相同的应用清单判断。
        if is_light; then include_site=0
        elif [[ -z $include_site ]] && repair_bark_site_enabled; then
            include_site=1
            log "Bark 站点 65432 → 127.0.0.1:8111，保留自定义站点。"
        fi
        stage_services
        if [[ $include_site == 1 ]]; then stage_bark; fi
    fi
    ui_title 变更预览 >&2
    current_strategy=$(outbound_strategy "$CONF" 2>/dev/null) || current_strategy=未配置
    if [[ $current_strategy != "$DOMAIN_STRATEGY" ]]; then
        ui_row 出站策略 "$current_strategy → $DOMAIN_STRATEGY" >&2
        if [[ $DOMAIN_STRATEGY == ForceIPv4 ]]; then
            ui_row 解析结果 "内置 DNS 无可用 IPv4 时，域名连接失败，不再交给系统解析。" >&2
        else
            ui_row 解析结果 "内置 DNS 无可用 IPv4 时，允许系统继续解析域名。" >&2
        fi
    fi
    if [[ -s $current ]]; then
        jq -r --slurpfile target "$STAGE/settings.json" '
            . as $old | $target[0] as $new |
            ((if $new.MODE=="light" then ["SERVER_IP","DOMAIN","P_VIS","P_REAL","REAL_PATH"]
              else ["DOMAIN","P_VIS","P_REAL","P_TLS","REAL_PATH","TLS_PATH"] end)[] as $k |
              select($old[$k]!=$new[$k]) |
              ({"SERVER_IP":"服务器地址","DOMAIN":(if $new.MODE=="light" then "REALITY 目标" else "域名" end),
                "P_VIS":"Vision 端口","P_REAL":"REALITY XHTTP 端口",
                "P_TLS":"TLS XHTTP 端口","REAL_PATH":"REALITY 路径","TLS_PATH":"TLS 路径"}[$k])
              + "  \(if ($k|startswith("P_")) and $old[$k]=="0" then "停用" else $old[$k] end) → \(if ($k|startswith("P_")) and $new[$k]=="0" then "停用" else $new[$k] end)"),
            (if .ID!=$new.ID then "客户端 ID 将变更" else empty end),
            (if .SID!=$new.SID then "ShortID 将变更" else empty end),
            (if .PRIV!=$new.PRIV or .PUB!=$new.PUB then "REALITY 密钥对将变更" else empty end),
            (if .dns!=$new.dns then
                def entry:
                    if .==null then "无"
                    else (if type=="string" then {address:.} else . end) |
                        (if .enabled==false then "停用 " else "启用 " end) +
                        (if (.domains // [] | length)>0 then (.domains|join(",")) else "通用" end) +
                        " " + (.address | if contains("://") then
                            (split("://") | .[0]+"://"+(.[1]|split("/")[0]|split("?")[0]|split("#")[0]|split("@")[-1])) + "/…"
                         else . end) +
                        (if .port then ":"+(.port|tostring) else "" end)
                    end;
                (range(0; ([.dns.servers,$new.dns.servers] | map(length) | max)) as $i |
                    .dns.servers[$i] as $a | $new.dns.servers[$i] as $b |
                    select($a!=$b) | ($a|entry) as $av | ($b|entry) as $bv |
                    "DNS #\($i+1)  " + (if $av==$bv then $av+"（隐藏参数有变化）" else $av+" → "+$bv end)),
                (if .dns.disableFallbackIfMatch!=$new.dns.disableFallbackIfMatch then
                   "普通 DNS 回退  \(if .dns.disableFallbackIfMatch then "关闭" else "开启" end) → \(if $new.dns.disableFallbackIfMatch then "关闭" else "开启" end)",
                   (if $new.dns.disableFallbackIfMatch then "解析结果  命中规则后，专用 DNS 失败时不再查询普通 DNS。" else "解析结果  命中规则后，专用 DNS 失败时允许查询普通 DNS。" end)
                else empty end)
            else empty end)' "$current" | while IFS= read -r diffline; do
            if [[ $diffline == *'  '* ]]; then
                ui_row "${diffline%%  *}" "${diffline#*  }"
            else
                printf '  %s\n' "$diffline"
            fi
        done >&2
    else log '将首次写入 V2 参数。'; fi
    local -A actions=()
    build_plan preview "$mode" actions || die '生成变更计划失败'
    local retry_steps=''
    if config_apply_pending; then
        config_apply_merge actions
        retry_steps=$(config_apply_summary) || die '配置待应用记录异常'
        ui_row '上次未完成' "$retry_steps" >&2
        cp -- "$STATE_DIR/config.pending-apply" "$STAGE/.pending-before" || die '无法保存待应用步骤预览'
    fi
    xaction=$(service_caption "${actions[@xray]}")
    naction=$(service_caption "${actions[@nginx]}")
    if [[ $naction == 重启 && ${NEW_NGINX:-0} == 1 ]]; then naction=重启新安装的实例; fi
    if [[ -n ${actions[config]:-} ]]; then parts+=("${actions[config]}"); fi
    local -a quic=()
    if ! is_light && site_h3 "$STAGE/site.conf" && ! site_h3 "$SITE"; then quic+=(443/udp); fi
    if ((P_TLS)) && xray_h3 "$STAGE/config" "$P_TLS" && ! xray_h3 "$CONF" "$P_TLS"; then quic+=("$P_TLS/udp"); fi
    if ((${#quic[@]})); then ui_row '启用 HTTP/3' "${quic[*]}" '保留 H2' >&2; fi
    if ! is_light; then
        if [[ -L $WEB_DIR || -L $WEB_DIR/index.html ]]; then
            die '站点目录或首页是软链接，未写入。'
        elif [[ ! -e $WEB_DIR/index.html ]]; then
            missing_home=1
            parts+=('缺失的默认首页')
        fi
    fi
    for f in settings.json unit rotate site.conf bark.conf nginx.conf nginx-limit.conf nginx-rotate; do
        if [[ -n ${actions[$f]:-} ]]; then parts+=("${actions[$f]}"); fi
    done
    has_effect=0
    if ((${#parts[@]})) || [[ -n $retry_steps || $xaction != 不变 || $naction != 不变 ]]; then
        has_effect=1
        if ((${#parts[@]} && (mode || missing_home || ${VERBOSE:-0}))); then ui_row 将写入 "${parts[*]}" >&2; fi
    fi
    # 安装向导显式传入第三个参数。预览和按已保存参数修复还需检查开机启动及维护日志。
    if ((mode==1 && $#==2)); then
        local svc jobs=${ROTATE%/*}/xray_manager_jobs
        local -a startup=() services=(nginx xray)
        if is_light; then services=(xray); fi
        for svc in "${services[@]}"; do
            if ! service_autostart_enabled "$svc"; then startup+=("$svc"); fi
        done
        if [[ -L $jobs || ( -e $jobs && ! -f $jobs ) ]]; then
            die '维护日志轮转文件路径异常，请核对后再修复。'
        elif [[ -f $jobs ]] && ! job_rotation_managed "$jobs"; then
            log '保留自定义维护日志轮转文件。'
        elif [[ ! -e $jobs ]] || ! render_job_rotation | cmp -s - "$jobs"; then
            repair_rotation=1
            ui_row 将写入 '维护日志轮转' >&2
        fi
        if ((${#startup[@]})); then ui_row 启用开机启动 "${startup[*]}" >&2; fi
        if ((repair_rotation || ${#startup[@]})); then
            if ((!has_effect)); then repair_only=1; fi
            has_effect=1
        fi
    fi
    if ((!has_effect)); then ui_feedback '受管配置无变化'; fi
    if [[ $xaction != 不变 || $naction != 不变 ]]; then
        local plan=''
        if [[ $xaction != 不变 ]]; then plan+="  Xray $xaction"; fi
        if [[ $naction != 不变 ]]; then plan+="  Nginx $naction"; fi
        if [[ $xaction == 重启 ]]; then plan+='（代理连接会短暂中断）'; fi
        ui_row 服务影响 "${plan#  }" >&2
    fi
    if ((P_TLS)) && tls_proxy_layout "$CONF" "$SITE" "$P_TLS" && ! tls_proxy_layout "$STAGE/config" "$STAGE/site.conf" "$P_TLS"; then
        log "独立 TLS 端口 $P_TLS 将从 Nginx 移交 Xray，保留原证书和软链接。"
    fi
    if [[ $xaction == 不变 && $naction == 不变 && $has_effect == 1 ]]; then ui_row 服务影响 '无需重启或重载' >&2; fi
    if ((cert)); then log '如证书变化，立即更新引用该证书的服务，Xray 使用独立 TLS 时可能重启。'; fi
}
apply_changes() {
    local mode=$1 cert=$2 has_effect=0 QUIET_REALITY=0
    local repair_rotation=0 repair_only=0
    if is_light; then cert=0; fi
    if ((!mode)); then
        if config_apply_pending; then config_apply_hint; return 1; fi
        (read_state "$STATE_DIR/settings.json"; save_state "$WORK/old-input")
        save_state "$WORK/new-input"
        if jq -e -s '.[0]==.[1]' "$WORK/old-input" "$WORK/new-input" >/dev/null; then
            ui_feedback '未修改配置。'
            return 0
        fi
        if jq -e -s '.[0].P_VIS==.[1].P_VIS and .[0].P_REAL==.[1].P_REAL' "$WORK/old-input" "$WORK/new-input" >/dev/null; then QUIET_REALITY=1; fi
    fi
    if ! is_light; then check_domain_change; fi
    if ((mode)); then stage; else STAGE=$(mktemp -d "$WORK/config.XXXXXXXX"); render_all; fi
    describe_changes "$mode" "$cert"
    if ((!has_effect && !cert)); then return 0; fi
    if ! yesno "确认应用以上修改？"; then ui_feedback "已取消，原配置保持不变。"; return 0; fi
    ui_report
    lock_edit
    if ! is_light; then check_domain_change; fi
    config_apply_check_preview
    if ((repair_only)); then
        if ((repair_rotation)); then job_rotation || return 1; fi
        enable_proxy_services
        return 0
    fi
    if ((cert)); then
        # 域名、证书和代理站点关联变更，保留同一时刻的配置。
        if ((!mode)); then stack_plan_exists verify || :; fi
        cb_before edit xray nginx acme system || die '域名修改前备份失败，未提交'
        local CB_SKIP=1
    elif ! is_light && [[ ! -e $WEB_DIR/index.html ]]; then
        cb_before edit nginx || die '站点修复前备份失败'
    fi
    if ((mode==1)); then ensure_service_account; fi
    if ! is_light; then prepare_web; fi
    xray_check "$XRAY" "$STAGE/config"
    commit_config "$mode"
    if ((mode)); then ensure_log_links; fi
    if ((repair_rotation)); then job_rotation || return 1; fi
    if ((cert)); then
        log "接管或签发证书，失败时可通过证书菜单重试"
        if ((mode)); then DAILY_DEFER=1 issue_cert; else issue_cert; fi
    fi
    if ! is_light && ! cert_ready; then log "注意：当前域名的正式证书尚未通过验证"; fi
    exec 9>&-
}
