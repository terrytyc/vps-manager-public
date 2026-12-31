FIELDS=(DOMAIN ID SID PRIV PUB P_VIS P_REAL P_TLS REAL_PATH TLS_PATH DOMAIN_STRATEGY)
MODE=full SERVER_IP='' LIGHT_AGH=0 TLS_WAS_DISABLED=0
is_light() { [[ ${MODE:-full} == light ]]; }
light_installed() {
    local file=${1:-$STATE_DIR/settings.json}
    [[ -f $file && ! -L $file ]] && jq -e '.version==2 and .MODE=="light"' "$file" >/dev/null 2>&1
}
defaults() {
    MODE=${1:-full} SERVER_IP='' LIGHT_AGH=0 TLS_WAS_DISABLED=0
    DOMAIN='' ID='' SID='' PRIV='' PUB=''
    INITIAL_READY=0 INITIAL_TARGET_FILE='' INSTALL_AGH_HASH='' INSTALL_AGH_PASSWORD='' INSTALL_BARK_TOKEN=''
    initial_reset_sections
    # 端口的上次值由 LAST_$k 间接读取，仅在停用时保存。
    # shellcheck disable=SC2034
    LAST_P_VIS='' LAST_P_REAL='' LAST_P_TLS=''
    P_VIS=7777 P_REAL=6666 P_TLS=5555 REAL_PATH=/reality-xhttp TLS_PATH=/tls-xhttp/
    DOMAIN_STRATEGY=ForceIPv4
    DNS_JSON=$(dns_default)
    if is_light; then
        P_VIS=0 P_TLS=0
        DNS_JSON=$(light_dns)
    fi
}
outbound_strategy() {
    jq -er '.outbounds[] | select(.tag=="z_direct_outbound" and .protocol=="freedom")
        | .streamSettings.sockopt.domainStrategy | strings' "$1/z_direct_outbound.json"
}
validate_strategy() {
    case $DOMAIN_STRATEGY in
        ForceIPv4|UseIPv4) ;;
        *) die "出站域名解析策略仅支持 ForceIPv4 或 UseIPv4" ;;
    esac
}
render_outbound() {
    validate_strategy
    jq --indent 2 -n --arg strategy "$DOMAIN_STRATEGY" '{
        outbounds:[{protocol:"freedom",tag:"z_direct_outbound",settings:{},
                    streamSettings:{sockopt:{domainStrategy:$strategy,tcpFastOpen:true}}}]
    }'
}
save_state() {
    local k last
    {
        for k in "${FIELDS[@]}"; do printf '%s\n%s\n' "$k" "${!k}"; done
        if is_light; then
            printf 'MODE\nlight\nSERVER_IP\n%s\n' "$SERVER_IP"
            # 仅在历史端口来自手动停用时标记。旧轻量配置沿用原有的升级恢复行为。
            if [[ $TLS_WAS_DISABLED == 1 && -n ${LAST_P_TLS:-} ]]; then printf 'TLS_WAS_DISABLED\n1\n'; fi
        fi
        for k in P_VIS P_REAL P_TLS; do
            last=LAST_$k
            if [[ ${!k} == 0 && -n ${!last:-} ]]; then printf '%s\n%s\n' "$last" "${!last}"; fi
        done
        printf 'dns\n%s\n' "$(jq -ce . <<<"$DNS_JSON")"
    } | jq -Rn 'reduce inputs as $k ({}; .[$k]=input) | .dns |= fromjson | .version=2' > "$1"
}
read_state() {
    local k v
    if [[ ! -f $1 || -L $1 ]] || ! jq -es 'length==1 and .[0].version==2' "$1" >/dev/null; then
        die "仅支持 version 为 2 的 settings.json，请核对管理参数"
    fi
    # 未标注模式的 V2 文件保持原有字节格式。轻量模式中 DOMAIN 只用于 REALITY 的目标与 SNI。
    MODE=$(jq -er 'if has("MODE") then .MODE else "full" end | select(.=="light" or .=="full")' "$1") ||
        die '未知的部署模式，请检查 settings.json'
    SERVER_IP='' TLS_WAS_DISABLED=0
    if is_light; then
        SERVER_IP=$(jq -er '.SERVER_IP | strings | select(test("^[0-9A-Fa-f:.]+$"))' "$1") ||
            die '轻量模式缺少服务器 IP'
        TLS_WAS_DISABLED=$(jq -er 'if has("TLS_WAS_DISABLED") then .TLS_WAS_DISABLED | select(.=="1") else "0" end' "$1") ||
            die '轻量模式保留的 TLS 开关状态无效'
    fi
    for k in "${FIELDS[@]}"; do
        v=$(jq -er --arg k "$k" '.[$k]|strings' "$1") || die "缺少有效的 V2 参数 $k"
        printf -v "$k" '%s' "$v"
    done
    for k in P_VIS P_REAL P_TLS; do
        v=''
        if [[ ${!k} == 0 ]]; then
            v=$(jq -er --arg k "LAST_$k" '.[$k] // "" | strings' "$1") || die '保留的独立端口格式错误'
            if [[ -n $v ]]; then [[ $v =~ ^[1-9][0-9]{0,4}$ && $v -le 65535 ]] || die '保留的独立端口无效'; fi
        fi
        printf -v "LAST_$k" '%s' "$v"
    done
    validate_strategy
    DNS_JSON=$(jq -ce '.dns|objects' "$1") || die "缺少有效的 V2 DNS 参数"
}
# 已部署时绝不以初装文件覆盖现用参数。
load_config() {
    local file=$STATE_DIR/settings.json
    if [[ -e $file || -L $file ]]; then
        read_state "$file"
    else
        [[ ! -L $CONF && ( ! -e $CONF || -d $CONF ) ]] || die "配置目录路径异常"
        if [[ -d $CONF && -n $(find "$CONF" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
            die "配置目录非空且缺少 V2 管理参数，保留原文件并停止操作"
        fi
        # 全新系统的预检阶段可能还未安装 jq。
        if [[ ${1-} != preflight ]]; then initial_require; fi
    fi
}
# 客户端导出仅包含公钥。
keypair() {
    local pair public
    if [[ $PRIV == r ]]; then
        pair=$("$XRAY" x25519) || die 'Xray 生成密钥失败'
        PRIV=$(awk -F': *' '$1=="PrivateKey" || $1=="Private key" {print $2}' <<<"$pair")
    fi
    [[ $PRIV =~ ^[A-Za-z0-9_-]{43}$ ]] || die 'REALITY 私钥格式无效'
    # RFC 8410 的 X25519 PKCS#8 / SubjectPublicKeyInfo。私钥只通过管道传递给 OpenSSL。
    public=$(printf '%s' "$PRIV" | python3 -ISB -c '
import base64, subprocess, sys
key = sys.stdin.buffer.read()
raw = base64.urlsafe_b64decode(key + b"=")
if base64.urlsafe_b64encode(raw).rstrip(b"=") != key:
    sys.exit(1)
der = bytes.fromhex("302e020100300506032b656e04220420") + raw
result = subprocess.run(["openssl","pkey","-inform","DER","-pubout","-outform","DER"],
                        input=der, capture_output=True, check=True).stdout
if len(result) != 44 or result[:-32] != bytes.fromhex("302a300506032b656e032100"):
    sys.exit(1)
print(base64.urlsafe_b64encode(result[-32:]).decode().rstrip("="))
' 2>/dev/null) || die 'REALITY 私钥校验失败，请核对密钥及 OpenSSL'
    PUB=$public
}
validate_settings() {
    local p path used=' 22 80 443 853 1029 3000 8080 8081 8443 8444 18081 18082 18083 53335 8111 65432 '
    validate_domain
    validate_strategy
    if is_light; then
        [[ $P_TLS == 0 ]] || die '轻量模式不支持 TLS XHTTP 端口'
        light_endpoint ip "$SERVER_IP" || die '服务器 IP 无效'
    fi
    [[ $ID =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ || ( -n $ID && $(LC_ALL=C printf %s "$ID" | wc -c) -le 30 ) ]] || die "ID 需为 UUID 或最多 30 字节的自定义 ID"
    [[ $SID =~ ^([[:xdigit:]]{2}){1,8}$ ]] || die "ShortID 需为 2 至 16 位偶数长度十六进制"
    for p in "$P_VIS" "$P_REAL" "$P_TLS"; do
        [[ $p != 0 ]] || continue
        [[ $p =~ ^[1-9][0-9]{0,4}$ && $p -le 65535 && $used != *" $p "* ]] || die "端口 $p 无效、保留或重复"
        used+="$p "
    done
    for path in "$REAL_PATH" "$TLS_PATH"; do
        [[ $path =~ ^/[a-zA-Z0-9_./~-]+$ && $path != *..* && $path != *//* && $path != /.well-known* ]] || die "XHTTP 路径无效"
    done
    [[ $TLS_PATH == */ ]] || die "TLS XHTTP 路径应以 / 结尾"
    [[ $PRIV == r || $PRIV =~ ^[A-Za-z0-9_-]{43}$ ]] || die "私钥格式无效"
    if [[ ${1:-} != fields ]]; then keypair; fi
}
