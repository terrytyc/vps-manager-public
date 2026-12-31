# 只输出使用这份证书的服务标记和静态名称。nginx -T 同时校验原配置。
nginx_cert_users() {
    nginx -T 2>/dev/null | awk -v crt="$CERT_DIR/fullchain.crt" '
        /^# configuration file / {
            file=$4; sub(/:$/, "",file)
            level=0; server=0; buf=""; next
        }
        {
            sub(/#.*/, ""); gsub(/[{};]/, "&\n")
            count=split($0, pieces, "\n")
            for(i=1; i<=count; i++) {
                buf=buf " " pieces[i]
                if(buf !~ /[;{}]$/) continue
                last=substr(buf,length(buf)); sub(/[{};]$/, "",buf)
                gsub(/["\047]/, "",buf)
                n=split(buf,a," "); buf=""
                if(last=="{") {
                    level++
                    if(a[1]=="server"){server=++total; top=level}
                } else if(last=="}") {
                    if(server && level==top) server=0
                    level--
                } else if(a[1]=="ssl_certificate" && a[2]==crt) {
                    found=1
                    if(server) using[server]=1
                    else source[file]=1
                } else if(server && a[1]=="server_name") {
                    for(j=2;j<=n;j++) if(a[j]~/^[a-zA-Z0-9-]+([.][a-zA-Z0-9-]+)+$/)
                        names[server]=names[server] "\n" a[j]
                } else if(server && a[1]=="listen" && a[2]~/^((127[.]0[.]0[.]1|0[.]0[.]0[.]0|[*]):)?[0-9]+$/) {
                    sub(/^.*:/,"",a[2])
                    for(j=3;j<=n;j++) if(a[j]=="ssl") ports[server SUBSEP a[2]]=1
                } else if(server && a[1]=="include") {
                    inc[server SUBSEP a[2]]=1
                }
            }
        }
        END {
            if(found) print "@nginx"
            for(k in inc) {split(k,b,SUBSEP); if(source[b[2]]) using[b[1]]=1}
            for(s in using) print names[s]
            for(k in ports) {
                split(k,b,SUBSEP)
                if(using[b[1]]) {
                    split(names[b[1]],hosts,"\n")
                    print "@port=" b[2] " " hosts[2]
                }
            }
        }'
}

agh_cert_users() {
    local agh=${1:-${AGH_CONF:-/etc/AdGuardHome/AdGuardHome.yaml}}
    [[ -f $agh ]] || return 0
    if [[ $agh == /etc/AdGuardHome/AdGuardHome.yaml && ! -x ${AGH_BIN:-/usr/local/bin/AdGuardHome} ]] && ! systemctl is-active --quiet AdGuardHome; then return 0; fi
    # 与编辑和恢复共用 YAML 语义。解析失败不能当作未引用证书，错误中也不回显原文。
    python3 -IB - "$agh" "$CERT_DIR" <<'PY'
import re, sys
try:
    import yaml
except ImportError:
    sys.exit('核对 AdGuard Home 证书需要 python3-yaml。')
try:
    with open(sys.argv[1], encoding='utf-8') as stream:
        tls = yaml.safe_load(stream).get('tls', {})
    enabled = tls.get('enabled', False)
    if type(enabled) is not bool:
        raise ValueError
    if not enabled or tls.get('certificate_path') != sys.argv[2] + '/fullchain.crt' or \
            tls.get('private_key_path') != sys.argv[2] + '/private.key':
        sys.exit()
    host = tls.get('server_name')
    if host is None:
        host = ''
    if not re.fullmatch(r'[A-Za-z0-9.-]{0,253}', host):
        raise ValueError
    ports = [tls.get(key, 0) for key in ('port_dns_over_tls', 'port_https', 'port_dns_over_quic')]
    if not all(type(p) is int and 0 <= p <= 65535 for p in ports):
        raise ValueError
except Exception:
    sys.exit('无法读取 AdGuard Home 证书配置，请检查 YAML 和 TLS 字段。')
print('@agh', host, sep='\n')
for port in dict.fromkeys(ports[:2]):
    if port:
        print(f'@port={port} {host}')
if ports[2]:
    print(f'@doq={ports[2]} {host}')
PY
}

cert_covers() {
    # 旧证书即使已过期也用其实际域名判断共享依赖。新证书信任链另行校验。
    openssl verify -no_check_time -partial_chain -trusted "$1" -verify_hostname "$2" "$1" >/dev/null 2>&1
}

# agh_cert_users 的第二行是服务显式配置的 server_name。解析探针的回退域名不一定用于 TLS。
agh_cert_name_ready() {
    local host
    host=$(sed -n '2p' <<<"$1") || return 1
    if [[ -n $host ]] && ! cert_covers "$CERT_DIR/fullchain.crt" "$host"; then
        log '证书未覆盖 AdGuard Home 配置的服务域名'
        return 1
    fi
}

check_cert_names() {
    local chain=$1 names=$2 settings=${STATE_DIR:-/etc/xray/manager}/settings.json host
    # 分项卸载可能保留旧管理参数。证书仍须覆盖实际保留的站点和下方的共享服务。
    if xray_intentionally_absent; then
        host=$(site_cert_domain) || die '无法确认保留站点的域名，未通过证书核验'
        cert_covers "$chain" "$host" || die "候选证书没有覆盖保留站点域名 $host"
    elif [[ -f $settings ]]; then
        host=$(jq -er '.DOMAIN | strings | select(length>0)' "$settings") || die "无法读取受管站点域名"
        cert_covers "$chain" "$host" || die "候选证书没有覆盖当前受管域名 $host"
    fi
    while IFS= read -r host; do
        # 首次部署或现有证书就不匹配时，仍需核对显式配置的 AGH 域名。
        if [[ $host == @agh ]]; then
            IFS= read -r host || host=''
            [[ -z $host ]] || cert_covers "$chain" "$host" || die '证书不覆盖 AdGuard Home 域名'
            continue
        fi
        [[ $host == *.* && $host =~ ^[a-zA-Z0-9.-]+$ ]] || continue
        if cert_covers "$CERT_DIR/fullchain.crt" "$host" && ! cert_covers "$chain" "$host"; then
            die "候选证书缺少共享服务正在使用的域名 $host"
        fi
    done <<< "$names"
}

# 对外路径固定，证书和私钥共用一个目录指针。只清理本脚本创建的退役目录。
cert_pair_discard() {
    local id=$1
    [[ $id =~ ^\.xray-pair\.[[:alnum:]]{8}$ && ! -L $CERT_DIR/$id ]] || return 1
    [[ $(readlink "$CERT_DIR/.xray-current" || :) != "$id" ]] || return 1
    rm -f -- "$CERT_DIR/$id/fullchain.crt" "$CERT_DIR/$id/private.key" || return 1
    rmdir -- "$CERT_DIR/$id"
}

remove_deployed_cert() (
    local id file
    [[ -d $CERT_DIR ]] || return 0
    install -d -m 700 "$CERT_DIR/.acme" || die "无法访问证书状态目录"
    exec 8>"$CERT_DIR/.acme/reload.lock" || die "无法创建证书锁"
    flock -w 45 8 || die "证书更新仍在进行"
    id=$(readlink "$CERT_DIR/.xray-current" || :)
    [[ -z $id || $id =~ ^\.xray-pair\.[[:alnum:]]{8}$ ]] || die "非受管证书目录"
    for file in fullchain.crt private.key; do
        if [[ -L $CERT_DIR/$file && $(readlink "$CERT_DIR/$file") != ".xray-current/$file" ]]; then
            die "证书指向外部文件，取消移除"
        fi
    done
    rm -f -- "$CERT_DIR/fullchain.crt" "$CERT_DIR/private.key" "$CERT_DIR/.xray-current" || die "移除证书失败"
    if [[ -n $id ]]; then cert_pair_discard "$id"; fi
)

publish_cert_pair() (
    local pending=$1 domain=$2 xport=${3:-} agh_acl=${4:-0} anchor=$CERT_DIR/.xray-current old next work file dir
    old=$(readlink "$anchor" || :)
    [[ -z $old || ( $old =~ ^\.xray-pair\.[[:alnum:]]{8}$ && ! -L $CERT_DIR/$old ) ]] || die "证书目录指针异常"
    for file in fullchain.crt private.key; do
        [[ -f $CERT_DIR/$file ]] || die "当前证书文件不完整，取消更新"
        if [[ -L $CERT_DIR/$file && $(readlink "$CERT_DIR/$file") != ".xray-current/$file" ]]; then
            die "现有证书由外部链接管理，请先核对证书部署路径"
        fi
        if [[ -n $old && ! $CERT_DIR/$file -ef $anchor/$file ]]; then die "证书路径已被其他程序修改"; fi
    done
    work=$(mktemp -d "$CERT_DIR/.xray-publish.XXXXXXXX") || die "证书暂存目录创建失败"
    trap 'rm -rf -- "$work"' EXIT
    mkdir "$work/pair" || die "证书目录创建失败"
    for file in fullchain.crt private.key; do
        install -m 600 "$pending/$file" "$work/pair/$file" || die "写入候选证书失败"
        chown --reference="$CERT_DIR/$file" "$work/pair/$file" || die "无法设置证书归属"
        chmod --reference="$CERT_DIR/$file" "$work/pair/$file" || die "无法设置证书权限"
    done
    cert_ready "$work/pair" "$domain" || die "待发布证书与密钥校验未通过"
    cmp -s "$pending/fullchain.crt" "$work/pair/fullchain.crt" || die "证书暂存时源文件发生变化"
    chmod 711 "$work/pair" || die "无法设置证书目录权限"
    if [[ -z $old ]]; then
        # 首次发布证书对时，仅为原有普通文件增加链接，内容始终一致。
        mkdir -m 711 "$work/live" || die "无法初始化证书目录"
        for file in fullchain.crt private.key; do ln "$CERT_DIR/$file" "$work/live/$file" || die "证书目录不支持硬链接"; done
        old=".xray-pair.${work##*.}"
        mv -T "$work/live" "$CERT_DIR/$old" || die "当前证书目录初始化失败"
        if ! ln -sT "$old" "$anchor"; then
            cert_pair_discard "$old" || log "请检查证书目录 $old"
            die "无法初始化证书目录指针"
        fi
    fi
    for file in fullchain.crt private.key; do
        [[ -L $CERT_DIR/$file ]] && continue
        ln -s ".xray-current/$file" "$work/$file" || die "证书链接创建失败"
        mv -fT "$work/$file" "$CERT_DIR/$file" || die "证书链接启用失败"
    done
    dir=$(mktemp -d "$CERT_DIR/.xray-pair.XXXXXXXX") || die "证书发布目录创建失败"
    next=${dir##*/}
    if ! mv -T "$work/pair" "$dir"; then
        rmdir -- "$dir" || log "请检查候选目录 $dir"
        die "候选证书目录写入失败"
    fi
    if [[ -n $xport ]] && ! grant_xray_cert_pair "$dir"; then
        cert_pair_discard "$next" || log "未清理候选目录 $dir"
        die "Xray 无法读取候选证书，未切换证书"
    fi
    if ((agh_acl)) && ! grant_agh_cert_pair "$dir"; then
        cert_pair_discard "$next" || log "未清理候选目录 $dir"
        die "AdGuard Home 无法读取候选证书，未切换证书"
    fi
    if ! ln -s "$next" "$work/current" || ! mv -fT "$work/current" "$anchor"; then
        cert_pair_discard "$next" || log "未清理候选目录 $next"
        die "证书发布失败，当前证书未切换"
    fi
    cert_pair_discard "$old" || log "请检查退役证书目录 $old"
)

# SSL 证书链和域名已经核验。此处仅对比实际在线叶证书，允许进程重新监听。
cert_live_check() {
    local users=$1 default_name=$2 tries=${3:-6} expected line host port peer got attempt seen=0 protocol
    local -a tls_args=()
    expected=$(openssl x509 -in "$CERT_DIR/fullchain.crt" -noout -fingerprint -sha256) || return 1
    while read -r line host; do
        case $line in
            @port=*) protocol=TLS; tls_args=()
                if [[ $users == @xray* ]]; then tls_args=(-alpn h2 -verify_return_error -verify_hostname "$default_name"); fi ;;
            @doq=*) protocol=DoQ; tls_args=(-quic -alpn doq) ;;
            *) continue ;;
        esac
        port=${line#*=}
        [[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || return 1
        [[ $host =~ ^[a-zA-Z0-9.-]+$ ]] || host=$default_name
        seen=1
        got=''
        for ((attempt=1; attempt<=tries; attempt++)); do
            if peer=$(timeout 2 openssl s_client -connect "127.0.0.1:$port" -servername "$host" "${tls_args[@]}" </dev/null 2>/dev/null) &&
               got=$(openssl x509 -noout -fingerprint -sha256 <<<"$peer" 2>/dev/null) &&
               [[ -n $got && $got == "$expected" ]]; then break; fi
            if ((attempt<tries)); then sleep 0.5; fi
        done
        if [[ -z $got || $got != "$expected" ]]; then
            log "$protocol 端口 $port 未提供当前证书"
            return 1
        fi
    done <<< "$users"
    if (( ! seen )); then log "未识别到可通过本机核验的 TLS 端口"; return 1; fi
    return 0
}

cert_service_action() {
    local cmd=$1 svc=$2 agh=${AGH_BIN:-${AGH_CONF%/*}/AdGuardHome} pid
    if [[ $svc == xray ]]; then
        xray_cert_access_ready || return 1
        run_checked 'Xray 读取证书' runuser -u xray -- env XRAY_LOCATION_ASSET="$SHARE" "$XRAY" run -test -confdir "$CONF" || return 1
        systemctl "$cmd" xray
    elif [[ $svc == AdGuardHome && $cmd == reload-agh ]]; then
        pid=$(systemctl show -p MainPID --value "$svc") || return 1
        [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef $agh ]] || return 1
        # AdGuard Home 检查文件修改时间，切换指针后只通知当前主进程。
        if [[ -L $CERT_DIR/fullchain.crt && $(readlink "$CERT_DIR/fullchain.crt") == .xray-current/fullchain.crt ]]; then
            touch -cm -- "$CERT_DIR/fullchain.crt" || return 1
        fi
        systemctl kill --kill-whom=main --signal=HUP "$svc.service"
    else
        systemctl "$cmd" "$svc"
    fi
}
# ACME 回调和本机补记共用原子写入。记录的是已部署整条证书链文件的 SHA-256。
cert_stamp_write() {
    local file=$1 stamp=$2 tmp
    [[ $stamp =~ ^[a-f0-9]{64}$ && ! -L $file && ( ! -e $file || -f $file ) ]] || return 1
    tmp=$(mktemp "$file.new.XXXXXXXX") || return 1
    if ! printf '%s\n' "$stamp" > "$tmp" || ! mv -fT -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        return 1
    fi
}

# check 仅读取回调记录，TLS 实测由 check_acme 完成。sync 只补记已核验的在用证书。
# 和续期共用锁；禁止借此发布证书、更改服务状态或清除失败回调。
cert_stamps() (
    local mode=$1 state=$CERT_DIR/.acme id svc users port line listeners name stamp target
    local -a cert_records_to_sync=()
    local differences='' reason
    shift
    [[ $mode == check || $mode == sync ]] || die '无效的证书记录操作'
    if (($#==0)); then set -- nginx xray agh; fi
    [[ -d $state && ! -L $state && -f $state/reload.lock && ! -L $state/reload.lock ]] ||
        die '证书回调目录或锁异常'
    exec 8<"$state/reload.lock" || exit 1
    flock -w 5 8 || die '证书正在切换，稍后再检查'
    name=$(active_cert_domain) || die '未找到有效的证书接管记录'
    if ! cert_ready || ! cert_record_matches "$name" "$CERT_DIR/fullchain.crt"; then
        die '当前证书无效或与归档不符，未修改加载记录'
    fi
    stamp=$(sha256sum "$CERT_DIR/fullchain.crt" | cut -d' ' -f1) || exit 1
    for id in "$@"; do
        case $id in
            nginx)
                svc=nginx
                users=$(nginx_cert_users) || die '无法读取 Nginx 证书配置'
                if [[ ! $users && ! -e $BARK_SITE && ! -L $BARK_SITE ]] && retained_http_only; then continue; fi
                [[ $users == @nginx* ]] || die 'Nginx 未引用受管证书' ;;
            xray)
                if xray_intentionally_absent; then continue; fi
                svc=xray
                port=$(xray_cert_port) || die '无法读取 Xray 证书配置'
                if [[ -n ${P_TLS:-} && ${port:-0} != "$P_TLS" ]]; then die 'Xray TLS 端口或证书路径不匹配'; fi
                [[ -z $port || $port =~ ^[1-9][0-9]{0,4}$ ]] || die 'Xray 证书端口不明确'
                users=''
                if [[ -n $port ]]; then users=$'@xray\n@port='"$port"; fi ;;
            agh)
                svc=AdGuardHome
                users=$(agh_cert_users) || die '无法读取 AdGuard Home 证书配置'
                if [[ $users == @agh* ]] && service_paused "$svc"; then
                    check_cert_names "$CERT_DIR/fullchain.crt" "$users"
                    continue
                fi ;;
            *) die '无法识别证书使用方' ;;
        esac
        [[ ! -e $state/$id.pending && ! -L $state/$id.pending ]] || die "$svc 证书回调尚待处理"
        [[ $users == "@$id"* ]] || continue
        target=$state/$id.sha256
        [[ ! -L $target && ( ! -e $target || -f $target ) ]] || die "$svc 证书加载记录路径异常"
        if [[ -f $target && $(stat -c '%u:%g:%a:%h' "$target") == 0:0:600:1 ]] &&
           cmp -s <(printf '%s\n' "$stamp") "$target"; then continue; fi
        if [[ $mode == check ]]; then
            if [[ ! -f $target ]]; then reason=缺失
            elif [[ $(stat -c '%u:%g:%a:%h' "$target") != 0:0:600:1 ]]; then reason=权限或归属异常
            else reason=与当前证书不符; fi
            differences+="、$svc $reason"
            continue
        fi
        systemctl is-active --quiet "$svc" || die "$svc 未运行，未补记证书"
        cert_live_check "$users" "$DOMAIN" || die "$svc 证书核验失败，未补记"
        while read -r line _; do
            port=${line#*=}
            case $line in
                @port=*) listeners=$(ss -H -lntp "sport = :$port") || die "无法核对 $svc 监听进程" ;;
                @doq=*) listeners=$(ss -H -lnup "sport = :$port") || die "无法核对 $svc DoQ 监听进程" ;;
                *) continue ;;
            esac
            [[ $listeners == *"\"$svc\""* ]] || die "端口 $port 未由 $svc 监听，未补记证书"
        done <<<"$users"
        cert_records_to_sync+=("$target")
    done
    if [[ -n $differences ]]; then die "证书加载记录  ${differences:1}"; fi
    if ((${#cert_records_to_sync[@]})); then
        [[ $(sha256sum "$CERT_DIR/fullchain.crt" | cut -d' ' -f1) == "$stamp" ]] ||
            die '验证期间证书发生了变化，未补记'
        for target in "${cert_records_to_sync[@]}"; do
            cert_stamp_write "$target" "$stamp" || die '写入证书加载记录失败'
        done
    fi
)
cert_apply_service() {
    local svc=$1 service_id=$2 users=$3 stamp=$4 name=$5
    local base=$CERT_DIR/.acme/$service_id status='' action=restart retry=0
    if [[ $users != "@$service_id"* ]]; then
        rm -f -- "$base.pending" "$base.sha256"
        return 0
    fi
    if [[ $svc == AdGuardHome ]] && service_paused "$svc"; then
        rm -f -- "$base.pending" "$base.sha256"
        log 'AdGuard Home 已主动暂停，启动后再核验加载的证书。'
        return 0
    fi
    if [[ -s $base.pending && $(<"$base.pending") == "$stamp" ]]; then
        retry=1
    else
        rm -f -- "$base.pending"
        # 手动重试以真实握手为准，不能仅依赖可能随恢复点一起还原的加载记录。
        if [[ ${XRAY_CERT_RETRY:-0} != 1 && -s $base.sha256 && $(<"$base.sha256") == "$stamp" ]]; then return 0; fi
    fi
    status=$(systemctl is-active "$svc") || :
    case $status in
        active)
            if [[ $svc == nginx ]]; then action=reload
            elif [[ $svc == xray && $(systemctl show -p CanReload --value xray) == yes ]]; then action=reload
            elif [[ $svc == AdGuardHome && -x ${AGH_BIN:-${AGH_CONF%/*}/AdGuardHome} ]]; then action=reload-agh; fi
            # 初次接管或管理员已手动重启时，先确认服务是否已加载目标证书。
            if cert_live_check "$users" "$name" 1 2>/dev/null; then action=''; fi
            ;;
        failed)
            if (( ! retry )) || [[ ${XRAY_CERT_RETRY:-0} != 1 ]]; then
                cert_stamp_write "$base.pending" "$stamp" || return 1
                log "$svc 处于 failed 状态，尚未加载证书，请检查服务或手动重试证书回调"
                return 1
            fi
            ;;
        inactive)
            log "$svc 已停用，不自动启动，证书加载尚未确认"
            if ((retry)) || [[ ${XRAY_CERT_RETRY:-0} == 1 ]]; then return 1; fi
            return 0 ;;
        *) cert_stamp_write "$base.pending" "$stamp" || return 1
           log "暂时无法确认 $svc 状态（${status:-未知}），请检查服务后重试"; return 1 ;;
    esac
    if { [[ -z $action || $svc != nginx ]] || nginx_check; } &&
        { [[ -z $action ]] || cert_service_action "$action" "$svc"; } &&
        { [[ -z $action ]] || cert_live_check "$users" "$name"; } &&
        systemctl is-active --quiet "$svc"; then
        cert_stamp_write "$base.sha256" "$stamp" || return 1
        rm -f -- "$base.pending" || return 1
        return 0
    fi
    cert_stamp_write "$base.pending" "$stamp" || return 1
    log "$svc 加载证书失败，请检查服务后重试证书回调"
    return 1
}

# acme.sh 的 cron 可独立运行，故使用单独的锁。重复回调时只重试上次失败的服务。
reload_cert() (
    local domain=${XRAY_CERT_DOMAIN:-${DOMAIN:-}} crt=$CERT_DIR/fullchain.crt key=$CERT_DIR/private.key
    local ng_users='' agh_users='' xr_users='' xport listeners pending stamp result=0 incomplete=0
    local state=$CERT_DIR/.acme agh_acl=0
    install -d -m 700 "$state" || die "无法访问证书状态目录"
    exec 8>"$state/reload.lock" || die "无法创建证书锁"
    flock -w 45 8 || die "证书更新仍在进行"
    # 独立 ACME 回调可能由持有管理锁的维护任务启动。只标旧，不等管理锁。
    if [[ -z ${OVERVIEW_REQUEST:-} ]]; then
        trap '(overview_invalidate) </dev/null >/dev/null 2>&1 || :' EXIT
    fi
    [[ $(cert_curve "$crt") == secp384r1 ]] || die "现有证书不符合 EC-384 标准，保留原文件和服务状态"
    if command -v nginx >/dev/null; then ng_users=$(nginx_cert_users) || die "无法核验 Nginx 已加载的证书配置"; fi
    agh_users=$(agh_cert_users) || die "无法核验 AdGuard Home 证书配置"
    if [[ $agh_users == @agh* && -f $AGH_UNIT ]] && grep -Fxq "User=$AGH_USER" "$AGH_UNIT"; then
        (agh_guard_unit) && agh_user_valid || die '无法确认受管 AdGuard Home 服务身份，未切换证书'
        agh_acl=1
    fi
    xport=$(xray_cert_port) || die "无法核验 Xray 的证书配置"
    if [[ -n $xport ]]; then
        [[ $xport =~ ^[1-9][0-9]{0,4}$ ]] || die "Xray 证书端口不明确"
        listeners=$(ss -H -lntp "sport = :$xport") || die "无法核验 Xray 的证书监听端口"
        # 显式重试时核对未监听的服务，保留管理员停用状态。自动回调不主动启动停用服务。
        if [[ $listeners == *'"xray"'* || ( -z $listeners && ( -s $state/xray.pending || ${XRAY_CERT_RETRY:-0} == 1 ) ) ]] ||
           { [[ -z $listeners ]] && [[ $(systemctl is-active xray 2>/dev/null || :) == failed ]]; }; then
            xr_users=$'@xray\n@port='"$xport"
        elif [[ -n $listeners && $listeners != *'"nginx"'* ]]; then
            die "独立 TLS 端口 $xport 由其他程序占用，未应用证书"
        fi
    fi
    if [[ -n ${XRAY_CERT_DOMAIN:-} ]]; then
        [[ $domain =~ ^[a-zA-Z0-9.-]+$ && $domain != *..* ]] || die "证书域名无效"
        if [[ ${XRAY_CERT_RETRY:-0} == 1 && ! -e $state/active && ! -L $state/active ]]; then
            incomplete=1
        elif [[ ${XRAY_CERT_ADOPT_TYPE:-} != ecc ]]; then
            [[ -f $state/active && $(<"$state/active") == "$domain" ]] || die "该证书已不属于当前站点"
        fi
        pending=$state/$domain
        cert_ready "$pending" "$domain" || die "新证书的域名、证书链或密钥校验失败，保留原证书"
        cert_record_matches "$domain" "$pending/fullchain.crt" || die "待部署文件与 EC-384 归档不匹配，未更新证书"
        check_cert_names "$pending/fullchain.crt" "$ng_users"$'\n'"$agh_users"
        if ((incomplete)); then
            incomplete_cert_delivery "$domain" "$ng_users"$'\n'"$xr_users"$'\n'"$agh_users" ||
                die "没有可验证的首次交付失败记录，未接管或重新签发证书"
        fi
        if ! cmp -s "$pending/fullchain.crt" "$crt" && cert_ready "$CERT_DIR" "$domain"; then
            local issued current_issued expires current_expires
            issued=$(cert_time "$pending/fullchain.crt" startdate)
            current_issued=$(cert_time "$crt" startdate)
            (( issued >= current_issued )) || die "待部署证书早于现有证书，已拒绝覆盖"
            if [[ ${XRAY_CERT_RETRY:-0} == 1 ]]; then
                expires=$(cert_time "$pending/fullchain.crt" enddate)
                current_expires=$(cert_time "$crt" enddate)
                (( expires > current_expires )) || die "重试的证书未延长有效期，保留当前证书"
            fi
        fi
        if ((!incomplete)) && { ! cmp -s "$pending/fullchain.crt" "$crt" || ! cmp -s "$pending/private.key" "$key"; }; then
            publish_cert_pair "$pending" "$domain" "$xport" "$agh_acl" || die "证书发布中止"
        fi
    fi
    # 同一证书重试时也要补齐访问权限，包括管理员暂时停止的服务。
    if ((agh_acl)) && ! agh_cert_access_ready; then
        cert_pair_access agh || die 'AdGuard Home 无法读取证书或私钥，未通知服务重载'
    fi
    stamp=$(sha256sum "$crt" | cut -d' ' -f1)
    if [[ -z $domain && -s $state/active ]]; then domain=$(<"$state/active"); fi
    cert_apply_service nginx nginx "$ng_users" "$stamp" "${domain:-localhost}" || result=1
    cert_apply_service xray xray "$xr_users" "$stamp" "${domain:-localhost}" || result=1
    cert_apply_service AdGuardHome agh "$agh_users" "$stamp" "${domain:-localhost}" || result=1
    if ((incomplete && !result)); then
        cert_record_matches "$domain" "$crt" || die "重试期间归档已变化，未记录接管状态"
        mark_cert_active "$domain"
    fi
    return "$result"
)
