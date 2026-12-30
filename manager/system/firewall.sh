# 每行输出编号、端口/协议、是否受管、地址族、是否全网放行、是否标准无注释 TCP 规则。
# 旧 TCP 标记保持不变。未指定协议的自定义规则同时约束 TCP 和 UDP，不能接管。
ufw_list() {
    local raw=${1-}
    if ((!$#)); then raw=$(LC_ALL=C ufw status numbered) || return 1; fi
    [[ $raw == 'Status: active'* ]] || return 1
    awk '/^\[[ ]*[0-9]+\]/ {
        id=$0; sub(/^\[ */,"",id); sub(/\].*/,"",id)
        sub(/^\[ *[0-9]+\] +/,"")
        rule=$0; sub(/[ \t]+#.*/,"",rule); comment=substr($0,length(rule)+1)
        family=(rule ~ / \(v6\)/ ? 6 : 4)
        gsub(/ \(v6\)/,"",rule); $0=rule comment
        if ($3=="OUT" || $3=="FWD") next
        port=$1; sub(/\/(tcp|udp)$/,"",port)
        if (port !~ /^[0-9]+$/) next
        allowed=($2=="ALLOW" && $3=="IN" && $4=="Anywhere" && (NF==4 || $5=="#"))
        if ($1==port) {
            print id,port"/tcp",0,family,allowed,0
            print id,port"/udp",0,family,allowed,0
            next
        }
        tag="xray-manager-"port ($1==port"/udp" ? "-udp" : "")
        managed=(allowed && $5=="#" && $6==tag && NF==6)
        bare=(allowed && $1==port"/tcp" && NF==4)
        print id,$1,managed,family,allowed,bare
    }' <<<"$raw"
}

ufw_ssh_ports() {
    local listeners row client sport host port extra socket
    listeners=$(ss -H -lntp) || return 1
    # SSH_CONNECTION 的最后一项是连接实际到达本机的端口，兼容 ssh.socket 与非标准端口。
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        read -r client sport host port extra <<<"$SSH_CONNECTION"
        if [[ -n $client && -n $host && $sport =~ ^[0-9]+$ && $port =~ ^[1-9][0-9]{0,4}$ &&
              $port -le 65535 && -z $extra ]]; then printf '%s\n' "$port"; fi
    fi
    # sshd-session 持有的本地转发端口不是 SSH 服务端口。
    awk '/"sshd"/ && $4 !~ /^(127\.|\[::1\]:)/ {p=$4;sub(/^.*:/,"",p);if(p~/^[1-9][0-9]*$/ && p<=65535) print p}' <<<"$listeners"
    if systemctl is-active --quiet ssh.socket; then
        socket=$(systemctl show -p Listen --value ssh.socket) || return 1
        for row in $socket; do
            port=${row##*:}
            if [[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] &&
                awk -v p="$port" '$4 ~ (":"p"$") {found=1} END {exit !found}' <<<"$listeners"; then
                printf '%s\n' "$port"
            fi
        done
    fi
}

# 手动停止只影响当前进程。保留已设为开机启动的受管组件端口，避免重启后无法访问。
ufw_service_wanted() {
    systemctl is-active --quiet "$1" || systemctl is-enabled --quiet "$1"
}
ufw_ports() {
    local mode=$1 state=$STATE_DIR/settings.json ports p tls light=0
    # 初装或切换尚未发布 settings，按本次目标模式准备规则。日常同步只读已部署参数。
    if [[ $mode == initial || ! -e $state ]]; then
        if is_light; then light=1; fi
    elif light_installed "$state"; then light=1; fi
    if ((!light)); then
        if [[ $mode == initial || -f $SITE ]] || ufw_service_wanted xray; then echo 80/tcp; fi
        # HTTP-01 站点和旧备份可能只有 TCP，以实际发布的站点及入站为准。
        if site_h3 "$SITE" && { [[ $mode == initial ]] || ufw_service_wanted nginx; }; then echo 443/udp; fi
    fi
    if [[ $mode == initial ]] || ufw_service_wanted xray; then
        echo 443/tcp
        if [[ $mode == initial && $light == 1 ]]; then
            for p in "$P_VIS" "$P_REAL"; do if [[ $p != 0 ]]; then echo "$p/tcp"; fi; done
        elif [[ -s $state ]]; then
            ports=$(jq -er 'if .version!=2 then error("V2 required") else [.P_VIS,.P_REAL,(if .MODE=="light" then "0" else .P_TLS end)][] |
                tonumber | if .<0 or .>65535 or .!=floor then error("invalid port") else . end end' "$state") || return 1
            for p in $ports; do if [[ $p != 0 ]]; then echo "$p/tcp"; fi; done
            tls=${ports##*$'\n'}
            if [[ $tls != 0 ]] && xray_h3 "$CONF" "$tls"; then echo "$tls/udp"; fi
        fi
    fi
    # 轻量模式可选的本机 DNS 无公网入口，亦不为其他站点开放端口。
    if ((light)); then return 0; fi
    if [[ -s $AGH_CONF ]] && ufw_service_wanted AdGuardHome &&
        awk '/^[a-z]/{tls=($1=="tls:")} tls && $1=="enabled:" {enabled=($2=="true")}
            tls && $1=="port_https:" {https=($2==1029)} END{exit !(https && enabled)}' "$AGH_CONF"; then
        echo 1029/tcp
    fi
    if managed_bark && ufw_service_wanted nginx && bark_managed && bark_configured &&
       { bark_running || systemctl is-enabled --quiet bark-server; }; then
        echo 65432/tcp
    fi
    return 0
}

ufw_wanted() {
    local ssh=$1 mode=$2 ports
    ports=$(ufw_ports "$mode") || return 1
    # sort -nu 会把同号的 TCP 和 UDP 合并。
    { awk 'NF {print $1"/tcp"}' <<<"$ssh"; printf '%s\n' "$ports"; } | awk 'NF' | sort -Vu
}

ufw_h3_changed() {
    if "$1" "$2"; then ! "$1" "$3"; else "$1" "$3"; fi
}

ufw_families() {
    awk -v p="$1" '$2==p && $5 {v[$4]=1} END{if(v[4])printf 4;if(v[6])printf 6}' <<<"$2"
}

ufw_pair_kind() {
    awk -v p="$1" '$2==p {n++; family[$4]++; tagged+=$3; open+=$5; bare+=$6}
        END {
            if (!n) print "missing"
            else if (family[4]>1 || family[6]>1) print "duplicate"
            else if (tagged+bare!=n || open!=n) print "custom"
            else if (n!=2) print "partial"
            else if (tagged==2) print "managed"
            else if (bare==2) print "bare"
            else print "mixed"
        }' <<<"$2"
}

# 只读。只核对所需端口和带本脚本标记的旧端口，不接管用户自有服务。
ufw_audit() {
    local rows ssh wanted p state count=0 unmarked=''
    rows=$(ufw_list) || { issue 'UFW 未启用或无法读取规则'; return 0; }
    ssh=$(ufw_ssh_ports | sort -un) || { issue '无法核对 SSH 端口'; return 0; }
    [[ -n $ssh ]] || { issue '未检测到 SSH 端口'; return 0; }
    wanted=$(ufw_wanted "$ssh" existing) || { issue '无法读取 UFW 所需端口'; return 0; }
    for p in $wanted; do
        state=$(ufw_pair_kind "$p" "$rows")
        case $state in
            managed) count=$((count+1)) ;;
            bare) unmarked+=" $p" ;;
            mixed) note "UFW $p 双栈管理标记不一致" ;;
            missing) issue "UFW 缺少 $p 放行规则" ;;
            partial) issue "UFW $p 未完整放行 IPv4 和 IPv6" ;;
            duplicate) issue "UFW $p 同一地址族存在重复或冲突规则" ;;
            *) note "UFW $p 使用自定义策略，请单独核对" ;;
        esac
    done
    if [[ -n $unmarked ]]; then note "UFW 双栈 TCP 未标记$unmarked，可用 5 → 5 → 2 同步"; fi
    while read -r p; do
        if ! grep -Fxq "$p" <<<"$wanted"; then note "UFW 存在旧受管端口 $p"; fi
    done < <(awk '$3==1 {print $2}' <<<"$rows" | sort -Vu)
    ui_row UFW "$count 组双栈放行规则的管理标记一致"
}

# 无参数时仅补标，任何目标不符合标准即整批停止。主动整机同步传入目标列表时跳过自定义规则。
# 使用 UFW 原生命令更新相同规则的注释，绝不删除、插入或停用。先全量预检，SSH 最后处理。
cb_before_ufw() {
    if (( ! ${cb_ufw_saved:-0} )); then
        cb_before edit system || return 1
        cb_ufw_saved=1
    fi
}

ufw_standardize() {
    local ssh ports p raw rows added kind expected current id4 id6
    local -a todo=()
    ssh=$(ufw_ssh_ports | sort -un) || return 1
    [[ -n $ssh ]] || { log '未识别 SSH 监听，停止补标'; return 1; }
    if (($#)); then ports=$1; else ports=$(ufw_wanted "$ssh" existing) || return 1; fi
    raw=$(ufw_numbered) || return 1
    rows=$(ufw_list "$raw") || return 1
    added=$(LC_ALL=C ufw show added) || return 1
    for p in $ports; do
        [[ $p == */tcp ]] || continue
        [[ $p =~ ^[1-9][0-9]{0,4}/tcp$ && ${p%/*} -le 65535 ]] || return 1
        kind=$(ufw_pair_kind "$p" "$rows") || return 1
        if [[ $kind == managed ]]; then continue; fi
        if [[ $kind != bare ]] || ! grep -Fxq "ufw allow $p" <<<"$added"; then
            if (($#)); then
                if [[ $kind == bare ]]; then log "保留 $p 的非标准规则"; fi
                continue
            fi
            log "UFW $p 不满足双栈补标条件，未修改"; return 1
        fi
        LC_ALL=C ufw --dry-run allow "$p" comment "xray-manager-${p%/*}" >/dev/null || return 1
        if grep -Fxq "${p%/*}" <<<"$ssh"; then todo+=("$p"); else todo=("$p" "${todo[@]}"); fi
    done
    for p in "${todo[@]}"; do
        current=$(ufw_numbered) || return 1
        [[ $current == "$raw" ]] || { log 'UFW 规则已变化，停止补标'; return 1; }
        id4=$(awk -v p="$p" '$2==p && $4==4 && $6 {print $1}' <<<"$rows")
        id6=$(awk -v p="$p" '$2==p && $4==6 && $6 {print $1}' <<<"$rows")
        [[ $id4 =~ ^[1-9][0-9]*$ && $id6 =~ ^[1-9][0-9]*$ ]] || return 1
        expected=$(sed -E "/^\\[ *($id4|$id6)\\]/s/$/ # xray-manager-${p%/*}/" <<<"$raw") || return 1
        cb_before_ufw || return 1
        LC_ALL=C run_checked "标记 UFW $p" ufw allow "$p" comment "xray-manager-${p%/*}" || return 1
        raw=$(ufw_numbered) || return 1
        [[ $raw == "$expected" ]] || { log "UFW $p 核对失败，停止其余操作"; return 1; }
    done
    if ((${#todo[@]})); then log "UFW 已核对并标记 ${#todo[@]} 个双栈 TCP 端口"; fi
}
ufw_numbered() {
    LC_ALL=C ufw status numbered | sed -E 's/[[:blank:]]+$//; s/[[:blank:]]+# / # /'
}
stack_fw_check() {
    local rows ssh wanted p families missing=''
    rows=$(ufw_list) || die "无法读取正在运行的 UFW 规则，请核对防火墙状态"
    ssh=$(ufw_ssh_ports | sort -un) || die "无法检测 SSH 的监听端口"
    [[ -n $ssh ]] || die "未检测到 SSH 监听，无法核对远程访问"
    wanted=$(ufw_wanted "$ssh" existing) || die "无法核对受管服务端口"
    for p in $wanted; do
        families=$(ufw_families "$p" "$rows")
        case "$families" in
            46) continue ;;
            4) missing+=" $p(v6)" ;;
            6) missing+=" $p(v4)" ;;
            *) missing+=" $p(v4/v6)" ;;
        esac
    done
    [[ -z $missing ]] || die "UFW 未检测到全来源放行的端口：$missing，请核对自定义访问策略和双栈设置"
    log "UFW 已检测到双栈放行规则 $(paste -sd, <<<"$wanted")"
}
ufw_tag() {
    local name=${1%/tcp}
    printf 'xray-manager-%s' "${name/\//-}"
}
ufw_add() {
    local p=$1 rows=$2 v6=$3 families tag
    if awk -v p="$p" '$2==p && !$3 {hit=1} END {exit !hit}' <<<"$rows"; then
        if [[ $(ufw_pair_kind "$p" "$rows") == bare ]]; then return 0; fi
        log "UFW $p 有自定义访问策略，保留原规则，未扩大来源范围"
        return 0
    fi
    families=$(ufw_families "$p" "$rows")
    if [[ -z $families || $families == 6 || ( $families == 4 && $v6 == 1 ) ]]; then
        cb_before_ufw || return 1
        tag=$(ufw_tag "$p")
    fi
    case "$families" in
        '') LC_ALL=C run_checked "放行 $p" ufw allow "$p" comment "$tag" ;;
        4) if ((v6)); then LC_ALL=C run_checked "放行 $p" ufw allow proto "${p#*/}" from ::/0 to any port "${p%/*}" comment "$tag"; fi ;;
        6) LC_ALL=C run_checked "放行 $p" ufw allow proto "${p#*/}" from 0.0.0.0/0 to any port "${p%/*}" comment "$tag" ;;
        46) : ;;
    esac
}
ufw_remove() {
    local p=$1 rows id previous=''
    while :; do
        rows=$(ufw_list) || return 1
        if [[ -n $previous && $rows == "$previous" ]]; then log "UFW 删除未生效，保留其余规则"; return 1; fi
        previous=$rows
        id=$(awk -v p="$p" '$2==p && $3==1 {n=$1} END{print n}' <<<"$rows")
        [[ $id =~ ^[0-9]+$ ]] || return 0
        cb_before_ufw || return 1
        LC_ALL=C run_checked "移除旧 UFW 规则" ufw --force delete "$id" || return 1
    done
}

# 仅整机安装显式传 full。先核对 SSH 和未启用时的历史规则，再添加放行项，最后才启用。
ufw_first_enable() {
    local ssh=$1 wanted=$2 added p
    [[ -n $ssh ]] || die "未识别实际 SSH 端口，保持 UFW 停用"
    added=$(LC_ALL=C ufw show added) || die "无法读取已有 UFW 配置，未启用"
    if grep -E '^ufw ' <<<"$added" | grep -Ev '^ufw allow [1-9][0-9]*(/(tcp|udp))?( comment .*)?$' >/dev/null; then
        die "停用中的 UFW 含自定义策略，保留原规则。请先确认 SSH 可达并手动启用，再重新同步"
    fi
    cb_before_ufw || die '防火墙备份失败，未启用'
    for p in $ssh $wanted; do
        if [[ $p != */* ]]; then p+=/tcp; fi
        if grep -Eq "^ufw allow ${p%/*}(/${p#*/})?( comment .*)?$" <<<"$added"; then continue; fi
        LC_ALL=C run_checked "放行 $p" ufw allow "$p" comment "$(ufw_tag "$p")" || die "未能放通 $p，未启用 UFW"
        added+=$'\n'"ufw allow $p"
    done
    LC_ALL=C run_checked '启用 UFW' ufw --force enable
    run_checked '设置 UFW 开机启动' systemctl enable ufw
}

firewall_sync() {
    local cb_ufw_saved=0
    local mode=${1:-existing} status rows wanted before p ssh v6=1
    [[ $mode == existing || $mode == full ]] || die "防火墙同步模式无效"
    if ! type -P ufw >/dev/null; then
        if [[ $mode != full ]]; then log "未安装 UFW，保留现有防火墙状态"; return 0; fi
        apt_refresh
        log "安装 UFW"
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run_checked '安装 UFW' apt-get -y --no-remove install ufw
    fi
    status=$(LC_ALL=C ufw status) || die "无法查询 UFW 状态"
    if [[ $status == 'Status: inactive'* && $mode != full ]]; then log "UFW 已停用，保留原状态"; return 0; fi
    [[ $status == 'Status: active'* || $status == 'Status: inactive'* ]] || die "UFW 状态异常，未修改"
    ssh=$(ufw_ssh_ports | sort -un) || die "无法识别 SSH 监听端口，未修改 UFW"
    local scope=existing
    if [[ $mode == full && ${2:-} == initial ]]; then scope=initial; fi
    wanted=$(ufw_wanted "$ssh" "$scope") || die "无法核对受管服务端口，未修改 UFW"
    for p in $wanted; do
        [[ $p =~ ^[1-9][0-9]{0,4}/(tcp|udp)$ && ${p%/*} -le 65535 ]] || die "无效的防火墙端口"
    done
    if [[ -f /etc/default/ufw ]] && grep -Eiq '^[[:space:]]*IPV6=["'\'']?no' /etc/default/ufw; then
        v6=0; log "UFW 已禁用 IPv6，保留系统 IPv6 策略，请核对上游访问控制"
    fi
    if [[ $status == 'Status: inactive'* ]]; then ufw_first_enable "$ssh" "$wanted"; fi
    rows=$(ufw_list) || die "无法核对 UFW 规则"
    before=$(awk '$3==1 {print $2}' <<<"$rows" | sort -Vu)
    if [[ ${2:-} == linked ]]; then
        [[ -n ${3:-} ]] || die '缺少联动端口清单'
        # 先按整机实时状态计算需要的规则，避免移除仍被其他服务复用的端口。
        wanted=$(awk -v scope=",$3," 'NF && index(scope,"," $1 ",")' <<<"$wanted")
        before=$(awk -v scope=",$3," 'NF && index(scope,"," $1 ",")' <<<"$before")
    fi
    for p in $wanted; do ufw_add "$p" "$rows" "$v6" || die "无法同步 UFW $p"; done
    # 切换期间先增后减，旧入口在新服务通过检查后的最终同步中清理。
    if [[ $scope == initial ]] && { is_light || light_installed "$STATE_DIR/settings.json"; }; then return 0; fi
    # 旧规则未核对时仍允许其他调用方继续，分项卸载需要保留 existing 待办。
    if [[ -z $ssh ]]; then
        if [[ -v ufw_cleanup_skipped ]]; then ufw_cleanup_skipped=1; fi
        log "未识别 SSH 监听，跳过清理旧规则"
        return 0
    fi
    if [[ $mode == full && ${2:-} != initial && $v6 == 1 ]]; then
        ufw_standardize "$wanted" || die 'UFW 补标核对失败，已停止清理'
    fi
    if [[ ! -s $STATE_DIR/settings.json ]] && { [[ $scope == initial ]] || ufw_service_wanted xray; }; then
        if [[ -v ufw_cleanup_skipped ]]; then ufw_cleanup_skipped=1; fi
        if [[ ${2:-} != initial ]]; then log "未找到 Xray 管理参数，已放通必要端口，暂不清理旧规则"; fi
        return 0
    fi
    for p in $before; do
        if ! grep -Fxq "$p" <<<"$wanted"; then ufw_remove "$p" || die "无法移除 UFW 旧规则 $p"; fi
    done
    if [[ ${2:-} != initial ]]; then log "UFW 已核对 SSH 和受管端口 $(paste -sd, <<<"$wanted")"; fi
}
