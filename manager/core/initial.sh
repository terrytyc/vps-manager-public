# 初装参数仅存在于本次安装草稿。已有部署始终以 settings.json 为准。
INITIAL_FILE=/root/vps-install.json
INITIAL_READY=0 INITIAL_TARGET_FILE='' INSTALL_AGH_HASH='' INSTALL_AGH_PASSWORD='' INSTALL_BARK_TOKEN=''
INITIAL_SECTIONS=(INITIAL_AGH_DNS INITIAL_XRAY_DNS INITIAL_SECURITY INITIAL_MAINTENANCE INITIAL_TUNING)
initial_reset_sections() {
    INITIAL_AGH_DNS='' INITIAL_XRAY_DNS='' INITIAL_SECURITY='' INITIAL_MAINTENANCE='' INITIAL_TUNING=''
    INSTALL_BARK_ENABLED=''
}
initial_reset_sections
export -n INSTALL_AGH_HASH INSTALL_AGH_PASSWORD INSTALL_BARK_TOKEN ID SID PRIV PUB
export -n "${INITIAL_SECTIONS[@]}" INSTALL_BARK_ENABLED DNS_JSON
initial_data() {
    if ! command -v python3 >/dev/null; then
        log '读取初装 JSON 需要 python3。可先安装 python3，或用菜单随机生成、手工输入。'
        return 1
    fi
    python3 -ISB - "$1" "$2" <<'PY'
@@file tools/initial.py
PY
}
initial_bark_token() { initial_data "${1:-bark}" "$INITIAL_FILE"; }
initial_agh_hash() { initial_data agh "$INITIAL_FILE"; }

# Linux 的内核随机源在安装依赖前即可使用。私钥在安装 Xray 后由其生成。
initial_random() {
    local hex
    if [[ -z $ID ]]; then IFS= read -r ID </proc/sys/kernel/random/uuid || return 1; fi
    if [[ -z $SID ]]; then
        hex=$(od -An -N8 -tx1 /dev/urandom) || return 1
        SID=${hex// /}
    fi
    if [[ -z $PRIV ]]; then PRIV=r; fi
    # 未填时交给 Xray。43 字符的无填充 Base64URL 编码末两位必须为零。
    if [[ $PRIV != r && ! $PRIV =~ ^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$ ]]; then
        log 'REALITY 私钥格式无效'
        return 1
    fi
}
initial_read() {
    local i
    local -a values
    mapfile -t values < <(initial_data load "$1")
    [[ ${#values[@]} == 27 && ${values[26]} == end ]] || return 1
    if [[ -n ${2:-} && ${values[12]:-full} != "$2" ]]; then
        log '初装文件与所选部署模式不同，请返回重新选择。'
        return 1
    fi
    defaults "${values[12]:-full}"
    DOMAIN=${values[0]} ID=${values[1]} SID=${values[2]} PRIV=${values[3]}
    P_VIS=${values[4]:-$P_VIS} P_REAL=${values[5]:-$P_REAL} P_TLS=${values[6]:-$P_TLS}
    REAL_PATH=${values[7]:-$REAL_PATH} TLS_PATH=${values[8]:-$TLS_PATH}
    DOMAIN_STRATEGY=${values[9]:-$DOMAIN_STRATEGY}
    INSTALL_AGH_HASH=${values[10]} INSTALL_BARK_TOKEN=${values[11]}
    INSTALL_BARK_ENABLED=${values[16]}
    for i in "${!INITIAL_SECTIONS[@]}"; do
        printf -v "${INITIAL_SECTIONS[i]}" '%s' "${values[17+i]}"
    done
    LAST_P_VIS=${values[22]} LAST_P_REAL=${values[23]} LAST_P_TLS=${values[24]} TLS_WAS_DISABLED=${values[25]}
    if is_light; then
        SERVER_IP=${values[13]} DOMAIN=${values[14]} LIGHT_AGH=${values[15]}
        DNS_JSON=$(light_dns "$LIGHT_AGH")
        if [[ -z $SERVER_IP ]]; then SERVER_IP=$(light_endpoint detect) || return 1; fi
        if [[ -n ${2:-} ]]; then
            if [[ -z $SERVER_IP ]]; then ask SERVER_IP '服务器公网 IP'; fi
            if [[ -z $DOMAIN ]]; then light_target_ui "$1"; fi
        fi
        [[ -n $SERVER_IP && -n $DOMAIN ]] || { log '请填写 server_ip 和 reality_target。'; return 1; }
    fi
    if [[ -n $INITIAL_AGH_DNS || -n $INITIAL_XRAY_DNS ]]; then
        profile_dns_validate || return 1
        if [[ -n $INITIAL_XRAY_DNS ]]; then DNS_JSON=$INITIAL_XRAY_DNS; fi
    fi
    if [[ -n $INITIAL_SECURITY ]]; then profile_security_validate || return 1; fi
    if [[ -n $INITIAL_MAINTENANCE || -n $INITIAL_TUNING ]]; then profile_system_validate || return 1; fi
    initial_random || return 1
    (validate_settings fields) || return 1
    if is_light; then INITIAL_TARGET_FILE=$1; fi
    INITIAL_READY=1
}
# 无人值守只使用指定位置的文件；多次预检、准备依赖和提交复用同一份草稿。
initial_require() {
    if [[ $INITIAL_READY != 1 ]]; then
        initial_read "$INITIAL_FILE" || die '新机请从菜单 1 → 1 选择初装方式，或准备 /root/vps-install.json。'
    fi
}
initial_notify() {
    local file=$STATE_DIR/notify.json
    [[ $INITIAL_READY == 1 && ! -e $file && ! -L $file ]] || return 0
    if [[ ${MODE:-full} == light ]]; then return 0; fi
    # 原有通知设置优先。空令牌显式关闭推送，也不引用未选择的文件。
    printf '%s\n' "$INSTALL_BARK_TOKEN" |
        jq -Rn --arg enabled "${INSTALL_BARK_ENABLED:-}" \
        '{token:input} | .enabled=(.token!="" and $enabled!="false") | .use_default=false' >"$WORK/initial-notify" || return 1
    xm_install "$WORK/initial-notify" "$file" 0600
}
