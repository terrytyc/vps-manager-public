xray_cert_access_ready() {
    local dir=${1:-$CERT_DIR}
    runuser -u xray -- test -r "$dir/fullchain.crt" && runuser -u xray -- test -r "$dir/private.key"
}

# 仅修改部署文件，不跟随外部链接，也不修改 ACME 暂存、归档目录或与其共享的硬链接。
cert_pair_files_ok() {
    local dir=$1 file
    [[ $(realpath -e -- "$CERT_DIR") == "$CERT_DIR" && -d $dir && ! -L $dir ]] || return 1
    if [[ $dir != "$CERT_DIR" ]]; then
        [[ ${dir%/*} == "$CERT_DIR" && ${dir##*/} =~ ^\.xray-pair\.[[:alnum:]]{8}$ ]] || return 1
    fi
    for file in "$dir/fullchain.crt" "$dir/private.key"; do
        [[ -f $file && ! -L $file && $(stat -c '%u:%h' "$file") == 0:1 ]] || return 1
    done
}
grant_xray_cert_pair() {
    local dir=$1
    cert_pair_files_ok "$dir" || return 1
    chown root:root "$dir/fullchain.crt" || return 1
    chmod 644 "$dir/fullchain.crt" || return 1
    chown root:xray "$dir/private.key" || return 1
    chmod 640 "$dir/private.key" || return 1
    chmod a+x "$CERT_DIR" "$dir" || return 1
    # 若之前只有 AdGuard Home，chmod 改的是 ACL 掩码，仍需明确开放属组读取。
    if ! xray_cert_access_ready "$dir"; then
        setfacl -m g::r--,m::r-- -- "$dir/private.key" && xray_cert_access_ready "$dir"
    fi
}

agh_cert_access_ready() {
    local dir=${1:-$CERT_DIR}
    agh_user_valid && [[ $(stat -Lc '%u:%a' "$dir/private.key") == 0:640 ]] &&
        getfacl -cp -- "$dir/private.key" | grep -Fxq "user:$AGH_USER:r--" &&
        runuser -u "$AGH_USER" -- sh -c '
            for f do [ ! -w "$f" ] && : <"$f" || exit 1; done
        ' sh "$dir/fullchain.crt" "$dir/private.key"
}
grant_agh_cert_pair() {
    local dir=$1 group
    agh_user_valid && cert_pair_files_ok "$dir" || return 1
    case $(stat -c %G "$dir/private.key") in
        xray) group='r--' ;;
        root) group='---' ;;
        *) return 1 ;;
    esac
    # 只授权当前部署私钥，保留 Xray 读取；不让 DNS 进程加入 Xray 组。
    chmod 644 "$dir/fullchain.crt" && chmod a+x "$CERT_DIR" "$dir" &&
        setfacl --set="u::rw-,u:$AGH_USER:r--,g::$group,m::r--,o::---" -- "$dir/private.key" &&
        agh_cert_access_ready "$dir"
}

# 调用方已持有 reload.lock。证书回调也走这里，禁止再次加锁。
cert_pair_access() {
    local dir=$CERT_DIR id file acl
    if [[ -L $dir/.xray-current ]]; then
        id=$(readlink "$dir/.xray-current")
        [[ $id =~ ^\.xray-pair\.[[:alnum:]]{8}$ ]] || die "证书目录指针异常"
        for file in fullchain.crt private.key; do
            [[ $(readlink "$dir/$file") == ".xray-current/$file" ]] || die "证书链接异常，不修改权限"
        done
        dir=$dir/$id
    fi
    case $1 in
        xray) grant_xray_cert_pair "$dir" && xray_cert_access_ready ;;
        agh) grant_agh_cert_pair "$dir" && agh_cert_access_ready ;;
        revoke-agh)
            cert_pair_files_ok "$dir" || return 1
            acl=$(getfacl -cp -- "$dir/private.key") || return 1
            [[ $acl == *"user:$AGH_USER:"* ]] || return 0
            setfacl -x "u:$AGH_USER" -- "$dir/private.key" ;;
        *) return 1 ;;
    esac
}
cert_access_change() (
    local dir=$CERT_DIR
    [[ -d $dir && $(realpath -e -- "$dir") == "$dir" && ! -L $dir/.acme && ! -L $dir/.acme/reload.lock ]] ||
        die "证书目录异常"
    install -d -m 700 "$dir/.acme" || exit 1
    exec 8>>"$dir/.acme/reload.lock" || exit 1
    flock -w 45 8 || die "正在切换证书，请稍后重试"
    cert_pair_access "$1" || die "无法设置受管证书权限（$1），请检查证书路径、服务账号和文件系统 ACL"
)
ensure_xray_cert_access() { cert_access_change xray; }
agh_ensure_cert_access() { cert_access_change agh; }
agh_release_cert_access() {
    if declare -F light_installed >/dev/null && light_installed; then return 0; fi
    [[ -e $CERT_DIR/private.key ]] || return 0
    cert_access_change revoke-agh
}

# ACME 回调是独立进程。以已部署入站的真实证书路径和端口识别服务。
xray_cert_port() {
    local file=${CONF:-/etc/xray/config}/06_tls_xhttp_standalone.json
    if xray_intentionally_absent; then return 0; fi
    [[ -f $file ]] || return 0
    jq -r --arg crt "$CERT_DIR/fullchain.crt" --arg key "$CERT_DIR/private.key" '
        [.inbounds[] | select(.streamSettings.security=="tls")] as $tls |
        [$tls[] | select(any(.streamSettings.tlsSettings.certificates[]?;
            .certificateFile==$crt and .keyFile==$key)) | .port | tonumber] as $ports |
        if ($ports|length)==0 then empty
        elif ($ports|length)!=($tls|length) or ($ports|unique|length)!=1 then error("TLS 入站的端口或证书路径不一致")
        else $ports[0] | select(. >= 1 and . <= 65535 and floor == .) end' "$file"
}

cert_curve() {
    openssl x509 -in "$1" -noout -text 2>/dev/null | awk '/ASN1 OID:/ {print $NF}'
}

cert_key_matches() {
    local chain=$1 key=$2 pub1 pub2
    [[ -s $chain && -s $key ]] || return 1
    pub1=$(openssl x509 -in "$chain" -pubkey -noout 2>/dev/null) || return 1
    pub2=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || return 1
    [[ -n $pub1 && $pub1 == "$pub2" ]]
}
verify_cert_pair() {
    cert_key_matches "$1" "$2" &&
        openssl verify -verify_hostname "$3" -purpose sslserver -untrusted "$1" "$1" >/dev/null 2>&1
}
cert_ready() {
    local dir=${1:-$CERT_DIR}
    verify_cert_pair "$dir/fullchain.crt" "$dir/private.key" "${2:-$DOMAIN}"
}
