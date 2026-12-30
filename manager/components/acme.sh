# 域名切换前校验已部署证书。旧域名可能仍由 AGH、Bark 等共享。
check_domain_change() {
    local old='' file=${STATE_DIR:-/etc/xray/manager}/settings.json
    if [[ ${MODE:-full} == light ]]; then return 0; fi
    if [[ -s $file ]] && ! light_installed "$file"; then
        old=$(jq -er '.DOMAIN | strings' "$file") || die "无法读取现有域名"
    fi
    if [[ -z $old && -s $CERT_DIR/.acme/active ]]; then old=$(<"$CERT_DIR/.acme/active"); fi
    [[ -n $old && ${old,,} != "${DOMAIN,,}" ]] || return 0
    if ! cert_ready "$CERT_DIR" "$DOMAIN" || ! cert_ready "$CERT_DIR" "$old"; then
        die "未切换域名。请先预签并部署同时覆盖 $old 和 $DOMAIN 的有效证书，避免影响共用证书的 AGH 和 Bark。"
    fi
}

# 归档必须同时匹配证书曲线、续期参数和私钥。已到期的有效归档仍可按期续签。
cert_archive_valid() {
    local name=$1 file=$2 dir=${2%/*} chain=${2%/*}/fullchain.cer
    [[ -s $file && ! -L $file && ! -L $dir && ! -L $chain && ! -L $dir/$name.key &&
       $(acme_field "$file" Le_Domain) == "$name" && $(acme_field "$file" Le_Webroot) == "$WEB_DIR" &&
       $(acme_field "$file" Le_Keylength) == ec-384 && $(acme_field "$file" Le_NextRenewTime) =~ ^[0-9]+$ &&
       $(cert_curve "$chain") == secp384r1 ]] &&
        cert_covers "$chain" "$name" && cert_key_matches "$chain" "$dir/$name.key"
}
cert_record_matches() {
    local domain=$1 chain=$2 dir=${ACME%/*}/${1}_ecc marker=$CERT_DIR/.acme/$1/type
    [[ ! -e $marker || $(<"$marker") == ecc ]] &&
        cmp -s "$chain" "$dir/fullchain.cer" &&
        cert_archive_valid "$domain" "$dir/$domain.conf"
}

# 站点可能使用原域名签发的多域名证书，续期和重试仍以其真实记录为准。
active_cert_domain() {
    local name
    [[ -s $CERT_DIR/.acme/active ]] || return 1
    name=$(<"$CERT_DIR/.acme/active")
    [[ $name =~ ^[a-zA-Z0-9.-]+$ && $name != *..* ]] || return 1
    if [[ $name != "$DOMAIN" ]]; then
        cert_covers "$CERT_DIR/fullchain.crt" "$DOMAIN" || return 1
        cert_covers "$CERT_DIR/fullchain.crt" "$name" || return 1
    fi
    printf '%s\n' "$name"
}

# acme.sh 返回 2 代表尚未到期，不把正常跳过标为错误。
run_acme_checked() {
    local label=$1 tmp rc=0
    shift
    tmp=$(mktemp "${WORK:-/var/tmp}/acme-output.XXXXXXXX") || return 1
    "$@" > "$tmp" 2>&1 || rc=$?
    if ((rc!=0 && rc!=2)); then log "$label 失败（$rc）"; fi
    if ((${VERBOSE:-0})); then cat "$tmp" >&2
    elif ((rc!=0 && rc!=2)); then
        sed '/^-----BEGIN /,/^-----END /d' "$tmp" | tail -10 >&2
    fi
    rm -f -- "$tmp"
    return "$rc"
}
cert_renew() {
    local name rc=0
    [[ -x $ACME ]] || die "请先安装 acme.sh"
    cert_callbacks_ready || return 1
    name=$(active_cert_domain) || die "当前域名尚未接管，请先核对证书"
    cert_record_matches "$name" "$CERT_DIR/fullchain.crt" || die "当前证书未匹配 EC-384 归档，请先核对或重试上次证书回调"
    cb_before update acme || die '证书续期前备份失败'
    run_acme_checked '检查证书续期' "$ACME" --home "${ACME%/*}" --renew -d "$name" --ecc || rc=$?
    cert_callbacks_ready || return 1
    case $rc in
        0) if ! cert_ready || ! cert_record_matches "$name" "$CERT_DIR/fullchain.crt"; then die "续期后证书未正确部署"; fi
           log "续期完成" ;;
        2) log "暂未到续期时间" ;;
        *) die "续期失败，返回 $rc" ;;
    esac
}

cert_retry() (
    local name
    if [[ ! -e $CERT_DIR/.acme/active && ! -L $CERT_DIR/.acme/active ]]; then
        name=$DOMAIN
    else
        name=$(active_cert_domain) || die "没有与当前站点匹配的已接管证书"
    fi
    cb_before edit acme || die '证书回调前备份失败'
    XRAY_CERT_DOMAIN=$name XRAY_CERT_RETRY=1 reload_cert
)

mark_cert_active() {
    local name=$1 state=$CERT_DIR/.acme pending=$CERT_DIR/.acme/$1
    if ! printf 'ecc\n' > "$pending/type.new" || ! mv -f "$pending/type.new" "$pending/type"; then die "更新证书类型失败"; fi
    if ! printf '%s\n' "$name" > "$state/active.new" || ! mv -f "$state/active.new" "$state/active"; then die "更新接管标记失败"; fi
}

# 首次安装回调可能已发布证书，却在更新服务时失败。仅重试同一份已交付证书。
incomplete_cert_delivery() {
    local name=$1 users=$2 pending=$CERT_DIR/.acme/$1 rec=${ACME%/*}/${1}_ecc/$1.conf
    local callback stamp svc flag
    [[ $name == "$DOMAIN" && -x $ACME && -s $SELF && ! -L $pending && ! -L $pending/type &&
       ! -L $pending/private.key && ! -L $pending/fullchain.crt &&
       $(acme_field "$rec" Le_RealKeyPath) == "$pending/private.key" &&
       $(acme_field "$rec" Le_RealFullChainPath) == "$pending/fullchain.crt" ]] || return 1
    jq -e --arg name "$name" '.DOMAIN == $name' "$STATE_DIR/settings.json" >/dev/null || return 1
    callback=$(acme_field "$rec" Le_ReloadCmd) || return 1
    if [[ $callback == __ACME_BASE64__START_*__ACME_BASE64__END_ ]]; then
        callback=${callback#__ACME_BASE64__START_}
        callback=$(printf %s "${callback%__ACME_BASE64__END_}" | base64 -d) || return 1
    fi
    [[ $callback == "XRAY_CERT_DOMAIN=$name /bin/bash /root/config_xray.sh --reload-cert" ]] || return 1
    cmp -s "$pending/fullchain.crt" "$CERT_DIR/fullchain.crt" || return 1
    cmp -s "$pending/private.key" "$CERT_DIR/private.key" || return 1
    stamp=$(sha256sum "$CERT_DIR/fullchain.crt" | cut -d' ' -f1) || return 1
    for svc in nginx xray agh; do
        flag=$CERT_DIR/.acme/$svc.pending
        if [[ -f $flag && ! -L $flag && $(<"$flag") == "$stamp" ]] &&
           grep -Fxq "@$svc" <<<"$users"; then return 0; fi
    done
    return 1
}

cert_time() {
    local field
    field=$(openssl x509 -in "$1" -noout "-$2") || return 1
    LC_ALL=C date -u -d "${field#*=}" +%s
}

# 整机部署由最终步骤统一写入。单独安装证书时保留手动关闭的开关。
ensure_acme_cron() {
    if [[ ${DAILY_DEFER:-0} != 1 ]]; then
        daily_ensure '' cert || return 1
        if [[ $DAILY_ACME != true ]]; then log 'ACME 自动续期已手动停用，可选 5 → 3 → 7 开启。'; fi
    fi
}
install_acme() (
    if [[ -x $ACME ]]; then ensure_acme_cron; return; fi
    local tmp home=${ACME%/*}
    local -a email_args=()
    if [[ ! -s $home/account.conf ]]; then email_args=(--accountemail "admin@$DOMAIN"); fi
    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' EXIT
    curl -fsSL --retry 3 --max-time 120 -o "$tmp/acme.tar.gz" \
        https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/tags/3.1.8
    printf '%s  %s\n' 86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7 \
        "$tmp/acme.tar.gz" | sha256sum -c - >/dev/null || die "acme.sh 安装包校验失败"
    tar -xzf "$tmp/acme.tar.gz" -C "$tmp"
    cd "$tmp/acme.sh-3.1.8" || die "acme.sh 安装目录无效"
    run_checked '安装 acme.sh' sh ./acme.sh --install --home "$home" "${email_args[@]}" --noprofile --no-cron
    [[ -x $ACME ]] || die "acme.sh 安装失败"
    ensure_acme_cron
)
