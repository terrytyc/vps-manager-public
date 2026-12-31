FIELDS=(DOMAIN ID SID PRIV PUB P_VIS P_REAL P_TLS REAL_PATH TLS_PATH DOMAIN_STRATEGY)
MODE=full SERVER_IP='' LIGHT_AGH=0 TLS_WAS_DISABLED=0
is_light() { [[ ${MODE:-full} == light ]]; }
light_installed() {
    local file=${1:-$STATE_DIR/settings.json}
    [[ -f $file && ! -L $file ]] && jq -e '.version==2 and .MODE=="light"' "$file" >/dev/null 2>&1
}
INITIAL_PORTS=''
reset_profile() {
    MODE=${1:-full} SERVER_IP='' LIGHT_AGH=0 TLS_WAS_DISABLED=0
    DOMAIN='' ID='' SID='' PRIV='' PUB=''
    INITIAL_READY=0 INITIAL_TARGET_FILE='' INSTALL_AGH_HASH='' INSTALL_AGH_PASSWORD='' INSTALL_BARK_TOKEN=''
    initial_reset_sections
    # 端口的上次值由 LAST_$k 间接读取，仅在停用时保存。
    # shellcheck disable=SC2034
    LAST_P_VIS='' LAST_P_REAL='' LAST_P_TLS=''
    DOMAIN_STRATEGY=ForceIPv4
    P_VIS=${2:-} P_REAL=${3:-} P_TLS=${4:-} REAL_PATH=${5:-} TLS_PATH=${6:-}
    if is_light; then
        P_VIS=${P_VIS:-0} P_TLS=${P_TLS:-0}
        DNS_JSON=$(light_dns)
    else DNS_JSON=$(dns_default); fi
    INITIAL_PORTS=''
}
defaults() {
    reset_profile "$@"
    local uuid
    if [[ -z $P_VIS || -z $P_REAL || -z $P_TLS ]]; then random_ports; fi
    if [[ -z $REAL_PATH || -z $TLS_PATH ]]; then
        IFS= read -r uuid </proc/sys/kernel/random/uuid || die '无法生成随机路径'
        REAL_PATH=${REAL_PATH:-/${uuid:0:8}${uuid:9:4}}
        TLS_PATH=${TLS_PATH:-/${uuid:24}/}
    fi
}
# 每份草稿一次取出已用端口，只给缺少值的入口随机分配。0 表示手动停用。
random_ports() {
    local field port listeners='' tries
    if command -v ss >/dev/null && listeners=$(ss -H -lntu 2>/dev/null); then INITIAL_PORTS=' '; fi
    for field in P_VIS P_REAL P_TLS; do
        [[ -z ${!field} ]] || continue
        for ((tries=0; tries<64; tries++)); do
            port=$((20000 + RANDOM % 12000))
            [[ $port != "$P_VIS" && $port != "$P_REAL" && $port != "$P_TLS" &&
               $listeners != *":$port "* ]] || continue
            printf -v "$field" '%s' "$port"
            if [[ -n $INITIAL_PORTS ]]; then INITIAL_PORTS+="$port "; fi
            break
        done
        [[ -n ${!field} ]] || die '未能随机选取空闲端口，请手动指定。'
    done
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
    local raw k i=0
    INITIAL_PORTS=''
    local -a fields=(MODE SERVER_IP TLS_WAS_DISABLED "${FIELDS[@]}" LAST_P_VIS LAST_P_REAL LAST_P_TLS DNS_JSON) values
    [[ -f $1 && ! -L $1 ]] || die '管理参数文件缺失或路径异常'
    # 一次解析并校验整份配置。只向固定字段赋值，不执行输入内容。
    raw=$(jq -ers --args '
        def check($ok; $msg): if $ok then . else error($msg) end;
        def line: (type=="string" and (test("[\\r\\n\\x00]")|not));
        check(length==1 and (.[0]|type=="object" and .version==2); "仅支持一份 V2 管理参数") | .[0] |
        (if has("MODE") then .MODE else "full" end) as $mode |
        check($mode=="full" or $mode=="light"; "未知的部署模式") |
        (if $mode=="light" then
            check(.SERVER_IP | line and test("^[0-9A-Fa-f:.]+$"); "轻量模式缺少服务器 IP") |
            check((has("TLS_WAS_DISABLED")|not) or .TLS_WAS_DISABLED=="1"; "轻量模式保留的 TLS 开关状态无效") |
            [.SERVER_IP, (.TLS_WAS_DISABLED // "0")]
         else ["","0"] end) as $extra |
        [$ARGS.positional[] as $k | .[$k] | check(line; "缺少有效的 V2 参数 \($k)")] as $fixed |
        [("P_VIS","P_REAL","P_TLS") as $k | if .[$k]=="0" then (.["LAST_"+$k] // "") else "" end |
            check(line and (.=="" or (test("^[1-9][0-9]{0,4}$") and tonumber<=65535)); "保留的独立端口无效")] as $last |
        check(.dns|type=="object"; "缺少有效的 V2 DNS 参数") |
        $mode, $extra[], $fixed[], $last[], (.dns|tojson)' "${FIELDS[@]}" <"$1") ||
        die '请核对 settings.json'
    mapfile -t values <<<"$raw"
    ((${#values[@]} == ${#fields[@]})) || die '管理参数不完整'
    for k in "${fields[@]}"; do printf -v "$k" '%s' "${values[i++]}"; done
    validate_strategy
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
