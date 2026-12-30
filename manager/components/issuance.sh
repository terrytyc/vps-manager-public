# 卸载只停用续期记录。仅允许恢复本脚本交付的同一域名、同一路径的完整归档。
resume_cert_record() {
    local dir=$1 file=$1/$DOMAIN.conf old=$1/$DOMAIN.conf.removed target=$CERT_DIR/.acme/$DOMAIN
    [[ -e $old || -L $old ]] || return 0
    if [[ -s $file && -n $(acme_field "$file" Le_Keylength) ]]; then return 0; fi
    if [[ -L $file ]] || ! cert_archive_valid "$DOMAIN" "$old" ||
       [[ $(acme_field "$old" Le_RealFullChainPath) != "$target/fullchain.crt" ||
          $(acme_field "$old" Le_RealKeyPath) != "$target/private.key" ]]; then
        die "停用归档不符合 EC-384 交付要求，保留原文件"
    fi
    if [[ -s $file ]] && ! cmp -s -n "$(stat -c %s "$file")" "$file" "$old"; then
        die '现存证书记录与停用归档冲突，保留两份记录'
    fi
    mv -fT -- "$old" "$file"
    log "已重新启用 $DOMAIN 的完整签发与续期记录"
}
# 仅识别脚本生成的同域名首装临时证书。续期与已停用的归档另行处理。
cert_temporary() {
    local crt=$CERT_DIR/fullchain.crt
    [[ -s $crt && $(cert_curve "$crt") == secp384r1 &&
       $(openssl x509 -in "$crt" -noout -subject -nameopt RFC2253 2>/dev/null) == "subject=CN=$DOMAIN,O=Xray temporary certificate" ]] &&
        cert_key_matches "$crt" "$CERT_DIR/private.key"
}

# 预览只识别未完成的首装。程序已安装不等于证书已经签发并交付。
cert_setup_incomplete() {
    [[ ! -e $CERT_DIR/.acme/active && ! -L $CERT_DIR/.acme/active ]] || return 1
    cert_temporary || { cert_ready && cert_record_matches "$DOMAIN" "$CERT_DIR/fullchain.crt"; }
}

# acme.sh 会先建立域名目录再联系 CA。只允许空目录或同一申请留下的配置、密钥与 CSR。
# 有签发、停用、交付痕迹或归属不清时，保留整个归档，绝不通过删除或强制签发来重试。
cert_first_issue_safe() (
    local dir=$1 conf=$1/$DOMAIN.conf key=$1/$DOMAIN.key state=$CERT_DIR/.acme f
    cert_temporary || exit 1
    [[ ! -L $state && ! -L $state/$DOMAIN && ! -L $dir &&
       ( ! -e $state || -d $state ) && ( ! -e $state/$DOMAIN || -d $state/$DOMAIN ) ]] || exit 1
    for f in "$state/active" "$state/$DOMAIN"/{type,fullchain.crt,private.key}; do
        [[ ! -e $f && ! -L $f ]] || exit 1
    done
    [[ -e $dir ]] || exit 0
    [[ -d $dir ]] || exit 1
    shopt -s dotglob nullglob
    local -a files=("$dir"/*)
    ((${#files[@]})) || exit 0
    for f in "${files[@]}"; do
        [[ ! -L $f && -f $f && $(stat -c %h "$f") == 1 ]] || exit 1
        case $f in
            "$conf"|"$key") ;;
            "$dir/$DOMAIN.csr"|"$dir/$DOMAIN.csr.conf") [[ -s $key ]] || exit 1 ;;
            *) exit 1 ;;
        esac
    done
    [[ -s $conf ]] || exit 1
    awk -v domain="$DOMAIN" -v root="$WEB_DIR" '
        /^[[:space:]]*$/ {next}
        !/^Le_[[:alnum:]_]+=/ {exit 1}
        {
            k=substr($0,1,index($0,"=")-1); v=substr($0,length(k)+2)
            if (seen[k]++) exit 1
            if (v ~ /^\047[^\047]*\047$/) v=substr(v,2,length(v)-2)
            if (k=="Le_Domain") d=v
            else if (k=="Le_Webroot") w=v
            else if (k=="Le_Keylength" && v=="ec-384") next
            else if (k=="Le_Alt" && (v=="" || v=="no")) next
            else if (k=="Le_API" && v=="https://acme-v02.api.letsencrypt.org/directory") next
            else if (k ~ /^Le_(LinkOrder|OrderFinalize)$/ && v ~ /^https:\/\/acme-v02\.api\.letsencrypt\.org\//) next
            else if (k ~ /^Le_(Pre|Post|Renew)Hook$/ && v=="") next
            else exit 1
        }
        END {if (d!=domain || w!=root) exit 1}
    ' "$conf" || exit 1
    if [[ -e $key ]]; then
        [[ -s $key && $(acme_field "$conf" Le_Keylength) == ec-384 ]] || exit 1
        openssl pkey -in "$key" -passin pass: -noout -text_pub 2>/dev/null |
            awk '/ASN1 OID: secp384r1$/ {ok=1} END {exit !ok}' || exit 1
    fi
)

issue_cert() (
    local home=${ACME%/*} state=$CERT_DIR/.acme pending=$CERT_DIR/.acme/$DOMAIN rc=0
    local crt=$CERT_DIR/fullchain.crt record=$home/${DOMAIN}_ecc action=issue
    [[ $DOMAIN =~ ^[a-zA-Z0-9.-]+$ && $DOMAIN != *..* ]] || die "证书域名无效"
    local hook=/root/config_xray.sh
    [[ -s $hook && -f $hook && ! -L $hook && -f $SELF ]] && cmp -s "$SELF" "$hook" ||
        die '当前版本与 /root/config_xray.sh 不一致，未更改证书回调。请先同步受管脚本。'
    if ! nginx_check || ! systemctl is-active --quiet nginx; then die "签发前请先启动 Nginx"; fi

    # 先核对已有文件再安装 acme.sh。仅在提交启用的维护计划时启动 cron。
    if [[ $(cert_curve "$crt") != secp384r1 || -e $home/$DOMAIN || -L $home/$DOMAIN ||
          -L $record || ( -e $pending/type && $(<"$pending/type") != ecc ) ]]; then
        log "现有证书或归档不符合 EC-384 标准，保留原证书和续期方式，未申请"
        cert_ready || die "当前证书无效，请先检查原签发方式"
        return 0
    fi
    if cert_ready; then
        if ! cmp -s "$record/fullchain.cer" "$crt"; then
            log "当前证书有效但没有相同的 ACME 记录，保留原证书及续期方式，不发起签发"
            return 0
        fi
    elif ! cmp -s "$record/fullchain.cer" "$crt" && ! cert_temporary; then
        die "现有证书未匹配受管归档，保留原文件，未申请"
    fi
    if [[ ${DAILY_DEFER:-0} != 1 ]]; then stack_plan_exists verify || :; fi
    if [[ -e $record/fullchain.cer || -L $record/fullchain.cer ]]; then
        [[ -f $record/fullchain.cer && ! -L $record/fullchain.cer && -f $record/$DOMAIN.key && ! -L $record/$DOMAIN.key ]] ||
            die '归档证书或私钥路径异常，保留原文件，未申请。'
        if verify_cert_pair "$record/fullchain.cer" "$record/$DOMAIN.key" "$DOMAIN"; then
            action=reuse
        elif openssl verify -no_check_time -verify_hostname "$DOMAIN" -purpose sslserver \
             -untrusted "$record/fullchain.cer" "$record/fullchain.cer" >/dev/null 2>&1 &&
             ! openssl x509 -in "$record/fullchain.cer" -noout -checkend 0 >/dev/null; then
            action=renew
        else
            die "归档证书或密钥验证失败，保留原文件，未申请"
        fi
        cb_before edit acme || die '证书归档备份失败，未接管'
        resume_cert_record "$record"
        cert_archive_valid "$DOMAIN" "$record/$DOMAIN.conf" || die "归档不是完整的 EC-384 记录，保留原文件，未申请"
    else
        cert_first_issue_safe "$record" || die '证书目录存在未确认的签发或交付记录，保留现有文件，未申请。'
        acme_http_check "$DOMAIN" || die '本机 HTTP-01 验证失败，未向 CA 提交申请。'
        cb_before edit acme || die '证书签发前备份失败，未提交'
    fi
    install_acme
    install -d -m 700 "$state" "$pending"
    case $action in
        reuse) log "复用本地 EC-384 证书，更新安装路径及续期回调" ;;
        renew)
            XRAY_CERT_ADOPT_TYPE=ecc run_checked '续期 EC-384 证书' "$ACME" --home "$home" --renew -d "$DOMAIN" --ecc ||
                die "已到期的 EC-384 归档续期失败，请检查原续期记录" ;;
        issue)
            log '申请 EC-384 证书，等待 HTTP-01 验证'
            ( umask 022; run_acme_checked '签发 EC-384 证书' "$ACME" --home "$home" --issue -d "$DOMAIN" --webroot "$WEB_DIR" \
                --server letsencrypt --keylength ec-384 ) || rc=$?
            [[ $rc == 0 || $rc == 2 ]] || die "证书签发失败，请检查域名解析及 HTTP 80 端口" ;;
    esac
    if ! cert_archive_valid "$DOMAIN" "$record/$DOMAIN.conf" ||
       ! verify_cert_pair "$record/fullchain.cer" "$record/$DOMAIN.key" "$DOMAIN"; then
        die "未取得有效的 EC-384 证书，未改动部署文件"
    fi

    # --install-cert 会同步调用回调。仅本次进程传递接管标记，成功后再记录。
    export XRAY_CERT_ADOPT_TYPE=ecc
    run_checked '部署证书和续期回调' "$ACME" --home "$home" --install-cert -d "$DOMAIN" --ecc \
        --key-file "$pending/private.key" --fullchain-file "$pending/fullchain.crt" \
        --reloadcmd "XRAY_CERT_DOMAIN=$DOMAIN /bin/bash $hook --reload-cert" || die "证书接管未完成，请检查回调结果"
    if ! cert_ready || ! cert_record_matches "$DOMAIN" "$crt"; then die "安装后的证书未通过校验"; fi
    mark_cert_active "$DOMAIN"
)


# 不加载 acme.sh 的配置脚本，仅读取本机记录中需要的字段。
acme_field() {
    awk -v k="$2=" 'index($0,k)==1 {s=substr($0,length(k)+1); sub(/^\047/,"",s); sub(/\047$/,"",s); print s;exit}' "$1"
}
# acme.sh 以数值时间判断续期，字符串仅供显示。允许在日检间隔内刚进入续期窗口。
cert_renew_epoch() {
    local rec=${ACME%/*}/${1}_ecc/$1.conf next expires now
    next=$(acme_field "$rec" Le_NextRenewTime) || return 1
    expires=$(cert_time "$CERT_DIR/fullchain.crt" enddate) || return 1
    now=$(date +%s) || return 1
    [[ $next =~ ^[1-9][0-9]{8,10}$ && $expires =~ ^[1-9][0-9]{8,10}$ ]] || return 1
    ((next < expires && next + 90000 >= now)) || return 1
    printf '%s\n' "$next"
}
acme_schedule() {
    local t
    daily_load || return 1
    [[ $DAILY_ACME == true ]] || return 2
    t=$(daily_checked_time) || return 1
    if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row 续期检查 "每日 $t" 北京时间
    else log "ACME 续期检查 每日北京时间 $t"; fi
}
acme_http_check() (
    local root=$WEB_DIR/.well-known/acme-challenge probe result
    [[ -d $root ]] || die "缺少 HTTP-01 验证目录"
    probe=$(mktemp "$root/xray-check-XXXXXXXXXXXX") || die "无法创建 HTTP-01 验证文件"
    trap 'rm -f -- "$probe"' EXIT
    printf '%s' "${probe##*/}" > "$probe" && chmod 644 "$probe" || die "无法写入 HTTP-01 验证文件"
    result=$(curl -qfsS --noproxy '*' --max-time 5 --resolve "$1:80:127.0.0.1" \
        "http://$1/.well-known/acme-challenge/${probe##*/}") || die "Nginx 验证文件请求失败"
    [[ $result == "${probe##*/}" ]] || die "HTTP-01 路径返回内容不匹配"
    if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row HTTP-01 本机通过 "$WEB_DIR"
    else log "Nginx 本机 HTTP-01 验证目录可用 $WEB_DIR"; fi
)
cert_served() {
    local label=$1 p=$2 host=$3 actual expected
    local -a tls_args=()
    if [[ $label == Xray ]]; then tls_args=(-alpn h2); fi
    if [[ $label == 'AdGuard Home DoQ' ]]; then tls_args=(-quic -alpn doq); fi
    [[ $p =~ ^[0-9]{1,5}$ && $p -gt 0 && $p -le 65535 ]] || die "$label 证书检查端口无效"
    expected=$(openssl x509 -in "$CERT_DIR/fullchain.crt" -noout -fingerprint -sha256)
    actual=$(timeout 6 openssl s_client -connect "127.0.0.1:$p" -servername "$host" "${tls_args[@]}" -verify_hostname "$host" \
        -verify_return_error </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null) ||
        die "$label 端口 $p 本机 TLS 检查失败"
    [[ -n $actual && $actual == "$expected" ]] || die "$label 端口 $p 提供的证书与磁盘不符"
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        local port_label
        printf -v port_label '端口 %-5s' "$p"
        ui_row "$label" "$port_label" 指纹一致
    else log "$label 端口 $p 已加载当前证书"; fi
}
# 握手成功后也可能留有未完成的交付记录，只有明确重试才可清除。
cert_pending_services() {
    local id label names='' base=$CERT_DIR/.acme
    for id in nginx xray agh; do
        [[ -e $base/$id.pending || -L $base/$id.pending ]] || continue
        case $id in nginx) label=Nginx ;; xray) label=Xray ;; agh) label='AdGuard Home' ;; esac
        names+="${names:+、}$label"
    done
    printf '%s' "$names"
}
cert_callbacks_ready() {
    local callbacks
    callbacks=$(cert_pending_services) || return 1
    if [[ -n $callbacks ]]; then
        log "$callbacks 证书回调待重试，请在 4 → 4 → 2 重试部署回调。"
        return 1
    fi
}
cert_delivery_ready() {
    cert_callbacks_ready && cert_ready
}
check_acme() (
    local name rec callback next when hook pending agh agh_host ng p xport listeners
    require_v2 site
    [[ -x $ACME ]] || die "未检测到 acme.sh，菜单 4 → 4 → 1 可安装或接管"
    [[ -d $CERT_DIR/.acme ]] || die "尚未完成证书接管，请进入菜单 4 → 4 核对"
    if [[ ${1-} == passive ]]; then
        exec 8<"$CERT_DIR/.acme/reload.lock"
    else
        exec 8>>"$CERT_DIR/.acme/reload.lock"
    fi
    flock -w 5 8 || die "证书正在切换，稍后再检查"
    cert_callbacks_ready || exit 1
    cert_ready || die "线上证书链、域名、有效期或私钥检查失败"
    name=$(active_cert_domain) || die "没有匹配的 ACME 接管记录"
    cert_record_matches "$name" "$CERT_DIR/fullchain.crt" || die "当前证书与受管 EC-384 归档不匹配"
    pending=$CERT_DIR/.acme/$name
    rec=${ACME%/*}/${name}_ecc/$name.conf
    [[ $(acme_field "$rec" Le_RealFullChainPath) == "$pending/fullchain.crt" &&
       $(acme_field "$rec" Le_RealKeyPath) == "$pending/private.key" ]] || die "ACME 证书交付路径与接管记录不匹配"
    callback=$(acme_field "$rec" Le_ReloadCmd)
    if [[ $callback == __ACME_BASE64__START_*__ACME_BASE64__END_ ]]; then
        callback=${callback#__ACME_BASE64__START_}
        callback=$(printf %s "${callback%__ACME_BASE64__END_}" | base64 -d) || die "回调记录无效"
    fi
    hook="XRAY_CERT_DOMAIN=$name /bin/bash /root/config_xray.sh --reload-cert"
    [[ $callback == "$hook" && -s /root/config_xray.sh ]] || die "ACME 回调未指向受管脚本"
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        ui_row 域名 "$name" EC-384
        ui_row 证书部署 "交付路径与回调一致"
    else log "ACME $name (EC-384) 证书、交付路径与回调一致"; fi
    if declare -F cert_expiry_text >/dev/null; then
        if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row 证书到期 "$(cert_expiry_text)"
        else log "证书到期  $(cert_expiry_text)"; fi
    fi
    next=$(cert_renew_epoch "$name") || die '续期时间异常、已错过日检窗口或晚于证书到期，请核对 ACME 记录'
    if when=$(TZ=Asia/Shanghai date -d "@$next" '+%F %T' 2>/dev/null); then
        if [[ ${UI_VIEW:-0} == 1 ]]; then ui_row 续期窗口 "$when" '北京时间 · 当前记录'
        else log "ACME 计划续期时间（北京时间） $when"; fi
    fi
    if ! daily_load; then die '维护设置异常'; fi
    if [[ $DAILY_ACME == false ]]; then
        log '提示 已关闭 ACME 自动续期，请手动维护证书或用 5 → 3 → 7 开启。'
    elif [[ ${1-} != passive ]]; then acme_schedule || die '统一维护计划或 cron 异常，请在 5 → 3 核对'
    else systemctl is-active --quiet cron || die "定时服务未运行"
    fi
    systemctl is-active --quiet nginx || die "Nginx 未运行"
    ng=$(nginx_cert_users)
    agh=$(agh_cert_users)
    if [[ $ng != @nginx* ]] && { [[ -e $BARK_SITE || -L $BARK_SITE ]] || ! retained_http_only; }; then
        die "Nginx 未引用当前证书路径"
    fi
    check_cert_names "$CERT_DIR/fullchain.crt" "$ng"$'\n'"$agh"
    if [[ ${1-} == passive ]]; then
        [[ -d $WEB_DIR/.well-known/acme-challenge ]] || die "缺少 HTTP-01 验证目录"
    else
        acme_http_check "$name"
    fi
    if [[ ${UI_VIEW:-0} == 1 ]]; then ui_title '本机 TLS 握手'; fi
    if ! retained_http_only; then
        cert_served Nginx 8443 "$DOMAIN"
        cert_served Nginx 8444 "$DOMAIN"
    fi
    if managed_bark; then cert_served Bark 65432 "$DOMAIN"; fi
    if ((P_TLS)); then
        xport=$(xray_cert_port) || die "无法读取 Xray 证书配置"
        listeners=$(ss -H -lntp "sport = :$P_TLS") || die "无法核验独立 TLS 监听进程"
        if [[ $xport == "$P_TLS" && $listeners == *'"xray"'* ]]; then
            systemctl is-active --quiet xray || die "Xray 未运行"
            xray_cert_access_ready || die "Xray 无法读取当前证书或私钥"
            cert_served Xray "$P_TLS" "$DOMAIN"
        elif [[ $listeners == *'"nginx"'* ]]; then
            log "独立 TLS 端口仍由 Nginx 提供"
            cert_served Nginx "$P_TLS" "$DOMAIN"
        else
            die "独立 TLS 端口或 Xray 证书路径不匹配"
        fi
    fi
    if [[ $agh == @agh* && -f $AGH_UNIT ]] && grep -Fxq "User=$AGH_USER" "$AGH_UNIT"; then
        agh_cert_access_ready || die 'AdGuard Home 无法读取当前证书或私钥'
    fi
    if [[ $agh == @agh* ]] && service_paused AdGuardHome; then
        log 'AdGuard Home 已主动暂停，未检查在线证书。'
    elif [[ $agh == @agh* ]]; then
        systemctl is-active --quiet AdGuardHome || die "AdGuard Home 未运行"
        agh_host=$(sed -n '2p' <<<"$agh")
        while read -r p _; do
            case $p in
                @port=*) cert_served 'AdGuard Home' "${p#*=}" "${agh_host:-$DOMAIN}" ;;
                @doq=*) cert_served 'AdGuard Home DoQ' "${p#*=}" "${agh_host:-$DOMAIN}" ;;
            esac
        done <<<"$agh"
    fi
    if [[ ${UI_VIEW:-0} == 1 ]]; then
        printf "\\n"
        ui_row 检查结果 本机通过 "未测试公网 HTTP-01"
    else log "本机检查通过，未申请、续签证书或重启服务。外网 HTTP-01 可达性需单独确认。"; fi
)
