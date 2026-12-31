# 仅从本机已保存的管理参数导出。原始凭据走管道，错误不附带文件内容。
profile_collect() {
    local agh_hash='' agh_dns=null xray_dns security maintenance tuning
    local bn_enabled=false bn_token='' bn_custom='' bn_use_default=false
    export -n agh_hash agh_dns xray_dns security maintenance tuning bn_token bn_custom
    profile_part='AdGuard Home 账号和 DNS'
    if [[ -e $AGH_CONF || -L $AGH_CONF ]]; then
        agh_config_safe || return 1
        # AdGuard Home 可独立重写文件。账号和 DNS 必须取自同一份配置。
        local snapshot=$WORK/initial-agh.yaml
        install -m 0600 -- "$AGH_CONF" "$snapshot" || return 1
        agh_hash=$(AGH_CONF=$snapshot profile_agh_hash) && [[ -n $agh_hash ]] || return 1
        agh_dns=$(AGH_CONF=$snapshot profile_agh_dns_json) && [[ $agh_dns != null ]] || return 1
        cmp -s -- "$AGH_CONF" "$snapshot" || return 1
        rm -f -- "$snapshot" || return 1
    elif [[ -x $AGH_BIN ]]; then
        return 1
    elif [[ -e $STATE_DIR/stack.json || -L $STATE_DIR/stack.json ]]; then
        # 受管组件丢失时不能将其误记为用户主动停用。
        [[ -f $STATE_DIR/stack.json && ! -L $STATE_DIR/stack.json ]] &&
            jq -es 'length==1 and .[0].agh==false' "$STATE_DIR/stack.json" >/dev/null || return 1
    fi
    profile_part='Bark 通知'
    if ! is_light; then notify_read || return 1; fi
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
        "$agh_hash" "$bn_token" "$bn_enabled" "$agh_dns" "$xray_dns" "$security" "$maintenance" "$tuning" |
        jq -enR '
        [inputs] | select(length==20) |
        . as [$mode, $site, $ip, $identity, $short, $key, $vision, $reality, $tls,
              $realpath, $tlspath, $strategy, $hash, $device, $enabled, $agh, $dns,
              $guard, $plan, $tuning] |
        (if $mode=="light" then
            {mode:$mode,server_ip:$ip,reality_target:$site,adguard_home:($hash!="")}
         else {domain:$site,tls_port:($tls|tonumber),tls_path:$tlspath,
               bark_token:$device,bark_enabled:($enabled|fromjson)} end) +
        {id:$identity,short_id:$short,private_key:$key,vision_port:($vision|tonumber),
         reality_port:($reality|tonumber),reality_path:$realpath,domain_strategy:$strategy} +
        (if $hash!="" then {agh_password_hash:$hash} else {} end) +
        {adguard_dns:($agh|fromjson),xray_dns:($dns|fromjson),security:($guard|fromjson),
         maintenance:($plan|fromjson),tuning:($tuning|fromjson)} | with_entries(select(.value!=null))'
}

profile_export() (
    local dir=${INITIAL_FILE%/*} temp='' dst stamp original_pub profile_part=管理参数
    lock_manager read
    if config_apply_pending || [[ -e $STATE_DIR/uninstalled.json || -L $STATE_DIR/uninstalled.json ]]; then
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
