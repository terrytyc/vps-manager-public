# 仅从本机已保存的管理参数导出。原始凭据走管道，错误不附带文件内容。
profile_collect() {
    local stack=$STATE_DIR/stack.json installed=false agh_hash='' agh_dns=null xray_dns security maintenance tuning
    local bn_enabled=false bn_token='' bn_custom='' bn_use_default=false
    export -n agh_hash agh_dns xray_dns security maintenance tuning bn_token bn_custom
    profile_part='AdGuard Home 账号和 DNS'
    # 分项卸载保留 YAML，临时停止则保留程序和单元。组件缺件时不能推断为停用。
    if [[ -e $AGH_BIN || -L $AGH_BIN || -e $AGH_UNIT || -L $AGH_UNIT ]]; then
        [[ -f $AGH_BIN && -x $AGH_BIN && ! -L $AGH_BIN && -f $AGH_UNIT && ! -L $AGH_UNIT ]] || return 1
        installed=true
    fi
    if [[ -e $stack || -L $stack ]]; then
        [[ -f $stack && ! -L $stack ]] && jq -es --argjson installed "$installed" \
            'length==1 and .[0].agh==$installed' "$stack" >/dev/null || return 1
    fi
    if [[ $installed == true ]]; then
        agh_config_safe || return 1
        # AdGuard Home 可独立重写文件。账号和 DNS 必须取自同一份配置。
        local snapshot=$WORK/initial-agh.yaml
        install -m 0600 -- "$AGH_CONF" "$snapshot" || return 1
        agh_hash=$(AGH_CONF=$snapshot profile_agh_hash) && [[ -n $agh_hash ]] || return 1
        agh_dns=$(AGH_CONF=$snapshot profile_agh_dns_json) && [[ $agh_dns != null ]] || return 1
        cmp -s -- "$AGH_CONF" "$snapshot" || return 1
        rm -f -- "$snapshot" || return 1
    fi
    profile_part='Bark 通知'
    if ! is_light; then
        notify_read || return 1
        # 旧版默认设备引用失效时，实际没有推送，导出为关闭。
        if [[ -z $bn_token ]]; then bn_enabled=false; fi
    fi
    profile_part='Xray DNS'
    xray_dns=$(profile_xray_dns_json) || return 1
    profile_part=安全防护
    security=$(profile_security_json) || return 1
    profile_part=维护计划
    maintenance=$(profile_maintenance_json) || return 1
    profile_part=网络调优
    tuning=$(profile_tuning_json) || return 1
    profile_part=部署参数
    # 固定字段顺序。独立端口的 0、空列表以及 false 都是有效状态。
    printf '%s\n' "$MODE" "$DOMAIN" "$SERVER_IP" "$ID" "$SID" "$PRIV" \
        "$P_VIS" "$P_REAL" "$P_TLS" "$REAL_PATH" "$TLS_PATH" "$DOMAIN_STRATEGY" \
        "$agh_hash" "$bn_token" "$bn_enabled" "$agh_dns" "$xray_dns" "$security" "$maintenance" "$tuning" \
        "$LAST_P_VIS" "$LAST_P_REAL" "$LAST_P_TLS" "$TLS_WAS_DISABLED" |
        jq -enR '
        def last_port: if .=="" then null else tonumber end;
        [inputs] | select(length==24) |
        . as [$mode, $site, $ip, $identity, $short, $key, $vision, $reality, $tls,
              $realpath, $tlspath, $strategy, $hash, $device, $enabled, $agh, $dns,
              $guard, $plan, $tuning, $last_vision, $last_reality, $last_tls, $tls_disabled] |
        (if $mode=="light" then
            {mode:$mode,server_ip:$ip,reality_target:$site,adguard_home:($hash!=""),
             tls_was_disabled:(if $last_tls!="" then $tls_disabled=="1" else null end)}
         else {domain:$site,tls_port:($tls|tonumber),
               bark_token:$device,bark_enabled:($enabled|fromjson)} end) +
        {id:$identity,short_id:$short,private_key:$key,vision_port:($vision|tonumber),
         reality_port:($reality|tonumber),reality_path:$realpath,tls_path:$tlspath,domain_strategy:$strategy,
         last_vision_port:($last_vision|last_port),last_reality_port:($last_reality|last_port),
         last_tls_port:($last_tls|last_port)} +
        (if $hash!="" then {agh_password_hash:$hash} else {} end) +
        {adguard_dns:($agh|fromjson),xray_dns:($dns|fromjson),security:($guard|fromjson),
         maintenance:($plan|fromjson),tuning:($tuning|fromjson)} | with_entries(select(.value!=null))'
}

profile_export() (
    local dir=${INITIAL_FILE%/*} temp='' dst stamp original_pub profile_part=管理参数
    lock_manager read
    if initial_pending || config_apply_pending || [[ -e $STATE_DIR/uninstalled.json || -L $STATE_DIR/uninstalled.json ]]; then
        die '部署尚未完成应用或已经卸载，请先核对当前配置。'
    fi
    [[ -d $dir && $(realpath -e -- "$dir") == "$dir" && $(stat -c %u "$dir") == "$EUID" &&
       $(stat -c %a "$dir") =~ ^[57][0145][0145]$ ]] || die '初装文件目录不安全，未导出。'
    [[ -f $STATE_DIR/settings.json && ! -L $STATE_DIR/settings.json ]] || die '缺少受管配置，未导出。'
    read_state "$STATE_DIR/settings.json"
    original_pub=$PUB
    [[ $PRIV != r ]] && (validate_settings && [[ $PUB == "$original_pub" ]]) >/dev/null 2>&1 ||
        die '管理参数或密钥对校验失败，未导出。'
    stamp=$(date -u +%Y%m%d-%H%M%S) || exit 1
    temp=$(mktemp "$dir/.vps-install.XXXXXXXX") || exit 1
    trap 'rm -f -- "$temp"' EXIT
    trap 'exit 1' HUP INT TERM
    profile_collect >"$temp" 2>/dev/null || die "无法完整读取${profile_part}，未导出。请核对该项设置。"
    # 用初装入口复核，避免生成无法重新导入的文件。先校验再以不覆盖的方式发布。
    (initial_read "$temp") >/dev/null 2>&1 || die '当前配置无法通过初装校验，未导出。'
    dst=$dir/vps-install.$stamp.${temp##*.}.json
    ln -T -- "$temp" "$dst" || die '未能保存新文件，已有文件未改动。'
    rm -f -- "$temp" || exit 1
    trap - EXIT
    printf '已导出并通过初装校验  %s\n' "$dst"
    printf '文件含私密配置，权限 0600。请加密保存。重装前核对地址、白名单和维护计划。\n'
)
