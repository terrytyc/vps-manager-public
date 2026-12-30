# 按组件恢复时，在同一个操作进程里预检、停用写入方、发布并恢复原有运行状态。
# 预检只读取候选文件和现机依赖。CB_SVC 保存执行计划，不从归档中读取服务命令。
cb_svc_diff() {
    [[ -e $1 || -e $2 ]] && ! cmp -s -- "$1" "$2"
}
cb_svc_acme() (
    local cert=$1 home=$2 live_cert=$CERT_DIR name callback pending record
    local CERT_DIR=$cert ACME=$home/acme.sh
    [[ -f $ACME && -s $ACME && -x $ACME && ! -L $ACME ]] ||
        die '恢复点的 acme.sh 缺失、为空或不可执行，请更换证书与 ACME 恢复点。'
    cert_ready "$cert" "$DOMAIN" || die '恢复点的部署证书已过期、私钥不匹配或证书链无效。未签发，请先选择有效的证书恢复点。'
    name=$(active_cert_domain) || die '证书接管记录与站点域名不匹配。'
    cert_record_matches "$name" "$cert/fullchain.crt" || die '当前证书与 EC-384 归档、密钥或续期参数不匹配。'
    pending=$live_cert/.acme/$name
    record=$home/${name}_ecc/$name.conf
    [[ $(acme_field "$record" Le_RealFullChainPath) == "$pending/fullchain.crt" &&
       $(acme_field "$record" Le_RealKeyPath) == "$pending/private.key" ]] || die 'ACME 交付路径不匹配。'
    callback=$(acme_field "$record" Le_ReloadCmd) || exit 1
    if [[ $callback == __ACME_BASE64__START_*__ACME_BASE64__END_ ]]; then
        callback=${callback#__ACME_BASE64__START_}
        callback=$(printf %s "${callback%__ACME_BASE64__END_}" | base64 -d) || die 'ACME 回调记录无效。'
    fi
    [[ $callback == "XRAY_CERT_DOMAIN=$name /bin/bash /root/config_xray.sh --reload-cert" ]] ||
        die 'ACME 续期回调与管理脚本不匹配。'
)
cb_svc_agh() (
    local cb_host=$1 target=$2 cert=$3 tmp=$4 name=${5:-}
    mkdir -p "$tmp/agh" || exit 1
    # 用副本做配置自检，不让检查程序升级或重写待恢复的 YAML。
    if ! python3 -I -c 'import yaml' >/dev/null 2>&1; then
        yesno '检查 AdGuard Home 配置需要 python3-yaml，临时下载到预览目录？' n || exit 1
        (
            cd "$tmp/agh" || exit 1
            run_checked '下载预览工具' apt-get download python3-yaml || exit 1
            dpkg-deb -x python3-yaml_*.deb pkg
        ) || die '无法准备 YAML 解析器，未恢复。'
    fi
    if [[ ${MODE:-full} == light ]]; then
        light_agh_check "$target$AGH_CONF" "$tmp/agh/pkg/usr/lib/python3/dist-packages" ||
            die '轻量模式仅支持本机明文 DNS 和本机管理面板。'
    fi
    python3 -I - "$cb_host$AGH_CONF" "$target$AGH_CONF" "$CERT_DIR" "$cert" "$tmp" <<'PY' || exit 1
@@file tools/cb_svc_agh.py
PY
    if [[ -f $tmp/agh-tls ]]; then
        if [[ -f $tmp/agh-doq ]] && ! openssl s_client -help 2>&1 | grep -E '^[[:space:]]*-quic([[:space:]]|$)' >/dev/null; then
            die '本机 OpenSSL 不支持 DoQ 所需的 QUIC 握手，未恢复。'
        fi
        # 显式域名优先。组合恢复使用本轮站点，单独恢复仅信任现有站点或接管记录。
        if [[ -s $tmp/agh-host ]]; then name=$(<"$tmp/agh-host")
        elif [[ -z $name ]]; then
            name=$(SITE=$cb_host$SITE CERT_DIR=$cert site_cert_domain) ||
                die 'AdGuard Home 未指定域名，无法确认受管站点域名。'
        fi
        [[ -n $name ]] && cert_ready "$cert" "$name" || die 'AdGuard Home 域名与证书不匹配，请同时选择对应的证书。'
        printf '%s\n' "$name" >"$tmp/agh-host" || exit 1
    fi
    if [[ ${6:-} == seed ]]; then return 0; fi
    "$cb_host$AGH_BIN" --check-config -c "$tmp/agh/check.yaml" -w "$tmp/agh" >/dev/null 2>&1 ||
        die 'AdGuard Home 未通过配置自检。'
)
cb_svc_nginx() (
    local cb_host=$1 target=$2 cert=$3 tmp=$4 bark='' f
    [[ -s $target$NG_MAIN && -s $target$SITE ]] || die 'Nginx 主配置或受管站点缺失。'
    if site_h3 "$target$SITE"; then h3_socket 443 nginx plan; fi
    for f in "$target$SITE" "$target$BARK_SITE"; do
        [[ -f $f ]] || continue
        sed "s|$CERT_DIR/|$cert/|g" "$f" >"$tmp/${f##*/}" || exit 1
    done
    if [[ -f $target$BARK_SITE ]]; then bark=$tmp/${BARK_SITE##*/}; fi
    sed "s|$CERT_DIR/|$cert/|g;s|${SITE%/*}/|$cb_host${SITE%/*}/|g" "$target$NG_MAIN" >"$tmp/main" || exit 1
    local NG_MAIN=$cb_host$NG_MAIN SITE=$cb_host$SITE BARK_SITE=$cb_host$BARK_SITE
    nginx_preflight "$tmp/${SITE##*/}" "$tmp/main" "$bark" || exit 1
)
cb_light_live_agh() {
    local AGH_CONF=$1$AGH_CONF DOMAIN
    systemctl is-active --quiet AdGuardHome && light_agh_check "$AGH_CONF" || return 1
    # 使用恢复点的目标，避免依赖当前菜单或尚未发布的配置。只向本机 AGH 查询。
    DOMAIN=$(jq -er '.DOMAIN | strings | select(length>0)' "$2$STATE_DIR/settings.json") || return 1
    if agh_health light 2>/dev/null; then return 0; fi
    # 目标可能被自定义过滤或仅有 AAAA 记录，沿用管理面板的备用探测域名。
    [[ ${DOMAIN,,} != example.com ]] && DOMAIN=example.com agh_health light 2>/dev/null
}
# 轻量模式没有反代和证书。按同一份管理参数生成期望的入口，避免把完整模式的回落、TLS 等带回本机。
cb_light_inbounds() (
    local src=$1 STAGE=$2/light scope=$3 host=${4:-seed} dns impact
    mkdir -p "$STAGE/config" || exit 1
    cp -- "$src$STATE_DIR/settings.json" "$STAGE/settings.json" || exit 1
    render_inbounds || exit 1
    jq -cs '[.[] | .inbounds[]?] | sort_by(.port)' "$STAGE/config"/*.json >"$STAGE/expected" || exit 1
    jq -es --slurpfile expected "$STAGE/expected" '
        ($expected[0] | length)>0 and ([.[] | .inbounds[]?] | sort_by(.port))==$expected[0]' "$src$CONF"/*.json >/dev/null ||
        die 'Xray 入口与轻量模式管理参数不匹配。'
    render_dns >"$STAGE/dns" && jq -es 'length==2 and .[0]==.[1]' "$STAGE/dns" "$src$CONF/11_dns.json" >/dev/null ||
        die 'Xray DNS 与轻量模式管理参数不匹配。'
    dns=$(jq -ce '.dns' "$STAGE/dns") || exit 1
    impact=$(dns_agh_impact "$dns" 53335 light) || die '无法核对 Xray DNS。'
    if [[ $impact == none ]]; then return 0; fi
    if [[ $scope == *' agh '* ]]; then
        # 联合恢复由 cb_svc_agh 校验候选配置。已有主机还需按服务计划区分停用和恢复时暂停。
        if [[ $host == live ]]; then printf '%s\n' "$impact" >"$STAGE/agh-impact" || exit 1; fi
    elif [[ $host == live ]] && cb_light_live_agh "$cb_host" "$src"; then
        # 本次不会改动 AGH，它不在服务操作清单里，确认后需单独复查。
        printf '%s\n' "$impact" >"$STAGE/live-agh" || exit 1
    elif [[ $impact == shared ]]; then
        ui_warn 'Xray 引用了本机 AdGuard Home，未确认其可用，请核对备用 DNS。'
    else
        die 'Xray DNS 依赖本机 AdGuard Home，请检查服务和本机解析，同时恢复此组件或改选含可用备用 DNS 的恢复点。'
    fi
)
cb_svc_xray() (
    local cb_host=$1 target=$2 cert=$3 tmp=$4 site=$5 scope=$6 d=$2$CONF handover=0 udp_tls=0
    # shellcheck disable=SC2034
    local STAGE=$tmp
    [[ -x $cb_host$XRAY && -d $d && -s $target$UNIT ]] || die '未找到 Xray 程序、配置或服务单元。'
    stage_services >/dev/null 2>&1 || die '无法生成受管服务单元。'
    cmp -s "$target$UNIT" "$tmp/unit" || die 'Xray 恢复点的服务单元与当前脚本不匹配。'
    [[ $(outbound_strategy "$d") == "$DOMAIN_STRATEGY" ]] || die 'Xray 管理参数与出站策略不匹配。'
    mkdir "$tmp/config" && cp -- "$d"/*.json "$tmp/config/" || exit 1
    if [[ ${MODE:-full} != light ]]; then cp -- "$site" "$tmp/site.conf" || exit 1; fi
    jq --arg d "$tmp" '.log.access=($d+"/access.log") | .log.error=($d+"/error.log")' "$d/00_log.json" >"$tmp/config/00_log.json" || exit 1
    if ((P_TLS)); then
        xray_probe_tls "$d" "$tmp/config" "$cert" || die 'Xray 独立 TLS 端口、ALPN 或证书路径不匹配。'
        if xray_h3 "$d" "$P_TLS"; then udp_tls=$P_TLS; fi
    fi
    if [[ ${MODE:-full} == light ]]; then
        cb_light_inbounds "$target" "$tmp" "$scope" live || exit 1
    else
        jq -es --slurpfile params "$target$STATE_DIR/settings.json" \
        --argjson vis "$P_VIS" --argjson real "$P_REAL" --argjson tls "$P_TLS" --argjson udp "$udp_tls" \
        --arg domain "$DOMAIN" --arg rp "$REAL_PATH" --arg tp "$TLS_PATH" '
      [.[] | .inbounds[]?] as $ins |
      ([$ins[].port]|sort)==([443,18081,18082,$vis,$real,$tls,$udp]|map(select(.!=0))|sort) and
      all($ins[]; .settings.clients[0].id==$params[0].ID) and
      all($ins[] | .streamSettings | select(.security=="reality");
          .realitySettings.serverNames==[$domain] and .realitySettings.privateKey==$params[0].PRIV and
          .realitySettings.shortIds==[$params[0].SID]) and
      all($ins[] | select(.streamSettings.network=="xhttp");
          .streamSettings.xhttpSettings.mode=="auto" and
          .streamSettings.xhttpSettings.path==(if .port==18081 or .port==$real then $rp else $tp end))' \
        "$d"/*.json >/dev/null || die 'Xray 入口与管理参数、XHTTP 路径或模式不匹配。'
    fi
    xray_check "$cb_host$XRAY" "$tmp/config" "$cb_host$SHARE" || die 'Xray 候选配置无效。'
    check_ports 0 || exit 1
    (( !handover )) || die '不支持跨服务交换端口，请先核对受管站点。'
)
# 只预检两份受管 sysctl 文件。恢复时不加载其他 sysctl.d 文件，不降低文件句柄上限。
# 恢复早于首次调优的快照时，归档中没有 TCP 文件。删除前须先读取并应用本机原值。
cb_tcp_unset_plan() (
    local root=$1 target=$2 file=/etc/sysctl.d/99-zz-xray-buffer.conf prev=$STATE_DIR/tcp.original
    local key prior after i=0 saved f value
    local -a pairs=()
    if [[ -f $target$file ]]; then exit 0; fi
    [[ ! -e $target$prev ]] || die '恢复点中仅有 TCP 原值记录，缺少配套的缓冲文件。'
    if [[ ! -e $root$file && ! -e $root$prev ]]; then exit 0; fi
    [[ -f $root$file && ! -L $root$file && -f $root$prev && ! -L $root$prev &&
        $(stat -c %s "$root$prev") -le 256 ]] || die '本机 TCP 缓冲文件或原值记录缺失。'
    mapfile -t pairs <"$root$prev" || exit 1
    [[ ${#pairs[@]} == 2 ]] || die '本机 TCP 原值记录异常。'
    for key in net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do
        after=$(tuning_tcp_triple "${pairs[i]}") || die '本机 TCP 原值格式异常。'
        prior=$(tuning_read "$key") && prior=$(tuning_tcp_triple "$prior") || exit 1
        saved=$(tuning_setting "$key" "$root$file") || exit 1
        [[ $prior == "$saved" || $prior == "$after" ]] || die "本机 $key 与持久化值不一致，请先核对。"
        if [[ $prior != "$after" ]]; then
            tuning_can_write "$root/" "$key" || die "内核不允许写入 $key。"
        fi
        for f in "$root/etc/sysctl.conf" "$root"/{etc,run,usr/local/lib,usr/lib,lib}/sysctl.d/*.conf; do
            [[ -f $f && $f != "$root$file" ]] || continue
            value=$(tuning_setting "$key" "$f") || exit 1
            [[ -z $value ]] || die "$f 已设置 $key，请先核对。"
        done
        printf '%s|%s|%s\n' "$key" "$prior" "$after"
        i=$((i+1))
    done
)
cb_tcp_unset_apply() {
    local key prior after
    while IFS='|' read -r key prior after; do
        if [[ $prior != "$after" ]]; then tuning_set "$key" "$after" || return 1; fi
        [[ $(tuning_read "$key") == "$after" ]] || return 1
    done <"$1"
}
cb_svc_system() (
    local cb_host=$1 target=$2 f k sep value old backup=$2$STATE_DIR/tcp.original
    local -A seen=()
    local -a triples=()
    ( STATE_DIR=$target$STATE_DIR; daily_load ) || exit 1
    if [[ -e $backup ]]; then
        [[ -f $backup && $(stat -c %s -- "$backup") -le 256 ]] || die '原始 TCP 缓冲记录异常。'
        mapfile -t triples <"$backup" || exit 1
        [[ ${#triples[@]} == 2 ]] && tuning_tcp_triple "${triples[0]}" >/dev/null &&
            tuning_tcp_triple "${triples[1]}" >/dev/null || die '原始 TCP 缓冲记录无效。'
    fi
    for f in /etc/sysctl.d/99-xray.conf /etc/sysctl.d/99-zz-xray-buffer.conf; do
        [[ -f $target$f ]] || continue
        while read -r k sep value || [[ -n $k ]]; do
            [[ -n $k && $k != '#'* ]] || continue
            [[ $sep == '=' && $k =~ ^[a-zA-Z0-9._-]+$ && -z ${seen[$k]:-} ]] || die '调优文件存在重复或无效设置。'
            seen[$k]=1
            if [[ $f == *-buffer.conf && $k != net.ipv4.tcp_rmem && $k != net.ipv4.tcp_wmem ]]; then
                die 'TCP 缓冲文件包含无关参数。'
            fi
            case $k in
                fs.nr_open) [[ $value == 1048576 ]] || exit 1 ;;
                fs.file-max) [[ $value == 1000000 ]] || exit 1 ;;
                net.core.default_qdisc) [[ $value == fq ]] || exit 1 ;;
                net.ipv4.tcp_congestion_control) [[ $value == bbr ]] || exit 1 ;;
                net.ipv4.tcp_fastopen) [[ $value == 3 ]] || exit 1 ;;
                net.core.somaxconn|net.core.netdev_max_backlog|net.ipv4.tcp_max_syn_backlog)
                    [[ $value =~ ^(4096|8192|16384|32768|65536)$ ]] || exit 1 ;;
                net.ipv4.tcp_rmem|net.ipv4.tcp_wmem)
                    [[ $f == *-buffer.conf && $value == "$(tuning_tcp_triple "$value")" && -n $value ]] || exit 1 ;;
                *) die '恢复点包含未受管的内核参数。' ;;
            esac
            if [[ " ${cb_network:-} " == *" $k "* ]]; then continue; fi
            if ! cmp -s "$target$f" "$cb_host$f"; then
                old=$(tuning_read "$k") || exit 1
                [[ -n $old ]] || exit 1
                if [[ $old == "$value" ]]; then continue; fi
                if [[ $old == cake ]] || { [[ $k == fs.* ]] && ((old > value)); }; then
                    die "现有 $k 应保留，请先检查系统配置差异。"
                fi
                printf '%s %s\n' "$k" "$value"
            fi
        done <"$target$f"
    done
    # 即使持久化由镜像提供或文件没有变化，也要校验内核运行值。
    for k in ${cb_network:-}; do
        case $k in
            net.core.default_qdisc) value=fq ;;
            net.ipv4.tcp_congestion_control) value=bbr ;;
            *) die '非受管网络参数' ;;
        esac
        old=$(tuning_read "$k") && [[ -n $old ]] || die "内核不支持 $k"
        if [[ $old == cake ]]; then die '当前队列为 CAKE，已保留原设置，未执行恢复。'; fi
        if [[ $old != "$value" ]]; then printf '%s %s\n' "$k" "$value"; fi
    done
    if [[ -f $target/etc/sysctl.d/99-zz-xray-buffer.conf ]]; then
        [[ -s $backup && ${seen[net.ipv4.tcp_rmem]:-} && ${seen[net.ipv4.tcp_wmem]:-} ]] ||
            die 'TCP 缓冲与原值记录不完整。'
    fi
)
cb_check_site() {
    # 字段按 Nginx 指令比对，忽略注释，避免把路径当作正则表达式。
    [[ -s $1 ]] && awk -v domain="$DOMAIN;" -v path="$TLS_PATH" '
        $1=="server_name" && $2==domain {host=1}
        $1=="location" && $2=="^~" && $3==path && $4=="{" {route=1}
        END{exit !(host && route)}' "$1" ||
        die 'Xray 与 Nginx 的站点域名或 TLS 请求路径不一致，请同时选择关联组件。'
}
cb_xray_removed() {
    local STATE_DIR=$1$STATE_DIR UNIT=$1$UNIT XRAY=$1$XRAY
    xray_intentionally_absent
}
cb_svc_validate() (
    local cb_host=$1 target=$2 tmp=$3 cb_service_scope=$4 x=$1 n=$1 c=$1 a=$1 f
    local settings cert site site_domain='' override=${UNIT%/*}/nginx.service.d/override.conf
    local -a rotations=()
    if [[ $cb_service_scope == *' xray '* ]]; then x=$target; fi
    if [[ $cb_service_scope == *' nginx '* ]]; then n=$target; fi
    if [[ $cb_service_scope == *' acme '* ]]; then c=$target; fi
    if [[ $cb_service_scope == *' agh '* ]]; then a=$target; fi
    settings=$x$STATE_DIR/settings.json; cert=$c$CERT_DIR; site=$n$SITE
    if [[ ${MODE:-full} == light ]]; then
        [[ $cb_service_scope != *' nginx '* && $cb_service_scope != *' acme '* && $cb_service_scope != *' bark '* ]] ||
            die '轻量模式不管理网站、证书或 Bark。'
        if [[ $cb_service_scope == *' xray '* ]]; then
            read_state "$settings" && validate_settings fields || exit 1
            rotations+=("$ROTATE")
            cb_svc_xray "$cb_host" "$x" "$cert" "$tmp" "$site" "$cb_service_scope" || exit 1
        fi
    elif [[ $cb_service_scope == *' xray '* || $cb_service_scope == *' nginx '* || $cb_service_scope == *' acme '* ]]; then
        if [[ $cb_service_scope != *' xray '* ]] && cb_xray_removed "$cb_host"; then
            # 分项卸载后可以只剩 Nginx 或 HTTP-01 验证站点，此时没有要匹配的 XHTTP 入站。
            local retained_domain
            retained_domain=$(SITE=$site CERT_DIR=$cert site_cert_domain) || die '无法确定保留站点的域名，未恢复。'
            # 单独恢复证书不替换站点。此时旧代理参数可能早已失效，以下仍须核对实际站点与 ACME。
            if [[ $cb_service_scope == *' nginx '* && ( -e $settings || -L $settings ) ]]; then
                read_state "$settings" || exit 1
                [[ ${DOMAIN,,} == "${retained_domain,,}" ]] || die '保留的管理参数与站点域名不匹配，未恢复。'
            fi
            DOMAIN=$retained_domain
        else
            read_state "$settings" || exit 1
            validate_settings fields || exit 1
            cb_check_site "$site" || exit 1
        fi
        cert_ready "$cert" "$DOMAIN" || die '证书、私钥、有效期或域名不匹配，请选择配套的证书与 ACME。'
        site_domain=$DOMAIN
        if [[ $cb_service_scope == *' acme '* ]]; then
            cb_svc_acme "$cert" "$target${ACME%/*}" || exit 1
        fi
        if [[ $cb_service_scope == *' xray '* ]]; then
            rotations+=("$ROTATE")
            cb_svc_xray "$cb_host" "$x" "$cert" "$tmp" "$site" "$cb_service_scope" || exit 1
        fi
        if [[ $cb_service_scope == *' nginx '* || $cb_service_scope == *' acme '* ]]; then
            if [[ $cb_service_scope == *' nginx '* ]]; then rotations+=("${ROTATE%/*}/nginx"); fi
            if [[ $cb_service_scope == *' nginx '* && -f $n$override ]]; then
                cmp -s "$n$override" <(render_ng_limit) || cmp -s "$n$override" "$cb_host$override" ||
                    die 'Nginx 进程限制与本机不兼容，请先核对服务覆盖文件。'
            fi
            cb_svc_nginx "$cb_host" "$n" "$cert" "$tmp" || exit 1
        fi
    fi
    if [[ $cb_service_scope == *' agh '* || ( $cb_service_scope == *' acme '* && -x $cb_host$AGH_BIN && -s $a$AGH_CONF ) ]]; then
        [[ -x $cb_host$AGH_BIN && -s $a$AGH_CONF ]] || die '缺少 AdGuard Home 程序或配置。'
        if [[ -z $cb_host ]]; then
            if [[ -e $AGH_UNIT || -L $AGH_UNIT ]]; then agh_guard_unit || exit 1
            else agh_guard_unit install || exit 1; fi
        fi
        if [[ $cb_service_scope == *' agh '* ]]; then
            f=$a$AGH_UNIT
            if [[ ! -e $f ]]; then f=$cb_host$AGH_UNIT; fi
            cmp -s "$f" <(agh_render_unit) || die 'AdGuard Home 服务单元与脚本不匹配。'
        fi
        cb_svc_agh "$cb_host" "$a" "$cert" "$tmp" "$site_domain" || exit 1
    fi
    if [[ $cb_service_scope == *' bark '* ]]; then
        [[ -x $cb_host$BARK_BIN && -s $target$BARK_DATA/bark.db ]] || die '缺少 Bark 程序或注册库。'
        f=$target$BARK_UNIT
        if [[ ! -e $f ]]; then f=$cb_host$BARK_UNIT; fi
        cmp -s "$f" <(bark_render_unit) || die 'Bark 服务单元与脚本不匹配。'
        ( STATE_DIR=$target$STATE_DIR; notify_read local ) || die 'Bark 通知设置异常。'
    fi
    if [[ $cb_service_scope == *' system '* ]]; then
        rotations+=("${ROTATE%/*}/xray_manager_jobs")
        cb_svc_system "$cb_host" "$target" >"$tmp/parameters" || die '未通过系统调优参数检查。'
    fi
    for f in "${rotations[@]}"; do
        [[ -f $target$f ]] || continue
        logrotate -d "$target$f" >/dev/null 2>&1 || die "未通过日志轮转检查  $f"
    done
)
