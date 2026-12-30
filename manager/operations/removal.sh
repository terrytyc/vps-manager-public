# Debian 默认站点只能在配置与欢迎页都未改动时忽略，不删除站点文件。
debian_stock_site() (
    local root=${1%/*} html=${2:-/var/www/html} page=${3:-/usr/share/nginx/html/index.html}
    local link=$root/sites-enabled/default file=$root/sites-available/default sum f
    [[ -L $link && -f $file && ! -L $file && $(readlink -e "$link") == "$file" ]] || return 1
    sum=$(dpkg-query -W -f='${Conffiles}' nginx-common |
        awk -v path="$file" '$1==path && NF==2 {print $2}') || return 1
    [[ -n $sum && $(md5sum < "$file") == "$sum  -" && ! -L $html ]] || return 1
    shopt -s dotglob nullglob
    for f in "$html"/*; do
        [[ $f == "$html/index.nginx-debian.html" && -f $f && ! -L $f ]] || return 1
        cmp -s "$page" "$f" || return 1
    done
    printf '%s\n' "$link"
)

# acme.sh 自带卸载按名称过滤 crontab，可能误删其他安装的任务。只认本路径的标准任务。
acme_uninstall_plan() {
    if ! LC_ALL=C crontab -l > "$WORK/acme.before" 2>"$WORK/acme.err"; then
        grep -q '^no crontab for ' "$WORK/acme.err" || die "读取 root 定时任务失败，未卸载 ACME"
        : > "$WORK/acme.before"
    fi
    python3 - "$ACME" "$WORK/acme.before" > "$WORK/acme.after" <<'PY'
@@file tools/acme_uninstall_plan.py
PY
}

uninstall_acme() {
    if ! cmp -s "$WORK/acme.before" "$WORK/acme.after"; then
        crontab -l | cmp -s - "$WORK/acme.before" || die "root 定时任务已变化，未改写"
        crontab "$WORK/acme.after"
        crontab -l | cmp -s - "$WORK/acme.after" || die "ACME 定时任务移除后校验失败"
    fi
    if [[ -x $ACME ]]; then
        mkdir -p "$WORK/acme-home"
        HOME="$WORK/acme-home" PROFILE='' "$ACME" --uninstall --no-cron --home "${ACME%/*}"
        [[ ! -e $ACME ]] || die "acme.sh 未能卸载"
    fi
}

# 先分项移除 Xray 后仍可卸载其余受管组件。标记、程序、日志规则和 systemd 状态必须相符。
removed_core_confirmed() {
    xray_intentionally_absent && [[ ! -e $ROTATE && ! -L $ROTATE ]] &&
        [[ $(systemctl show -p LoadState --value xray) == not-found &&
           $(systemctl show -p ActiveState --value xray) == inactive ]] || return 1
    local overrides
    overrides=$(systemctl show -p DropInPaths --value xray) && [[ -z $overrides ]]
}
components_all_preflight() {
    local ssh path light=${light:-0}
    local -a paths=("$BASE" "$SHARE" "$STATE_DIR" "$CONF" "$UNIT" "$ROTATE" "$XRAY")
    ssh=$(ufw_ssh_ports | sort -un) || die '无法检查 SSH 监听端口，取消全部卸载'
    [[ -n $ssh ]] || die '未识别 SSH 监听端口，取消全部卸载'
    ui_row '保留 SSH' "$(paste -sd, <<<"$ssh")"
    if ((!light)); then paths+=("$SITE" "$BARK_SITE"); fi
    for path in "${paths[@]}"; do
        [[ ! -L $path ]] || die "受管路径存在软链接，取消全部卸载  $path"
    done
    [[ -s $STATE_DIR/settings.json && -s $CONF/01_reality_vision_443.json &&
       ( $light == 1 || ( -f $SITE && -f $NG_MAIN ) ) ]] ||
        die '受管配置不完整，未执行全部卸载。请核对部署或改用分项卸载'
    if removed_core_confirmed; then
        remove[core]=0
        ui_row '已移除' 'Xray 服务和程序，继续核对其余组件'
    elif [[ ! -f $UNIT || ! -f $ROTATE ]]; then
        die '受管配置不完整，无法确认 Xray 已正常卸载，请核对程序、服务和日志规则'
    fi
}
# 全部卸载容许应用未安装。分项移除必须先核对所选应用，不能误删同名服务或程序。
components_apps_preflight() {
    local check_agh=$rm_agh
    if ((all)) && { [[ -e $agh_program || -L $agh_program ]] ||
       systemctl cat AdGuardHome >/dev/null 2>&1 || systemctl is-active --quiet AdGuardHome; }; then
        check_agh=1
    fi
    if ((check_agh)); then
        component_agh_managed || die '无法确认 AdGuard Home 服务和程序归属，取消卸载'
        all_agh=1
    fi
    (( !${light:-0} && (all || rm_bark) )) || return 0
    if bark_exists; then
        bark_managed || die '无法确认 Bark 服务和程序归属，取消卸载'
        all_bark=$(bark_revision) || die '无法核对 Bark 服务和程序，取消卸载'
        [[ -n $all_bark ]] || die '未读到 Bark 状态，取消卸载'
    elif ((rm_bark)); then
        die '未找到所选 Bark 服务，取消卸载'
    fi
}
# 卸载前核对完整模板和实际加载的单元，避免停掉同名的自定义服务。
xray_guard_remove() {
    local fragment drops file
    if [[ ! -f $UNIT || -L $UNIT || -L $XRAY || -L $ROTATE ]] ||
       ! xray_render_unit | cmp -s - "$UNIT"; then
        die '无法确认 Xray 服务归属或启动方式已自定义，取消卸载'
    fi
    for file in "$UNIT".d/*.conf; do
        if [[ -e $file || -L $file ]]; then die '检测到 Xray 自定义覆盖设置，取消卸载'; fi
    done
    fragment=$(systemctl show -p FragmentPath --value xray) || die '无法核对 Xray 服务路径，取消卸载'
    drops=$(systemctl show -p DropInPaths --value xray) || die '无法核对 Xray 服务覆盖设置，取消卸载'
    [[ $fragment == "$UNIT" && -z $drops ]] || die 'Xray 加载了其他服务单元或自定义覆盖设置，取消卸载'
}
bark_retained_site_hint() {
    if [[ -e $BARK_SITE || -L $BARK_SITE ]]; then
        ui_row '保留站点' 'Bark 反代将无法连接后端' '巡检会报错，系统更新后不会自动重启'
    fi
}
uninstall_menu() (
    local removal_dir=$WORK
    if [[ ${1:-} == --preview || ${1:-} == --switch-preview ]]; then
        removal_dir=$(mktemp -d "$WORK/uninstall-preview.XXXXXXXX") || die '无法创建预检临时目录'
        trap 'rm -rf -- "$removal_dir"' EXIT
    fi
    WORK=$removal_dir uninstall_components "$@"
)
uninstall_components() {
    local phase=menu rm_agh=0 rm_bark=0 agh_program=${AGH_BIN:-${AGH_CONF%/*}/AdGuardHome}
    local -A removal_flags=()
    local token light=0 switching=0
    if light_installed; then light=1; fi
    # 仅允许完整模式切换流程移除站点而保留 Xray。调用方负责切换前快照和新入口发布。
    if [[ ${1:-} == --switch-preview || ${1:-} == --switch-locked ]]; then
        (($#==1 && !light)) || die '模式或切换参数无效，未卸载组件。'
        switching=1
        set -- "--${1#--switch-}" site nginx
        if [[ -e $ACME || -L $ACME ]]; then set -- "$@" acme; fi
        if [[ -e $BARK_SITE || -L $BARK_SITE ]]; then set -- "$@" bark; fi
        if bark_exists; then set -- "$@" backend; fi
    fi
    if [[ ${1:-} == --preview || ${1:-} == --locked ]]; then
        phase=$1
        shift
        (($#)) || die '未指定卸载组件'
        for token in "$@"; do
            case $token in
                core|cron|site|nginx|acme|agh|backend|bark) ;;
                *) die '卸载组件列表无效' ;;
            esac
            [[ -z ${removal_flags[$token]+set} ]] || die '卸载组件重复'
            removal_flags[$token]=1
        done
        rm_agh=${removal_flags[agh]:-0}
        rm_bark=${removal_flags[backend]:-0}
        if [[ $phase == --locked ]]; then
            # 只核实调用方已持有的锁，不获取或释放它。
            local lock_path=/run/lock/xray-manager.lock
            if [[ ! -f $lock_path || -L $lock_path || ! /proc/$BASHPID/fd/9 -ef $lock_path ]] ||
                ! grep -Eq '^lock:[[:space:]]+[0-9]+:[[:space:]]+FLOCK[[:space:]]+ADVISORY[[:space:]]+WRITE[[:space:]]' "/proc/$BASHPID/fdinfo/9"; then
                die '未持有管理锁，取消卸载'
            fi
        fi
    fi
    local key confirm='' f other=$WORK/other-sites adh=0 stock='' candidate='' bark=keep change_site=0
    local state=$CERT_DIR/.acme home=${ACME%/*} name target cert_name=''
    local all=0 all_agh=0 all_bark='' phrase=REMOVE
    local -a keys=(core conf geo cron state site web nginx acme cert bark) configs=() records=() disable_jobs=()
    local -A label=([core]='Xray 服务和二进制' [conf]='Xray 配置目录' [geo]='Geo 数据库'
        [cron]='Xray 和 Geo 定时维护' [state]='管理设置 settings.json' [site]='受管 Nginx 站点'
        [web]='脚本生成的网页' [nginx]='Nginx 软件包' [acme]='acme.sh 程序及本安装续期任务'
        [cert]='部署的证书、私钥与受管暂存，并停用相应续期记录' [bark]='受管 Bark 反代站点（保留后端）')
    local -A remove=()
    local -a choices=()
    if [[ $# == 1 && $1 == all ]]; then
        all=1
        phrase=REMOVE-ALL
        if ((light)); then
            ui_danger '轻量模式全部卸载将中断代理及受管本机 DNS，请确认可通过 SSH 连接。'
            ui_row '移除' '受管 Xray、Geo、代理配置、AdGuard Home 程序、安全防护及每日维护任务'
            ui_row '保留' 'SSH、应用数据、备份、其他站点和证书'
        else
            ui_danger '全部卸载将中断代理、网站、本机 DNS 和 Bark 推送。请确认可直接通过 SSH 连接。'
            ui_row '移除程序' 'Xray、Nginx、acme.sh、AdGuard Home、Bark 和安全防护服务'
            ui_row '同时移除' '受管代理配置、Geo、站点、默认网页和每日维护任务'
            ui_row '保留' 'SSH、应用数据、证书及密钥、ACME 账户和备份'
        fi
        ui_row '防火墙' '仅同步受管端口，保留 SSH 和自定义规则'
        ui_row '组件备份' '按自动备份策略执行，备份不含程序本体。'
        log '发现其他站点、非受管组件或备份失败时停止。执行中途失败需手动核对。'
    elif [[ $phase == menu ]]; then
        [[ $# == "${#keys[@]}" && $* =~ ^[01](\ [01]){10}$ ]] || die '卸载组件列表无效'
    fi
    if [[ $phase == menu ]]; then begin_edit; fi
    if ((rm_agh)); then choices+=('AdGuard Home 程序、服务及自动更新'); fi
    if ((rm_bark)); then
        choices+=('Bark 后端程序、服务及自动更新')
        label[bark]='受管 Bark 反代站点'
    fi
    for key in "${keys[@]}"; do
        remove[$key]=0
        if ((all)); then
            if ((light)); then
                case $key in core|conf|geo|cron|state) remove[$key]=1 ;; esac
            elif [[ $key != cert ]]; then remove[$key]=1; fi
        else
            if [[ $phase == menu ]]; then
                remove[$key]=$1
                shift
            else
                remove[$key]=${removal_flags[$key]:-0}
            fi
            if [[ ${remove[$key]} == 1 ]]; then choices+=("${label[$key]}"); fi
        fi
    done
    if ((light && (rm_bark || remove[site] || remove[web] || remove[nginx] || remove[acme] || remove[cert] || remove[bark]))); then
        die '轻量模式不管理网站、证书或 Bark，未卸载组件。'
    fi
    if ((!all && !${#choices[@]})); then
        if [[ $phase == menu ]]; then log '未选择组件'; fi
        return 0
    fi
    if ((!all)) && [[ $phase != --locked ]]; then
        ui_row '将移除' "${choices[0]}"
        for key in "${choices[@]:1}"; do ui_row '' "$key"; done
        if [[ $phase == --preview ]]; then
            if ((rm_agh)); then ui_row 'DNS 影响' '本机解析服务和管理面板停止，保留配置、凭据及数据'; fi
            if ((rm_bark)); then
                ui_row '推送影响' 'Bark 推送停止，保留注册数据'
                if ((!remove[bark])); then bark_retained_site_hint; fi
            fi
        else
            ui_row '保留' 'SSH、自定义防火墙规则、其他站点、AGH、ACME 账户与证书归档'
            if (( remove[core] || remove[site] || remove[nginx] || remove[bark] )); then
                ui_row '防火墙' '同步已启用的 UFW 受管端口'
            fi
            ui_danger "卸载可能中断服务。配置备份不含程序、证书及 ACME 账户，失败需手工处理。"
        fi
    fi
    if [[ $phase == menu ]]; then
        ask confirm "输入 $phrase 确认执行，回车取消"
        [[ $confirm == "$phrase" ]] || { ui_feedback '已取消，未卸载组件。'; return 0; }
        ui_report
        lock_edit
        if light_installed; then ((light)) || die '部署模式已变化，请重新选择'
        else ((!light)) || die '部署模式已变化，请重新选择'; fi
    fi
    if ((switching)); then
        [[ -f $STATE_DIR/settings.json && ! -L $STATE_DIR/settings.json && -f $SITE && ! -L $SITE &&
           -f $NG_MAIN && ! -L $NG_MAIN ]] || die '完整模式站点或配置缺失，未执行切换。'
        load_config
        [[ ${MODE:-full} == full ]] && cmp -s "$NG_MAIN" <(render_ng_main) ||
            die 'Nginx 主配置并非受管模板，未执行切换。'
        if ((remove[acme])); then
            [[ -f $ACME && -x $ACME && ! -L $ACME ]] && name=$(active_cert_domain) &&
                cert_record_matches "$name" "$CERT_DIR/fullchain.crt" ||
                die '未确认受管 ACME 续期记录，未执行切换。'
        fi
    fi
    if ((all)); then
        stack_flags 1 1 preflight
        components_all_preflight
    fi
    if ((remove[core])); then xray_guard_remove; fi
    if ((all || rm_agh || rm_bark)); then components_apps_preflight; fi
    if (( remove[conf] )) && [[ -e $CONF || -L $CONF ]]; then
        [[ $CONF == "$BASE/config" && -d $CONF && ! -L $CONF ]] || die "配置路径异常"
        shopt -s dotglob nullglob
        configs=("$CONF"/*)
        shopt -u dotglob nullglob
        for f in "${configs[@]}"; do
            [[ -f $f && ! -L $f ]] || die "配置目录含非受管项目 $f"
            case ${f##*/} in
                00_log.json|01_reality_vision_443.json|02_reality_xhttp_443.json|03_tls_xhttp_443.json|\
                04_reality_vision_standalone.json|05_reality_xhttp_standalone.json|06_tls_xhttp_standalone.json|\
                11_dns.json|12_policy.json|z_direct_outbound.json|pubkey.txt) ;;
                *) die "配置目录含非受管文件 $f，取消卸载" ;;
            esac
        done
    fi
    if (( remove[state] && ! remove[conf] )) && [[ -f $CONF/01_reality_vision_443.json ]]; then
        die "保留 V2 配置时必须保留对应的管理参数，避免丢失自定义值"
    fi
    if ((light && remove[state] && !all)); then
        # 保留的服务与任务还要从 settings.json 识别轻量模式，不能回退为整机维护。
        if patrol_agh_expected || systemctl is-active --quiet AdGuardHome; then
            die '保留 AdGuard Home 时需要轻量管理参数。请取消勾选管理参数，或先卸载 AdGuard Home。'
        fi
        daily_reuse || die '无法核对轻量维护计划，未卸载组件。'
        if [[ $DAILY_OS == true || $DAILY_AGH == true ]]; then
            die '保留系统或 AdGuard Home 维护时需要轻量管理参数。请取消勾选管理参数，或先在 5 → 3 停用对应项目。'
        fi
    fi
    if (( ! remove[core] )) && [[ -e $UNIT ]]; then
        (( switching || (!remove[conf] && !remove[site] && !remove[nginx]) )) || die "保留 Xray 服务时需要保留配置和 Web 依赖"
        if (( remove[geo] )) && grep -Eiq '(geosite|geoip|ext|ext-ip|ext-domain):' "$CONF"/*.json; then
            die "当前配置引用了 Geo，请先停用分流"
        fi
    fi
    if (( ! remove[cron] && (remove[core] || remove[geo] || remove[conf]) )); then
        if daily_is_scheduled; then
            daily_edit_load || die '无法确认计划开关'
            if [[ $DAILY_XRAY == true || $DAILY_GEO == true ]]; then
                die '已启用自动维护，请同时选中 Xray 和 Geo 定时维护'
            fi
        elif (( $? != 1 )); then
            die '读取 root 定时任务失败，未移除服务'
        fi
    fi
    if (( remove[bark] )) && [[ -e $BARK_SITE || -L $BARK_SITE ]]; then
        managed_bark || die "Bark 站点已自定义，拒绝移除"
        bark=''
    fi
    if (( remove[site] || remove[web] || remove[nginx] || remove[acme] || remove[cert] || remove[bark] )); then
        : > "$other"
        if [[ -f $NG_MAIN ]]; then
            nginx -T > "$WORK/nginx.dump" 2>"$WORK/nginx.err" || die "无法确认 Nginx 依赖，取消卸载"
            if ((remove[nginx])); then stock=$(debian_stock_site "$NG_MAIN") || stock=''; fi
            awk -v site="$SITE:" -v stock="$stock:" -v bark="$BARK_SITE:" -v drop="${remove[bark]}" '
                /^# configuration file / {skip=($4==site || $4==stock || (drop && $4==bark))} !skip' \
                "$WORK/nginx.dump" > "$other"
        fi
        if ((!all_agh)) && { [[ -x $agh_program ]] || systemctl is-active --quiet AdGuardHome; }; then
            if ((switching)); then
                if [[ $phase != --preview ]]; then light_agh_check "$AGH_CONF" || die '请先将 AdGuard Home 转为本机 DNS。'; fi
            elif [[ ! -r $AGH_CONF ]] || grep -Fq "$CERT_DIR/" "$AGH_CONF"; then adh=1; fi
        fi
        if (( remove[nginx] || remove[cert] )) && [[ -e $SITE && ${remove[site]} == 0 ]]; then
            die "受管站点仍在使用 Nginx 和证书"
        fi
        if (( remove[nginx] || remove[cert] || remove[acme] )) && [[ -f $BARK_SITE && $bark == keep ]]; then
            die "Bark 站点仍需 Nginx 与证书，请保留关联组件"
        fi
        if (( remove[nginx] )); then
            if (( adh )) || [[ -x $ACME && ${remove[acme]} == 0 ]]; then die "证书续期仍可能需要 Nginx Webroot"; fi
            if grep -Eq '^[[:space:]]*(server[[:space:]]*\{|listen[[:space:]]|stream[[:space:]]*\{)' "$other"; then die "发现其他站点，保留共享 Nginx"; fi
            LC_ALL=C apt-get -s remove nginx > "$WORK/apt.plan" || die '无法核对 Nginx 软件包依赖，取消卸载'
            if awk '$1=="Remv" && $2!="nginx" {x=1} END {exit !x}' "$WORK/apt.plan"; then die "Nginx 卸载会影响其他软件包"; fi
        fi
        if (( remove[cert] || remove[acme] )); then
            if (( adh )) || grep -Fq "$CERT_DIR/" "$other"; then die "其他服务仍引用证书，保留证书与续期工具"; fi
        fi
        if (( remove[web] )) && [[ -e $WEB_DIR/index.html || -L $WEB_DIR/index.html ]]; then
            if [[ -L $WEB_DIR || -L $WEB_DIR/index.html || ! -f $WEB_DIR/index.html ]] ||
               grep -Fq "$WEB_DIR" "$other" ||
               ! cmp -s "$WEB_DIR/index.html" <(render_home); then
                die "网页被其他站点使用或已自定义，拒绝移除"
            fi
        fi
        if (( remove[acme] || remove[cert] )); then
            [[ ! -L $home && ! -L $ACME && ! -L $CERT_DIR && ! -L $state && ! -L $state/reload.lock &&
               ! -L $state/active ]] || die "证书或 ACME 路径异常"
            if [[ -s $state/active ]]; then
                cert_name=$(<"$state/active")
                [[ $cert_name =~ ^[a-zA-Z0-9.-]+$ && $cert_name != .* && $cert_name != *..* &&
                   ! -L $state/$cert_name ]] || die "无法识别接管记录，取消卸载"
            fi
            for f in "$home"/*/*.conf; do
                [[ -f $f ]] || continue
                name=$(acme_field "$f" Le_Domain)
                [[ -n $name ]] || continue
                target=$(acme_field "$f" Le_RealKeyPath)
                if [[ $name =~ ^[a-zA-Z0-9.-]+$ && $name != .* && $name != *..* &&
                      ( $f == "$home/$name/$name.conf" || $f == "$home/${name}_ecc/$name.conf" ) &&
                      ( $target == "$state/$name/private.key" || $target == "$CERT_DIR/private.key" ) &&
                      $(acme_field "$f" Le_RealFullChainPath) == "${target%/*}/fullchain.crt" ]]; then
                    [[ ! -L $f && ! -L ${f%/*} && ! -L $state/$name ]] || die "ACME 归档路径异常"
                    records+=("$f")
                elif (( remove[acme] )) || grep -Fq "$CERT_DIR/" "$f"; then
                    die "ACME 还在管理其他证书或交付路径已自定义，取消卸载"
                fi
            done
        fi
        if (( remove[acme] )); then acme_uninstall_plan || die 'ACME 任务预检失败，取消卸载'; fi
    fi
    if [[ -f $SITE ]]; then candidate=$SITE; fi
    if (( remove[site] )) && [[ -e $SITE || -L $SITE ]]; then
        [[ -f $SITE && ! -L $SITE ]] || die "站点路径异常"
        if xray_intentionally_absent && [[ ! -e $STATE_DIR/settings.json && ! -L $STATE_DIR/settings.json ]]; then
            retained_site_parameters || die '无法确认保留站点的域名或路径，拒绝移除'
        else load_config; fi
        render_site > "$WORK/managed.conf"
        sed -n '1,/^}/p' "$WORK/managed.conf" | sed 's@return 301 [^;]*;@return 404;@' > "$WORK/http-only.conf"
        cmp -s "$SITE" "$WORK/managed.conf" || cmp -s "$SITE" "$WORK/http-only.conf" ||
            cmp -s "$SITE" <(render_site h2) || die "受管站点已自定义，拒绝移除"
        change_site=1
        candidate=''
        if (( ! remove[acme] && ! remove[cert] )) && [[ -x $ACME ]]; then
            candidate=$WORK/http-only.conf
            log "保留 HTTP-01 续期验证站点"
        fi
    fi
    if ((change_site)) || [[ -z $bark ]]; then nginx_preflight "$candidate" "$NG_MAIN" "$bark" || exit 1; fi
    if ((all)); then
        disable_jobs=(os agh xray geo acme bark)
    elif ((switching)); then
        disable_jobs=(acme bark)
        if [[ ! -x $agh_program || ! -f $AGH_UNIT || ! -s $AGH_CONF ]]; then disable_jobs+=(agh); fi
    else
        if (( remove[cron] )); then disable_jobs+=(xray geo); fi
        if (( remove[acme] || remove[cert] )); then disable_jobs+=(acme); fi
        if ((rm_agh)); then disable_jobs+=(agh); fi
        if ((rm_bark)); then disable_jobs+=(bark); fi
    fi
    if ((${#disable_jobs[@]})); then
        if daily_present; then
            daily_edit_load || die '请先检查每日任务开关'
            daily_verify plan || die '每日任务预检失败，未移除服务'
        elif (( $? != 1 )); then
            die '读取 root 定时任务失败，未移除服务'
        fi
    fi
    if [[ $phase == --preview ]]; then return 0; fi
    local -a cb_parts=(system)
    if ((remove[core] || remove[conf] || remove[state] || remove[geo])); then cb_parts+=(xray); fi
    if ((remove[site] || remove[nginx] || remove[bark] || remove[web] || change_site)); then cb_parts+=(nginx); fi
    if ((remove[acme] || remove[cert])); then cb_parts+=(acme); fi
    if ((all_agh)); then cb_parts+=(agh); fi
    if [[ -n $all_bark ]]; then cb_parts+=(bark); fi
    if ((all_agh)); then component_agh_managed || die 'AdGuard Home 已变化，取消卸载'; fi
    if [[ -n $all_bark ]]; then
        bark_managed || die 'Bark 服务已不受管理，取消卸载'
        [[ $(bark_revision) == "$all_bark" ]] || die 'Bark 服务或程序已变化，取消卸载'
    fi
    cb_before install "${cb_parts[@]}" || die '卸载前备份失败，未移除服务'
    if ((remove[core])); then xray_guard_remove
    elif ((all)); then removed_core_confirmed || die 'Xray 卸载状态已变化，取消卸载'; fi
    local CB_SKIP=1
    if (( remove[acme] )); then uninstall_acme; fi
    if ((${#disable_jobs[@]})); then
        daily_disable "${disable_jobs[@]}" || die '无法关闭对应的维护项目，取消服务卸载'
    fi
    if ((all_agh)); then agh_remove; fi
    if ((all)); then guard_uninstall; fi
    if [[ -n $all_bark ]]; then bark_uninstall; fi
    if ((all)); then stack_flags; fi
    if (( remove[core] )); then
        if [[ -f $UNIT ]]; then systemctl disable --now xray; fi
        rm -f -- "$UNIT" "$XRAY" "$ROTATE"
        systemctl daemon-reload
        # 保留设置、配置或网站时，明确区分主动卸载和服务意外丢失。
        if ((!all && (!remove[state] || !remove[conf] || !remove[nginx]))); then
            printf '%s\n' removed >"$WORK/xray.removed"
            xm_install "$WORK/xray.removed" "$STATE_DIR/xray.removed" 0600 || die 'Xray 已移除，但无法记录分项卸载状态，请核对巡检结果'
        else
            rm -f -- "$STATE_DIR/xray.removed"
        fi
        if ((!all)); then config_apply_removed_step xray; fi
    fi
    if (( remove[conf] )) && [[ -d $CONF ]]; then
        rm -f -- "${configs[@]}"
        rmdir -- "$CONF"
    fi
    if (( remove[geo] )); then rm -f -- "$SHARE"/{geoip.dat,geosite.dat,geo_ver.txt}; fi
    if (( remove[state] && !light )); then rm -f -- "$STATE_DIR/settings.json"; fi
    if ((change_site)) || [[ -z $bark ]]; then
        if ((change_site)); then
            if [[ -n $candidate ]]; then xm_install "$candidate" "$SITE" 0644; else rm -f -- "$SITE"; fi
        fi
        if [[ -z $bark ]]; then
            rm -f -- "$BARK_SITE"
            if ((!all && !rm_bark)) && bark_exists; then
                printf '%s\n' removed >"$WORK/bark-site.removed"
                xm_install "$WORK/bark-site.removed" "$STATE_DIR/bark-site.removed" 0600 || die '无法记录 Bark 反代卸载状态'
            fi
        fi
        nginx_check
        if systemctl is-active --quiet nginx; then systemctl reload nginx; fi
    fi
    if (( remove[web] )); then rm -f -- "$WEB_DIR/index.html"; fi
    if (( remove[nginx] )); then run_checked '卸载 Nginx' apt-get -y remove nginx; fi
    if (( remove[cert] )); then
        if [[ -d $state ]]; then
            exec 8>"$state/reload.lock"
            flock -w 45 8 || die "证书更新仍在进行"
            [[ ! -s $state/active || $(<"$state/active") == "$cert_name" ]] || die "接管记录已变化"
            rm -f -- "$state"/{active,active.new,nginx.pending,nginx.sha256,agh.pending,agh.sha256,xray.pending,xray.sha256}
        fi
        # 与 acme.sh --remove 一样停用域名记录。旧归档重名时保留两个版本。
        for f in "${records[@]}"; do
            name=${f##*/}; name=${name%.conf}
            mv -T --backup=numbered -- "$f" "$f.removed"
            rm -f -- "$state/$name"/{private.key,fullchain.crt,type,type.new}
        done
        if [[ -n $cert_name ]]; then rm -f -- "$state/$cert_name"/{private.key,fullchain.crt,type,type.new}; fi
        exec 8>&-
        remove_deployed_cert
    fi
    # 组件清单的组合提交由外层统一同步。独立分项卸载也必须回收失效的受管规则。
    if [[ $phase == menu ]] && ((all || remove[core] || remove[site] || remove[nginx] || remove[bark])); then
        local ufw_cleanup_skipped=0
        if ((light)); then MODE=light firewall_sync
        else firewall_sync; fi
        if ((!all && remove[core] && !ufw_cleanup_skipped)); then config_apply_removed_step existing; fi
    fi
    # 防火墙同步仍需区分轻量模式，避免按无关站点推断受管入口。
    if (( remove[state] && light )); then rm -f -- "$STATE_DIR/settings.json"; fi
    if ((all)); then
        # 仅完整卸载成功才清空计划设置。分项卸载保留已关闭项目。
        rm -f -- "$STATE_DIR/daily.json" "$STATE_DIR/xray.removed"
        if ((light)); then cb_engine retained-seal light
        else
            rm -f -- "$STATE_DIR/bark-site.removed"
            cb_engine retained-seal
        fi || die '服务已卸载，但保留数据清单写入失败。请先核对保留项。'
        rm -f -- "$STATE_DIR/overview.json" 2>/dev/null || :
        rm -f -- "$STATE_DIR/config.pending-apply" || die '完整卸载完成，但配置待应用记录清理失败'
        if ((light)); then log '  已记录保留数据。可在 6 → 2 选择轻量 Xray 恢复点重新部署。'
        else log '  已记录保留数据。可在 6 → 2 选择整机恢复点，默认保留本机 Bark 注册库。'; fi
    fi
    log "选定组件已移除。"
}
