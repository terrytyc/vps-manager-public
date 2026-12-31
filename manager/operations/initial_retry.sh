# 代理配置先于证书、附加应用和系统设置发布。只保存后续步骤仍需要的选项，
# 不保存代理私钥、手填明文密码或初装文件路径。已有部署永远以 settings.json 为准。
initial_pending() {
    [[ -f $STATE_DIR/settings.json && ( -e $STATE_DIR/initial.pending.json || -L $STATE_DIR/initial.pending.json ) ]]
}
initial_fingerprint() {
    jq -ceS . "$1" | sha256sum | cut -d' ' -f1
}
initial_checkpoint() {
    local plan=$1 file=$STATE_DIR/initial.pending.json digest generated='' hash
    [[ ${INITIAL_READY:-0} == 1 ]] || return 0
    if [[ -e $STATE_DIR/settings.json ]]; then return 0; fi
    [[ ! -L $file && ( ! -e $file || -f $file ) ]] || die '初装进度路径异常，未提交。'
    # 仅保存实际选择的项目，未选项目不会参与续装检查。
    local use_agh=1 use_bark=1 jobs=1 guard=1 tune=1
    case $plan in
        light)
            plan="light $light_fw $light_jobs $light_guard $light_tune"
            use_agh=$LIGHT_AGH use_bark=0 jobs=$light_jobs guard=$light_guard tune=$light_tune ;;
        selected)
            plan="selected ${plan_want[3]} ${add[4]} ${add[5]} $with_fw $with_jobs $with_tuning"
            use_agh=${add[4]} use_bark=${plan_want[5]} jobs=$with_jobs guard=$((with_fw && with_jobs)) tune=$with_tuning
            if [[ $ownership == external ]]; then use_bark=0; fi ;;
    esac
    if ((!use_agh)) || [[ -e $AGH_CONF ]]; then
        local INSTALL_AGH_HASH='' INITIAL_AGH_DNS=''
    elif [[ -n ${INSTALL_AGH_PASSWORD:-} ]]; then
        agh_prepare_initial_account hash generated
        INSTALL_AGH_HASH=$hash INSTALL_AGH_PASSWORD=''
    fi
    if ((!use_bark)) || [[ -e $STATE_DIR/notify.json ]]; then local INSTALL_BARK_TOKEN=''; fi
    if ((!jobs)); then local INITIAL_MAINTENANCE=''; fi
    if ((!guard)); then local INITIAL_SECURITY=''; fi
    if ((!tune)); then local INITIAL_TUNING=''; fi
    digest=$(initial_fingerprint "$STAGE/settings.json") || die '无法核对初装参数。'
    printf '%s\n' "$MODE" "$DOMAIN" "$SERVER_IP" "$LIGHT_AGH" "$INSTALL_AGH_HASH" \
        "$INSTALL_BARK_TOKEN" "$INSTALL_BARK_ENABLED" "$INITIAL_AGH_DNS" \
        "$INITIAL_SECURITY" "$INITIAL_MAINTENANCE" "$INITIAL_TUNING" |
        jq -enR --arg digest "$digest" --arg plan "$plan" '
        def optional: if .=="" then null else fromjson end;
        [inputs] | select(length==11) |
        . as [$mode,$site,$ip,$agh,$hash,$token,$enabled,$dns,$guard,$jobs,$tune] |
        (if $mode=="light" then {mode:$mode,server_ip:$ip,reality_target:$site,adguard_home:($agh=="1")}
         else {domain:$site,bark_token:$token,bark_enabled:($token!="" and $enabled!="false")} end) +
        {agh_password_hash:$hash,adguard_dns:($dns|optional),security:($guard|optional),
         maintenance:($jobs|optional),tuning:($tune|optional)} | with_entries(select(.value!=null)) |
        {digest:$digest,plan:$plan,draft:.}' >"$WORK/initial.pending" 2>/dev/null &&
        xm_install "$WORK/initial.pending" "$file" 0600 || die '无法保存初装进度，未提交。'
}
initial_resume() {
    initial_pending || return 0
    local file=$STATE_DIR/initial.pending.json digest plan draft
    [[ -f $file && ! -L $file && $(stat -c '%a:%u:%h' "$file") == "600:$EUID:1" ]] ||
        die '初装进度文件异常，请核对属主与权限。'
    digest=$(initial_fingerprint "$STATE_DIR/settings.json") || die '无法核对现有配置。'
    plan=$(jq -ser --arg digest "$digest" 'select(length==1) | .[0] | select(.digest==$digest) |
        .plan | strings | select(test("^(full|light( [01]){4}|selected( [01]){6})\\z"))' "$file" 2>/dev/null) ||
        die '初装进度与现有配置不符。请核对 initial.pending.json，若已放弃续装请先移走该文件。'
    read -r INITIAL_PLAN INITIAL_CHOICES <<<"$plan"
    if is_light; then [[ $INITIAL_PLAN == light ]] || die '初装模式不符。'
    elif [[ $INITIAL_PLAN == light ]]; then die '初装模式不符。'; fi
    draft=$(mktemp "$WORK/resume.XXXXXXXX") || return 1
    jq -ce '.draft' "$file" >"$draft" 2>/dev/null || die '无法读取初装进度。'
    # 复用正常入口校验附加设置，不用初装默认值替换已发布的参数。
    local MODE=$MODE SERVER_IP DOMAIN ID SID PRIV PUB P_VIS P_REAL P_TLS REAL_PATH TLS_PATH DOMAIN_STRATEGY DNS_JSON
    local LAST_P_VIS LAST_P_REAL LAST_P_TLS TLS_WAS_DISABLED INITIAL_TARGET_FILE INITIAL_PORTS
    initial_read "$draft" "$MODE" </dev/null || die '初装进度中的设置未通过复核。'
    rm -f -- "$draft"
    log '继续上次未完成的初装，保留已经生效的设置。'
}
initial_complete() {
    if [[ ${INITIAL_READY:-0} == 1 ]]; then rm -f -- "$STATE_DIR/initial.pending.json"; fi
}
