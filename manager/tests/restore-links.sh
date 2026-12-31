#!/usr/bin/env bash
# 临时文件系统和 UFW 账本。使用发行脚本中的归档、预览、应用和防火墙同步函数。
# shellcheck disable=SC1090,SC2034,SC2218
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "restore-links failed at line $LINENO" >&2' ERR
candidate=${1:-$box/app.sh}
if ((!$#)); then python3 -B "$(dirname "$0")/../build.py" -o "$candidate" >/dev/null; fi
source <(sed -e '/^main "\$@"/d; /^SELF=/d' -e "s|/etc/cron|$box/cron|g" "$candidate")
WORK=$box/work live=$box/live db=$box/db events=$box/events
mkdir -p "$WORK" "$live$STATE_DIR"
cb_root(){ printf %s "$live"; }
cb_xray_removed(){ return 1; }
lock_manager(){ :; }
daily_is_scheduled(){ return 0; }
xm_schedule_time(){ echo 03:15; }
daily_read_root(){ daily_render 03:15 >"$1"; }
cb_daily_restore(){ [[ $1 == 03:15 ]]; }
yesno(){ return 0; }
systemctl(){
    case $* in 'is-active --quiet cron') : ;; 'is-enabled cron') echo enabled ;; *) return 1 ;; esac
}
ufw_ssh_ports(){ echo 2222; }
ufw_ports(){ printf '%s\n' 443/tcp 443/udp 7411/tcp 7411/udp; }
run_checked(){ [[ $2 == ufw ]] || return 90; shift 2; ufw "$@"; }
printf '#!/bin/sh\nexit 88\n' >"$box/ufw"
chmod 700 "$box/ufw"
PATH=$box:$PATH
ufw(){
    local key src='' tag
    case "$*" in
        status) echo 'Status: active' ;;
        'status numbered') echo 'Status: active'; awk '{printf "[%2d] %s\n",NR,$0}' "$db" ;;
        'allow '*)
            if [[ $2 == proto ]]; then key=$9/$3; src=$5; tag=${11}
            else key=$2; tag=$4; fi
            echo "$key $src" >>"$events"
            if [[ $src != ::/0 ]]; then echo "$key ALLOW IN Anywhere # $tag" >>"$db"; fi
            if [[ $src != 0.0.0.0/0 ]]; then echo "$key (v6) ALLOW IN Anywhere (v6) # $tag" >>"$db"; fi ;;
        *) return 89 ;;
    esac
}
daily_os_only
daily_json >"$live$STATE_DIR/daily.json"
for port in 443/tcp 443/udp 7411/tcp 7411/udp 2222/tcp; do
    ufw allow "$port" comment "$(ufw_tag "$port")"
done
echo '8888/tcp ALLOW IN Anywhere # private' >>"$db"
info=$(cb_sysinfo system)
jq -e '.time=="03:15" and (.ufw|length)==10 and (.ufw|index("443/udp/6")!=null)' <<<"$info" >/dev/null
id=$(cb_capture edit '' system)
cb_details "$id" >"$box/details"
grep -q 'IPv6.*443/udp' "$box/details"
cb_restore "$id" system >"$box/out" 2>&1
grep -q '无需恢复' "$box/out"
tac "$db" >"$box/reordered"; mv "$box/reordered" "$db"
[[ $(cb_capture edit '' system) == same ]]
sed -i '/^443\/udp (v6)/d' "$db"
family=$(cb_capture edit '' system)
[[ $family != same && -n $family && $(cb_capture edit '' system) == same ]]
sed -i '/^7411\/udp /d' "$db"
protocol=$(cb_capture edit '' system)
[[ $protocol != same && -n $protocol && $(cb_capture edit '' system) == same ]]
: >"$events"
cb_restore "$id" system >"$box/out" 2>&1
[[ $(cb_sysinfo system) == "$info" && $(wc -l <"$events") == 2 ]]
grep -Fxq '443/udp ::/0' "$events"
grep -q '^7411/udp ' "$events"
grep -q '8888/tcp ALLOW IN Anywhere # private' "$db"
echo 'PASS 规则顺序不影响去重，区分缺失单个地址族与整个 UDP 规则，实际应用仅补缺项'
ufw allow 9999/tcp comment xray-manager-9999
stale=$(cb_capture manual stale system)
sed -i '/^9999/d; /^7411\/udp ALLOW/d' "$db"
: >"$events"
cb_restore "mix:system=$stale" system >"$box/out" 2>&1
[[ $(cat "$events") == '7411/udp 0.0.0.0/0' && $(cb_sysinfo system) == "$info" ]]
echo 'PASS 组合恢复按本机服务计算需要的放行项，归档的过期端口不会被重新开放'

# 同一手动恢复点包含 Bark 和备份策略，系统包没有主机文件。
(
    live=$box/policy-bark
    mkdir -p "$live$STATE_DIR" "$live$BARK_DATA" "$live${BARK_UNIT%/*}" "$live${BARK_BIN%/*}" "$live/etc/sysctl.d"
    cb_sysinfo(){ printf '{"time":"%s","ufw":[]}\n' "${schedule:-none}"; }
    touch "$live$BARK_BIN"
    chmod 700 "$live$BARK_BIN"
    bark_render_unit >"$live$BARK_UNIT"
    echo archived >"$live$BARK_DATA/bark.db"
    policy=$(cb_policy)
    cb_engine policy-write "$(jq -c '.keep=3' <<<"$policy")" "$policy"
    point=$(cb_capture manual combined bark system)
    store=$live/root/bak/components
    jq -e '.metadata.parts.system.roots=={}' "$store/$point/manifest.json" >/dev/null
    cb_engine policy-write "$policy" "$(cb_policy)"
    echo current >"$live$BARK_DATA/bark.db"
    file=$live/etc/sysctl.d/99-zz-xray-buffer.conf
    for key in net.ipv4.tcp_{r,w}mem; do
        echo "$key = 4096 65536 16777216" >>"$file"
        echo '4096 65536 4194304' >>"$live$STATE_DIR/tcp.original"
        echo '4096 65536 16777216' >"$live/$key"
    done
    cp "$file" "$box/saved-tcp"
    tuning_can_write(){ :; }
    tuning_read(){ cat "$live/$1"; }
    tuning_set(){ echo "$2" >"$live/$1"; echo tuning >>"$events"; }
    firewall_sync(){ echo ufw >>"$events"; }
    cb_daily_restore(){ echo daily >>"$events"; }
    systemctl(){
        case $* in
            "stop $BARK_SERVICE") touch "$box/stopped" ;;
            "start $BARK_SERVICE") rm "$box/stopped" ;;
            "is-active --quiet $BARK_SERVICE") [[ ! -e $box/stopped ]] ;;
            *) exit 99 ;;
        esac
    }
    bark_wait(){ [[ ! -e $box/wait ]] ; }
    record=$store/.restore-$point.json
    stat(){
        if [[ $* == "-c %a:%u $record" ]]; then command stat -c '%a:0' "$record"
        else command stat "$@"; fi
    }
    : >"$events"
    touch "$box/wait"
    if cb_restore "$point" bark system >"$box/out" 2>&1; then exit 1; fi
    jq -e '.phase=="services" and .changed=="bark" and .services.ufw==null and .params==[]' "$record" >/dev/null
    [[ $(<"$live$BARK_DATA/bark.db") == archived && $(cb_policy | jq .keep) == 3 ]]
    # 模拟旧版进度带入全量 UFW。即使目标机随后有计划，也只应继续应用 Bark。
    jq '.changed="bark system" | .services.ufw="1"' "$record" >"$box/old-record"
    mv "$box/old-record" "$record"
    rm "$box/wait"
    schedule=03:15 cb_restore "$point" bark system >"$box/out" 2>&1
    [[ ! -e $record && ! -s $events ]]
    cmp "$file" "$box/saved-tcp"
    for key in net.ipv4.tcp_{r,w}mem; do [[ $(tuning_read "$key") == '4096 65536 16777216' ]]; done
    echo 'PASS 联合恢复 Bark 和仅含策略的系统包，发布及重试均不改动主机 TCP、防火墙或维护计划'
)

live=$box/uninstalled
mkdir -p "$live$STATE_DIR" "$live$CERT_DIR/.acme" "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
daily_json >"$live$STATE_DIR/daily.json"
original=$(cb_capture manual original system)
rm "$live$STATE_DIR/daily.json"
echo '{"installed":false,"mode":"off"}' >"$live$STATE_DIR/security.json"
echo example.invalid >"$live$CERT_DIR/.acme/active"
echo nginx >"$live$NG_MAIN"
echo device >"$live$BARK_DATA/bark.db"
cb_engine retained-seal
residue=$(cb_engine retained-backup '{"time":"none","ufw":[]}' 2>"$box/log")
cb_engine verify "$residue"
mkdir "$box/conflict"
if cb_engine preview "$residue" "$box/conflict" "$info" system 2>"$box/log"; then exit 91; fi
grep -q '卸载后留存资料' "$box/log"
(
cb_restore(){ echo "$*"; }
ui_multi(){ printf -v "$1" %s 9; }
rows=$(cb_engine choices)
[[ $(awk '$3!="skip"' <<<"$rows") == $'system\t'"$original"$'\tmanual\tfull' ]]
grep -Fqx $'system\t'"$residue"$'\tskip\t卸载后留存资料' <<<"$rows"
[[ $(cb_ui_mix | tail -1) == "mix:system=$original system" ]]
echo unit >"$live$BARK_UNIT"
[[ $(cb_cli_restore "$residue") == "$residue bark" ]]
echo 'PASS 卸载留存资料不替代原计划，单点只选可恢复的数据，按组件默认选卸载前系统设置'
)

# 普通一键安装走 cb_capture install，不能依赖“恢复前留存”的专用命令。
for keep in 1 7; do (
    live=$box/install-$keep
    mkdir -p "$live$STATE_DIR" "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
    policy=$(cb_policy)
    cb_engine policy-write "$(jq -c --argjson keep "$keep" '.keep=$keep' <<<"$policy")" "$policy"
    daily_json >"$live$STATE_DIR/daily.json"
    echo '{"installed":true,"mode":"enforce"}' >"$live$STATE_DIR/security.json"
    echo device >"$live$BARK_DATA/bark.db"
    echo unit >"$live$BARK_UNIT"
    original=$(cb_capture install '' bark system)
    rm "$live$STATE_DIR/daily.json" "$live$BARK_UNIT"
    echo '{"installed":false,"mode":"off"}' >"$live$STATE_DIR/security.json"
    cb_engine retained-seal
    daily_is_scheduled(){ return 1; }
    residue=$(cb_capture install '' xray nginx acme agh bark system 2>"$box/log")
    cb_engine verify "$original"
    cb_engine verify "$residue"
    manifest=$live/root/bak/components/$residue/manifest.json
    jq -e '.metadata.parts.system.partial=="retained" and .metadata.parts.bark.partial=="data"' "$manifest" >/dev/null
    [[ $(cb_capture install '' bark system 2>"$box/log") == same ]]
    # 实机重装还可能先移走旧证书、配置和卸载记录，只留下注册库与已停用的系统设置。
    rm "$live$STATE_DIR/uninstalled.json"
    [[ $(cb_capture install '' bark system 2>"$box/log") == same ]]
    # 只迁移恢复点，用清单区分卸载留存资料与完整系统备份。
    target=$box/empty-$keep
    mkdir -p "$target/root"
    cp -a "$live/root/bak" "$target/root/"
    live=$target
    manifest=$live/root/bak/components/$residue/manifest.json
    cb_engine verify "$residue"
    cb_engine finish-restore
    cb_engine verify "$original"
    [[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"{print $2}') == "$original" ]]
    for spec in "$residue" "mix:system=$residue"; do
        tmp=$(mktemp -d "$box/retained.XXXXXXXX")
        if cb_engine preview "$spec" "$tmp" "$info" system 2>"$box/log"; then exit 92; fi
    done
    if ((keep==1)); then
        # 当 Bark 先被轮换掉时，系统留存资料仍然不可恢复。
        mkdir -p "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
        echo device >"$live$BARK_DATA/bark.db"
        echo unit >"$live$BARK_UNIT"
        cb_capture install '' bark >/dev/null
        [[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"{print $2}') == "$original" ]]
        jq -e '.metadata.parts|keys==["system"]' "$manifest" >/dev/null
    fi
    echo "PASS 保留 $keep 份时，安装前的卸载留存资料不挤掉正常系统备份，跨机恢复也排除留存点"
); done

(
    live=$box/no-daily
    mkdir -p "$live$STATE_DIR" "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
    daily_is_scheduled(){ return 1; }
    echo device >"$live$BARK_DATA/bark.db"
    echo '{"installed":true,"mode":"enforce"}' >"$live$STATE_DIR/security.json"
    enabled=$(cb_capture install '' bark system 2>"$box/log")
    echo '{"installed":false,"mode":"off"}' >"$live$STATE_DIR/security.json"
    standalone=$(cb_capture install '' system)
    echo unit >"$live$UNIT"
    active=$(cb_capture install '' bark system 2>"$box/log")
    [[ $(cb_available "$active" 2>"$box/log") == system ]]
    rm "$live$UNIT"
    echo unit >"$live$BARK_UNIT"
    normal=$(cb_capture install '' bark system)
    [[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"{print $2}') == "$(printf '%s\n' "$normal" "$active" "$standalone" "$enabled")" ]]
    echo 'PASS 普通无计划系统、已启用防护和完整组件的系统备份仍可恢复'
)

# 同点的完整 Xray 也可能先过期。不能把剩下的仅数据 Bark 当成整机已卸载的证据。
for keep in 1 7; do (
    live=$box/deployed-$keep
    mkdir -p "$live$STATE_DIR" "$live$CONF" "$live$BARK_DATA" "$live${UNIT%/*}"
    daily_is_scheduled(){ return 1; }
    policy=$(cb_policy)
    cb_engine policy-write "$(jq -c --argjson keep "$keep" '.keep=$keep' <<<"$policy")" "$policy"
    echo '{"installed":true,"mode":"enforce"}' >"$live$STATE_DIR/security.json"
    prior=$(cb_capture install '' system)
    echo '{"installed":false,"mode":"off"}' >"$live$STATE_DIR/security.json"
    echo device >"$live$BARK_DATA/bark.db"
    echo unit >"$live$UNIT"
    echo '{}' >"$live$STATE_DIR/settings.json"
    echo '{}' >"$live$CONF/01_reality_vision_443.json"
    point=$(cb_capture install '' xray bark system 2>"$box/log")
    [[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"&&!seen++{print $2}') == "$point" ]]
    for ((k=1;k<=keep;k++)); do
        printf '{"version":%d}\n' "$k" >"$live$STATE_DIR/settings.json"
        cb_capture edit '' xray >/dev/null
    done
    cb_engine verify "$point"
    [[ ! -e $live/root/bak/components/$point/xray.tar.gz ]]
    [[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"&&!seen++{print $2}') == "$point" ]]
    [[ $(cb_available "$point" 2>"$box/log") == system ]]
    [[ $(cb_capture install '' bark system 2>"$box/log") == same ]]
    if ((keep==1)); then [[ ! -d $live/root/bak/components/$prior ]]; else cb_engine verify "$prior"; fi
    for spec in "$point" "mix:system=$point"; do
        tmp=$(mktemp -d "$box/deployed.XXXXXXXX")
        cb_engine preview "$spec" "$tmp" "$info" system
    done
    echo "PASS 保留 $keep 份时，完整 Xray 过期后仍可选择、去重并预览原系统备份"
); done

(
    live=$box/data
    mkdir -p "$live${AGH_CONF%/*}" "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
    printf 'tls: {enabled: false}\n' >"$live$AGH_CONF"
    echo database >"$live$BARK_DATA/bark.db"
    point=$(cb_capture install '' agh bark 2>"$box/log")
    cb_engine verify "$point"
    rows=$(cb_engine choices)
    [[ $(awk '$3=="skip"&&/缺少目标机服务单元/{print $1}' <<<"$rows") == $'agh\nbark' ]]
    [[ -z $(awk '$3!="skip"' <<<"$rows") ]]
    if cb_available "$point" >"$box/out" 2>"$box/log"; then exit 93; fi
    grep -q '服务单元' "$box/log"
    for key in agh bark; do
        if (cb_cli_restore "$point" "$key") >"$box/out" 2>"$box/log"; then exit 94; fi
        grep -q '服务单元' "$box/log"
        tmp=$(mktemp -d "$box/mixed.XXXXXXXX")
        if cb_engine preview "mix:$key=$point" "$tmp" "$info" "$key" 2>"$box/log"; then exit 95; fi
    done
    echo unit >"$live$BARK_UNIT"
    [[ $(cb_available "$point" 2>"$box/log") == bark ]]
    [[ $(cb_engine choices | awk '$3!="skip"{print $1}') == bark ]]
    tmp=$(mktemp -d "$box/data.XXXXXXXX")
    cb_engine preview "$point" "$tmp" "$info" bark
    rm "$live$BARK_UNIT"
    if cb_engine recheck "$point" "$tmp" "$info" bark 2>"$box/log"; then exit 96; fi
    echo unit >"$live$AGH_UNIT"
    [[ $(cb_available "$point" 2>"$box/log") == agh ]]
    echo unit >"$live$BARK_UNIT"
    [[ $(cb_available "$point") == 'agh bark' ]]
    [[ $(cb_engine choices | cut -f1) == $'agh\nbark' ]]
    echo 'PASS 单点、组合及显式恢复仅在有本机服务单元时接纳相应的仅数据备份，提交前再次核对'
)

# 无计划备份不能挤掉最后一个带计划的自动系统副本。
(
    live=$box/plan
    mkdir -p "$live$STATE_DIR" "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
    policy=$(cb_policy)
    cb_engine policy-write "$(jq -c '.keep=1' <<<"$policy")" "$policy"
    daily_json >"$live$STATE_DIR/daily.json"
    echo '{"installed":true,"mode":"enforce"}' >"$live$STATE_DIR/security.json"
    planned=$(cb_capture install '' system)
    rm "$live$STATE_DIR/daily.json"
    daily_is_scheduled(){ return 1; }
    echo '{"installed":false,"mode":"off"}' >"$live$STATE_DIR/security.json"
    unscheduled=$(cb_capture install '' system)
    echo device >"$live$BARK_DATA/bark.db"
    echo unit >"$live$BARK_UNIT"
    limited=$(cb_capture manual '' bark system)
    [[ $(cb_available "$limited" restore) == 'bark system' ]]
    tmp=$(mktemp -d "$box/nodaily.XXXXXXXX")
    cb_engine preview "$limited" "$tmp" "$(cb_sysinfo system)" system
    daily_json >"$live$STATE_DIR/daily.json"
    daily_is_scheduled(){ return 0; }
    cb_engine verify "$planned"
    [[ $(cb_available "$limited" restore 2>"$box/msg") == bark ]]
    if cb_available "$unscheduled" restore >"$box/out" 2>&1; then exit 97; fi
    if cb_engine recheck "$limited" "$tmp" "$info" system 2>"$box/msg"; then exit 98; fi
    grep -q '缺少维护计划' "$box/msg"
    [[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"{print $2}') == "$planned" ]]
    echo '{"installed":true,"mode":"observe"}' >"$live$STATE_DIR/security.json"
    next=$(cb_capture update '' system)
    cb_engine verify "$next"
    [[ ! -d $live/root/bak/components/$planned ]]
    echo 'PASS 带计划副本保留到新带计划副本接替，单点、组合和提交时均排除不适用的无计划备份'
)

# 本地临时 EC-384 证书。只访问测试目录，不启动服务或运行打包的 acme.sh。
(
    live=$box/certs
    store=$live/root/bak/components
    mkdir -p "$live$STATE_DIR" "$live$CONF" "$live${UNIT%/*}" "$live${SITE%/*}"
    policy=$(cb_policy)
    cb_engine policy-write "$(jq -c '.keep=1' <<<"$policy")" "$policy"
    DOMAIN=restore.example.invalid TLS_PATH=/sample/ REAL_PATH=/test
    ID=test SID=ab P_VIS=7413 P_REAL=7412 P_TLS=7411 DOMAIN_STRATEGY=ForceIPv4
    printf -v PRIV '%043d' 1; printf -v PUB '%043d' 2
    DNS_JSON='{"servers":["127.0.0.1"]}'
    STAGE=$live$BASE
    save_state "$STAGE/settings.json"
    cp "$STAGE/settings.json" "$live$STATE_DIR/settings.json"
    render_inbounds
    echo unit >"$live$UNIT"
    render_ng_main >"$live$NG_MAIN"
    render_site >"$live$SITE"
    cert=$live$CERT_DIR archive=$live${ACME%/*}/${DOMAIN}_ecc
    mkdir -p "$cert/.acme/$DOMAIN" "$archive"
    echo "$DOMAIN" >"$cert/.acme/active"
    echo ecc >"$cert/.acme/$DOMAIN/type"
    printf '#!/bin/sh\nexit 90\n' >"$live$ACME"
    chmod 700 "$live$ACME"
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -days 2 \
        -subj "/CN=$DOMAIN" -addext "subjectAltName=DNS:$DOMAIN" -addext extendedKeyUsage=serverAuth \
        -keyout "$cert/private.key" -out "$cert/fullchain.crt" 2>/dev/null
    export SSL_CERT_FILE=$box/test-ca.crt
    cp "$cert/fullchain.crt" "$SSL_CERT_FILE"
    cp "$cert/fullchain.crt" "$archive/fullchain.cer"
    cp "$cert/private.key" "$archive/$DOMAIN.key"
    cat >"$archive/$DOMAIN.conf" <<RECORD
Le_Domain='$DOMAIN'
Le_Webroot='$WEB_DIR'
Le_Keylength='ec-384'
Le_NextRenewTime='1234567890'
Le_RealFullChainPath='$CERT_DIR/.acme/$DOMAIN/fullchain.crt'
Le_RealKeyPath='$CERT_DIR/.acme/$DOMAIN/private.key'
Le_ReloadCmd='XRAY_CERT_DOMAIN=$DOMAIN /bin/bash /root/config_xray.sh --reload-cert'
RECORD
    good=$(cb_capture install '' xray nginx acme)
    manual=$(cb_capture manual '' xray nginx acme)
    (
        source <(declare -f read_state | sed '1s/read_state/read_state_actual/')
        read_state() { echo read >>"$box/candidate-reads"; read_state_actual "$@"; }
        DOMAIN=outer.invalid
        cb_acme_candidate "$good" stack
        [[ $(<"$box/candidate-reads") == read && $DOMAIN == outer.invalid ]]
    )
    chmod 600 "$live$ACME"
    broken=$(cb_capture install '' xray nginx acme)
    cb_engine verify "$broken"
    [[ $(cb_available "$broken" restore 2>"$box/log") == 'xray nginx' ]]
    rows=$(cb_engine choices)
    [[ $(awk '$1=="acme"&&$3=="install"{print $2}' <<<"$rows") == "$good" ]]
    grep -Fqx $'acme\t'"$broken"$'\tskip\t证书或续期文件不可用' <<<"$rows"
    cb_acme_candidate "$good" stack
    echo 'PASS 校验和通过但不可用的证书不能挤掉有效自动副本，单点和组合均跳过它'
    chmod 700 "$live$ACME"
    TLS_PATH=/unrelated/ render_site >"$live$SITE"
    mismatch=$(cb_capture install '' xray nginx acme)
    cb_acme_candidate "$mismatch"
    if cb_acme_candidate "$mismatch" stack 2>"$box/log"; then exit 99; fi
    cb_acme_candidate "$good" stack
    render_site >"$live$SITE"
    latest=$(cb_capture install '' xray nginx acme)
    cb_acme_candidate "$latest" stack
    [[ ! -d $store/$good && ! -d $store/$mismatch ]]
    cb_engine verify "$manual"
    echo 'PASS 遇到路径冲突保留可部署的三件套，新有效组合才解除保护，手动副本独立'
)
