# 用候选站点替换 conf.d 中对应的 include，其他站点使用磁盘原件。
# 主配置临时文件位于同一目录，以保持 Nginx 的相对 include 语义。
nginx_preflight() (
    local candidate=$1 main=$2 tmp f extra='' line='' matched=0
    local bark=${3-keep} bark_matched=0
    local dir=${SITE%/*}
    tmp=$(mktemp "${NG_MAIN%/*}/.xray-check.XXXXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    for f in "$dir"/*.conf; do
        [[ -f $f && $f != "$SITE" ]] || continue
        if [[ $f == "$BARK_SITE" && $bark != keep ]]; then continue; fi
        [[ $f != *'"'* && $f != *'$'* && $f != *\\* ]] || die "需要人工核对站点文件名"
        extra+="include \"$f\"; "
    done
    if [[ -n $candidate ]]; then line="include \"$candidate\";"; fi
    if [[ -n $bark && $bark != keep ]]; then extra+="include \"$bark\"; "; fi
    while IFS= read -r f || [[ -n $f ]]; do
        if [[ $f =~ ^[[:space:]]*include[[:space:]]+([^[:space:]\;]+)[[:space:]]*\;[[:space:]]*(#.*)?$ ]]; then
            case ${BASH_REMATCH[1]} in
                "$dir/*.conf"|conf.d/'*.conf') f="$extra$line"; matched=1; bark_matched=1 ;;
                "$SITE"|conf.d/xray_site.conf) f="$line"; matched=1 ;;
            esac
        fi
        printf '%s\n' "$f"
    done <"$main" >"$tmp"
    ((matched)) || die "无法定位 Nginx 主配置的站点包含行，未提交变更"
    [[ $bark == keep || $bark_matched == 1 ]] || die "Nginx 主配置未包含 conf.d/*.conf，无法管理 Bark 站点"
    if [[ -n ${4:-} ]]; then
        run_checked '新版 Nginx 候选配置校验' "$4" -t -c "$tmp" || die "新版 Nginx 未通过候选配置检查"
    elif ! nginx_check -c "$tmp"; then die "Nginx 候选配置检查失败，未提交变更"; fi
)

# 新旧目录在同一文件系统上一次交换，不产生配置目录缺失的间隙。
publish_config() (
    local ready
    [[ ! -L $CONF && $CONF == "$BASE/config" ]] || die "配置目录路径异常"
    ready=$(mktemp -d "$BASE/.candidate.XXXXXXXX")
    trap 'rm -rf --one-file-system -- "$ready"' EXIT
    cp -a -- "$STAGE/config/." "$ready/"
    chgrp -R xray "$ready"
    chmod 750 "$ready"; chmod 640 "$ready"/*
    if [[ ! -e $CONF ]]; then
        mv -T -- "$ready" "$CONF"
    elif mv --help | grep -F -- '--exchange' >/dev/null; then
        mv --exchange --no-copy -T -- "$ready" "$CONF"
    else
        # 兼容尚不支持 mv --exchange 的发行版。
        python3 - "$ready" "$CONF" <<'PY'
@@file tools/publish_config.py
PY
    fi
)
enable_proxy_services() {
    local svc
    for svc in nginx xray; do
        if [[ $svc == nginx && ${MODE:-full} == light ]]; then continue; fi
        service_enable_autostart "$svc" || die "$svc 未能设置开机启动，请检查 systemd 服务状态"
    done
}
# 轻量日常编辑只有一套 Xray 配置。失败时在同一把管理锁下恢复原文件和已执行的服务动作。
# 安装、模式切换与备份恢复由各自的外层事务处理。
light_restore_edit() {
    local STAGE=$undo CB_SKIP=1
    read_state "$STAGE/settings.json"
    if ((changed)); then publish_config; fi
    if ((state_changed)); then xm_install "$STAGE/settings.json" "$STATE_DIR/settings.json" 0600; fi
    if ((service_attempted)); then
        if [[ ${actions[@xray]} == start ]]; then
            service_apply xray stop
        else
            cfg_todo[@xray]=restart
            config_apply_save cfg_todo
            service_apply xray restart
            sleep 2
            health
        fi
        if ((fw_attempted)); then
            cfg_todo[@xray]=keep
            config_apply_save cfg_todo
        fi
    fi
    if ((fw_attempted)); then firewall_sync; fi
    rm -f -- "$STATE_DIR/config.pending-apply"
}
config_commit_exit() {
    local rc=$? restored
    trap - EXIT
    if ((rc && tracking)); then
        if [[ -n $undo ]]; then
            set +e
            (set -e; light_restore_edit)
            restored=$?
            set -e
            if ((restored==0)); then
                log '轻量配置未能应用，已恢复修改前的配置。'
                exit "$rc"
            fi
            log '自动恢复未完成，请核对服务及修改前的备份。'
        fi
        config_apply_hint
    fi
    exit "$rc"
}
# mode 0 编辑，1 安装或复用，2 显式手动恢复。
# shellcheck disable=SC2034  # cfg_todo 通过 nameref 传给 config_apply_save。
commit_config() (
    local mode=$1 main=$NG_MAIN bark=keep check_fw=0 handover=0
    local nglimit=${UNIT%/*}/nginx.service.d/override.conf ngrotate=${ROTATE%/*}/nginx
    local -A actions=() cfg_todo=()
    local tracking=0 retry=0 fw=none undo='' service_attempted=0 fw_attempted=0
    if [[ ${DEFER_FIREWALL:-0} == 0 ]]; then
        trap config_commit_exit EXIT
    fi
    check_ports "$mode"
    if ((mode==1)) && [[ ! -f $STAGE/unit ]]; then
        stage_services
        if ! is_light; then stage_bark; fi
    fi
    build_plan commit "$mode" actions || die '未通过变更计划校验'
    if ((! ${CONFIG_APPLY_EXTERNAL:-0})); then
        config_apply_check_preview
        if config_apply_pending; then
            config_apply_merge actions
            retry=1
            fw=${actions[@ufw]}
        fi
    fi
    local changed=0 site_changed=0 state_changed=0 unit_changed=0 main_changed=0 rotate_changed=0
    local bark_changed=0 limit_changed=0 ngrotate_changed=0
    if [[ -n ${actions[config]:-} ]]; then changed=1; fi
    if [[ -n ${actions[site.conf]:-} ]]; then site_changed=1; fi
    if [[ -n ${actions[settings.json]:-} ]]; then state_changed=1; fi
    if [[ -n ${actions[unit]:-} ]]; then unit_changed=1; fi
    if [[ -n ${actions[nginx.conf]:-} ]]; then main_changed=1; main=$STAGE/nginx.conf; fi
    if [[ -n ${actions[rotate]:-} ]]; then rotate_changed=1; fi
    if [[ -n ${actions[bark.conf]:-} ]]; then bark_changed=1; bark=$STAGE/bark.conf; fi
    if [[ -n ${actions[nginx-limit.conf]:-} ]]; then
        [[ ! -L $nglimit && ! -L ${nglimit%/*} ]] || die 'Nginx 服务覆盖文件路径异常'
        limit_changed=1
    fi
    if [[ -n ${actions[nginx-rotate]:-} ]]; then
        logrotate -d "$STAGE/nginx-rotate" > "$STAGE/logcheck" 2>&1 || die 'Nginx 轮转候选校验失败'
        ngrotate_changed=1
    fi
    if ! is_light; then
        if ((site_changed || bark_changed || main_changed)); then
            nginx_preflight "$STAGE/site.conf" "$main" "$bark"
        else
            nginx_check
        fi
    fi
    if ((P_TLS)) && ! tls_proxy_layout "$STAGE/config" "$STAGE/site.conf" "$P_TLS"; then
        ensure_xray_cert_access
    fi
    if (((mode && !retry) || site_changed)) || { ((changed)) &&
        { ! jq -e --arg v "$P_VIS" --arg r "$P_REAL" --arg t "$P_TLS" \
            '.P_VIS==$v and .P_REAL==$r and .P_TLS==$t' "$STATE_DIR/settings.json" >/dev/null 2>&1 ||
          ufw_h3_changed xray_h3 "$CONF" "$STAGE/config"; }; }; then
        check_fw=1
    fi
    local writes=$((changed || site_changed || bark_changed || unit_changed || main_changed || rotate_changed || state_changed || limit_changed || ngrotate_changed))
    if ((writes)); then
        local -a cb_parts=()
        local cb_kind=edit
        if ((mode==2)); then cb_kind=restore; fi
        read -r -a cb_parts <<<"${actions[@backup]}"
        if ((check_fw && ! ${DEFER_FIREWALL:-0})); then cb_parts+=(system); fi
        cb_before "$cb_kind" "${cb_parts[@]}" || die '配置变更前备份失败，未提交'
        local CB_SKIP=1
        if ((mode==0 && !retry && !${DEFER_FIREWALL:-0} && !${CONFIG_APPLY_EXTERNAL:-0})) && is_light; then
            light_installed || die '原部署不是轻量模式，请使用模式切换入口。'
            undo=$(mktemp -d "$WORK/before-edit.XXXXXXXX")
            cp -- "$STATE_DIR/settings.json" "$undo/settings.json"
            if ((changed)); then cp -a -- "$CONF" "$undo/config"; fi
        fi
    fi
    # 先登记动作，再写站点。此后每完成一步，只从记录中去掉这一步。
    if ((check_fw)) && [[ $fw == none ]]; then fw=existing; fi
    if [[ ${CONFIG_FIREWALL:-} == full ]]; then fw=full
    elif [[ ${CONFIG_FIREWALL:-} == existing && $fw == none ]]; then fw=existing; fi
    if ((! ${CONFIG_APPLY_EXTERNAL:-0})) && { ((writes || retry)) ||
        [[ ${actions[@xray]} != keep || ${actions[@nginx]} != keep || $fw != none ]]; }; then
        cfg_todo=([@daemon]="${actions[@daemon]}" [@xray]="${actions[@xray]}" [@nginx]="${actions[@nginx]}" [@ufw]="$fw")
        config_apply_save cfg_todo
        tracking=1
    fi
    if [[ ${RI_TRACK_CONFIG:-0} == 1 ]] && ((unit_changed || changed)); then
        if ! (ri_track_xray 配置); then
            # 尚未写入任何配置。程序覆盖自己的待应用记录仍由重装流程负责。
            if ((tracking && !retry)); then rm -f -- "$STATE_DIR/config.pending-apply"; fi
            return 1
        fi
    fi
    if ((writes)); then
        if ((site_changed)); then xm_install "$STAGE/site.conf" "$SITE" 0644; fi
        if ((bark_changed)); then
            xm_install "$bark" "$BARK_SITE" 0644
            rm -f -- "$STATE_DIR/bark-site.removed"
        fi
        if ((main_changed)); then xm_install "$main" "$NG_MAIN" 0644; fi
        if ((site_changed || bark_changed || main_changed)); then nginx_check; fi
        if ((unit_changed)); then xm_install "$STAGE/unit" "$UNIT" 0644; fi
        if ((rotate_changed)); then xm_install "$STAGE/rotate" "$ROTATE" 0644; fi
        if ((limit_changed)); then
            if [[ ! -d ${nglimit%/*} ]]; then install -d -m 755 "${nglimit%/*}"; fi
            xm_install "$STAGE/nginx-limit.conf" "$nglimit" 0644
        fi
        if ((ngrotate_changed)); then xm_install "$STAGE/nginx-rotate" "$ngrotate" 0644; fi
        if ((handover)); then release_tls_port; fi
        if ((changed)); then publish_config; fi
        if ((state_changed)); then xm_install "$STAGE/settings.json" "$STATE_DIR/settings.json" 0600; fi
    else
        log "受管文件无变化"
    fi
    if ! is_light && ! nginx -T 2>/dev/null | grep -F "configuration file $SITE:" >/dev/null; then die "Nginx 没有载入 $SITE"; fi
    if [[ ${actions[@daemon]} == 1 ]]; then
        systemctl daemon-reload || return 1
        if ((tracking)); then cfg_todo[@daemon]=0; config_apply_save cfg_todo; fi
    fi
    if [[ ${actions[@xray]} != keep ]]; then
        service_attempted=1
        service_apply xray "${actions[@xray]}" || return 1
        if ((${RI_TRACK_CONFIG:-0})); then ri_core_applied
        elif ((retry)); then ri_clear_confirmed_update; fi
        if ((tracking)); then cfg_todo[@xray]=keep; config_apply_save cfg_todo; fi
    fi
    if [[ ${actions[@nginx]} != keep ]]; then
        if ((!handover)) || [[ ${actions[@nginx]} != reload ]]; then
            service_apply nginx "${actions[@nginx]}" || return 1
        fi
        if ((tracking)); then cfg_todo[@nginx]=keep; config_apply_save cfg_todo; fi
    fi
    if ((limit_changed)) && [[ ${actions[@nginx]} != restart && ${actions[@nginx]} != start ]]; then
        log "Nginx 服务上限已持久化，原有主进程保留，下次完整启动时生效。"
    fi
    if [[ ${actions[@xray]} != keep || ${actions[@nginx]} != keep ]]; then sleep 2; fi
    health || return 1
    if [[ -e $STATE_DIR/xray.removed || -L $STATE_DIR/xray.removed ]]; then
        rm -f -- "$STATE_DIR/xray.removed" || die 'Xray 已恢复，未能清除分项卸载记录'
    fi
    # 直接 TLS 入口恢复后，只补记已通过本机握手的当前证书，不发布证书或重启。
    if ((P_TLS)) && [[ -s $CERT_DIR/.acme/active && -f $CERT_DIR/.acme/reload.lock ]]; then
        cert_stamps sync xray || log '请通过组件自检核对 Xray 证书加载记录'
    fi
    if [[ -f $STAGE/bark.conf ]]; then check_bark_listener || return 1; fi
    if ((mode==1)); then enable_proxy_services; fi
    if ((! ${DEFER_FIREWALL:-0})); then
        if [[ $fw != none ]]; then fw_attempted=1; fi
        if [[ $fw == full ]]; then firewall_sync full
        elif [[ $fw == existing ]]; then firewall_sync; fi
        if ((tracking)); then config_apply_finish "$fw"; fi
    fi
    if ((changed || site_changed || bark_changed || main_changed || unit_changed || rotate_changed || state_changed || limit_changed || ngrotate_changed)); then log '配置提交完成'; fi
)
