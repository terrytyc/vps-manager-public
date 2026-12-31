# 自检只读取运行状态和配置，不采用安装、修复或证书发布分支。
audit_path() {
    local p=$1 kind=$2 want=$3 have
    if [[ -L $p || ( $kind == d && ! -d $p ) || ( $kind == f && ! -f $p ) ]]; then
        issue "缺失、类型不符或使用了软链接  $p"
        return 0
    fi
    have=$(stat -c '%a %U:%G' -- "$p") || have=未知
    if [[ $have != "$want" ]]; then issue "$p  当前 $have，应为 $want"; fi
}
audit_history() {
    local p
    for p in "$@"; do
        if [[ -e $p || -L $p ]]; then note "发现旧路径  $p  请核对引用"; fi
    done
}
audit_geo() {
    local pid rule
    pid=$(systemctl show -p MainPID --value xray) || pid=''
    if [[ ! $pid =~ ^[1-9][0-9]*$ || ! /proc/$pid/exe -ef $XRAY ]] ||
       ! grep -Fzxq "XRAY_LOCATION_ASSET=$SHARE" "/proc/$pid/environ" 2>/dev/null; then
        issue "Xray 运行程序或 Geo 目录与服务单元不一致，核对后通过 2 → 5 重启"
        return 0
    fi
    if ! grep -qxE '[0-9]{8,14}' "$SHARE/geo_ver.txt" 2>/dev/null; then issue 'Geo 版本记录缺失或格式错误'; fi
    # 模板不一定已启用分流。用服务账号做离线配置测试，强制读取两份实际规则库。
    rule='{"log":{"loglevel":"warning"},"outbounds":[{"protocol":"freedom","tag":"direct"}],"routing":{"rules":[{"type":"field","ip":["geoip:cn"],"outboundTag":"direct"},{"type":"field","domain":["geosite:cn"],"outboundTag":"direct"}]}}'
    if ! printf '%s\n' "$rule" | runuser -u xray -- env XRAY_LOCATION_ASSET="$SHARE" "$XRAY" run -test -format json -config stdin: >/dev/null 2>&1; then
        issue 'Xray 服务账号加载 GeoIP 或 GeoSite 测试失败，请检查权限和规则库'
    elif [[ $(systemctl show -p MainPID --value xray) != "$pid" ]]; then
        issue '检查期间 Xray 进程发生变化，请重新检查'
    else ui_row 'Geo 数据' "$SHARE" '运行路径及两份规则库读取正常'; fi
}
audit_apps() {
    local flags=$STATE_DIR/stack.json selected='' actual_agh=false actual_bark=false msg=''
    local light=${1:-0}
    if [[ -x $AGH_BIN && -s $AGH_CONF ]]; then actual_agh=true; fi
    if ((!light)) && bark_exists; then
        if bark_managed; then actual_bark=true
        else issue 'Bark 程序、服务单元或运行账号不符合受管要求'; fi
    elif ((!light)) && [[ -e $BARK_SITE || -L $BARK_SITE ]]; then
        issue 'Bark 反代仍在使用，但后端缺失，请在 4 → 5 核对'
    fi
    if [[ -f $flags && ! -L $flags ]]; then
        audit_path "$flags" f '600 root:root'
        selected=$(jq -ser 'select(length==1)|.[0]|select(keys==["agh","bark"] and all(.[];type=="boolean"))|[.agh,.bark]|@tsv' "$flags" 2>/dev/null) || selected=''
        if [[ -z $selected ]]; then issue 'stack.json 字段或类型错误'
        elif [[ $selected != "$actual_agh"$'\t'"$actual_bark" ]]; then issue 'stack.json 与实际受管的 AdGuard Home 或 Bark 不一致'
        elif ((light)); then ui_row '组件清单' '与轻量模式实际安装一致'
        elif [[ $actual_agh$actual_bark != truetrue ]]; then note '使用自选组件，与整机默认选择不同'
        else ui_row '组件清单' '与整机默认项和实际安装一致'; fi
    else issue '受管组件清单 stack.json 缺失或路径异常'; fi
    if [[ $actual_agh == true ]]; then
        if ! (agh_update_layout) >/dev/null 2>&1; then issue 'AdGuard Home 更新权限或账号异常，请执行 --repair-agh'; fi
        audit_path "$AGH_BIN" f '755 root:root'
        audit_path "$AGH_UNIT" f '644 root:root'
        audit_path "$AGH_CONF" f "600 $AGH_USER:$AGH_GROUP"
        for msg in "${AGH_CONF%/*}" "$AGH_WORK" "$AGH_WORK/data" "$AGH_WORK/userfilters"; do
            audit_path "$msg" d "700 $AGH_USER:$AGH_GROUP"
        done
        if ((!light)); then
            if ! msg=$(agh_cert_users); then issue '无法核验 AdGuard Home 证书配置'
            elif [[ $msg == @agh* ]] && ! agh_cert_access_ready; then issue 'AdGuard Home 证书或私钥只读权限异常'; fi
        fi
        if service_paused AdGuardHome && service_autostart_enabled AdGuardHome; then
            note 'AdGuard Home 已临时停止，保留开机启动'
        elif ! service_autostart_enabled AdGuardHome || ! systemctl is-active --quiet AdGuardHome; then
            issue 'AdGuard Home 未启动或未设置开机启动'
        else
            if ! agh_runtime_check; then
                issue 'AdGuard Home 进程身份、程序或工作目录与模板不符'
            elif ((!light)) && ! (DOMAIN=$(agh_admin_data domain) && agh_health); then
                issue 'AdGuard Home DNS 解析检查失败'
            else
                ui_row 'AdGuard Home' "进程身份 $AGH_USER" '程序与目录权限已核对'
            fi
        fi
    fi
    if [[ $actual_bark == true ]]; then
        if service_paused "$BARK_SERVICE"; then
            if msg=$(bark_layout_check paused); then note 'Bark 已临时停止，保留开机启动'
            else issue "${msg:-Bark 运行环境检查失败}"; fi
        elif msg=$(bark_layout_check); then ui_row 'Bark' '原生程序、服务、端口与数据权限一致'
        else issue "${msg:-Bark 运行环境检查失败}"; fi
    fi
}
audit_structure() {
    local p svc detached=${1:-0} web=${2:-1} light=${3:-0}
    ui_title '运行路径、权限与组件'
    if ((!detached)); then
        audit_path "$XRAY" f '755 root:root'
        audit_path "$UNIT" f '644 root:root'
        audit_path "$LOGDIR" d '750 xray:xray'
        for p in "$LOGDIR"/{access,error}.log; do audit_path "$p" f '640 xray:xray'; done
        for p in "$BASE" "$SHARE"; do audit_path "$p" d '755 root:root'; done
        for p in "$SHARE"/{geoip.dat,geosite.dat,geo_ver.txt} "$ROTATE"; do
            audit_path "$p" f '644 root:root'
        done
        if [[ $(id -gn xray 2>/dev/null) != xray || $(getent passwd xray | cut -d: -f6,7) != /nonexistent:/usr/sbin/nologin ]]; then
            note 'Xray 服务账号与默认主组、主目录或登录方式不同'
        fi
        audit_geo
    fi
    if ((web)); then
        audit_path "$NG_MAIN" f '644 root:root'
        audit_path "${SITE%/*}" d '755 root:root'
        if ((!detached)) || [[ -e $SITE ]]; then
            audit_path "$WEB_DIR" d '755 root:root'
            audit_path "$SITE" f '644 root:root'
            if ! retained_http_only; then audit_path "$WEB_DIR/index.html" f '644 root:root'; fi
        fi
        if ((!detached)) || retained_tls; then audit_path "$CERT_DIR" d '755 root:root'; fi
    fi
    if ((!light)) && [[ -e $BARK_SITE ]]; then audit_path "$BARK_SITE" f '644 root:root'; fi
    audit_path /root/log d '700 root:root'
    for svc in nginx xray AdGuardHome; do
        if [[ $svc == xray && $detached == 1 || $svc == nginx && $web == 0 ]]; then continue; fi
        if [[ $svc == AdGuardHome && ! -e $AGH_UNIT ]]; then continue; fi
        if [[ $(systemctl show -p NeedDaemonReload --value "$svc") != no ]]; then issue "$svc 服务单元尚未由 systemd 加载"; fi
    done
    audit_apps "$light"
    ufw_audit
    audit_history "$STATE_DIR/ufw.ports" /root/reload.sh /root/auto_update.sh /root/show_speed.sh /opt/AdGuardHome "$BASE/share" /root/docker/bark
}
audit_notifications() {
    local bn_enabled bn_custom bn_token bn_use_default file=$STATE_DIR/notify.json
    if [[ -e $file || -L $file ]]; then audit_path "$file" f '600 root:root'; fi
    if ! notify_read scheduled ||
       { [[ -f $file ]] && ! jq -e 'keys==["enabled","token"] or keys==["enabled","token","use_default"]' "$file" >/dev/null 2>&1; }; then
        issue 'Bark 通知设置无效，请在 5 → 7 核对'
    elif [[ -z $bn_token && ( ! -e $file || $bn_enabled == true || $bn_use_default == false ) ]]; then
        ui_row '定时通知' '未配置令牌，跳过'
    elif [[ $bn_enabled != true ]]; then
        note 'Bark 定时通知已关闭'
    else
        case $(notify_backend_state) in
            absent) ui_row '定时通知' '未安装 Bark，跳过' ;;
            missing)
                # 反代或清单要求的后端缺失已在 audit_apps 报错。
                if bark_backend_required; then ui_row '定时通知' 'Bark 后端缺失，无法推送'
                else issue '已启用定时通知，但 Bark 后端缺失，无法推送'; fi ;;
            present)
                if service_paused "$BARK_SERVICE"; then ui_row '定时通知' 'Bark 临时停止，已暂停推送'
                elif [[ -n ${bn_custom:-} ]]; then note 'Bark 定时通知使用自定义令牌'
                else ui_row '定时通知' '已开启，使用默认令牌'; fi ;;
        esac
    fi
}
audit_job_defaults() {
    local job light=${1:-0} next=${2:-}
    if [[ -f $STATE_DIR/daily.json ]]; then
        audit_path "$STATE_DIR/daily.json" f '600 root:root'
        if ((!light)) && { [[ $next != 03:15 ]] || ! jq -e 'length==6 and all(.[]; .==true)' "$STATE_DIR/daily.json" >/dev/null; }; then
            note '下次维护时间或项目与默认值不同，整机默认北京时间 03:15、六项全开'
        fi
    fi
    if ((!light)); then audit_notifications; fi
    for job in /etc/cron.{hourly,daily,weekly,monthly}/*; do
        [[ -f $job && -x $job ]] || continue
        if awk '/^[[:space:]]*#/ {next} /config_xray[.]sh.*--(daily|scheduled|update-core|update-geo|update-os|maintenance)|auto_update[.]sh|[.]acme[.]sh.*--cron|AdGuardHome.*--update/ {hit=1} END{exit !hit}' "$job"; then
            note '周期目录存在其他维护脚本，请核对是否重复'
            break
        fi
    done
    local timers
    if ! timers=$(systemctl list-unit-files --type=timer --no-legend --no-pager); then note '无法核对系统定时器'
    elif grep -Ei '^(.*(xray|acme|adguard|bark|auto.update|geoip|geosite).*\.timer)[[:space:]]+(enabled|linked|generated)' <<<"$timers" >/dev/null; then
        note '检测到额外组件定时器，请核对是否重复维护'
    fi
}

# 以保存的 V2 参数和独立安装模板为基准。只显示文件名和检查结果。
audit_install() (
    local faults=0 notes=0 same=0 path ref mode t rc=0 svc detached=0 web=1 check_tls=1 light=0
    if light_installed; then light=1 web=0 check_tls=0; fi
    issue() { faults=$((faults+1)); ui_row '异常' "$*"; }
    note() { notes=$((notes+1)); ui_row '提示' "$*"; }
    same_file() {
        if [[ ! -L $1 && -f $1 ]] && cmp -s -- "$1" "$2"; then
            same=$((same+1))
        elif [[ ! -L $1 && -f $1 ]] && { { [[ $1 == "$SITE" ]] && cmp -s "$1" <(render_site h2); } ||
            { [[ $1 == "$CONF/06_tls_xhttp_standalone.json" ]] && xray_h2_compatible "$1" "$2"; }; }; then
            note "当前仅启用 H2，可通过 1 → 6 启用 H3  $1"
        elif [[ ${3-} == optional && -s $1 ]]; then note "与推荐模板不同，保留现状  $1"
        else issue "缺失或与生成结果不同  $1"; fi
    }
    if ((light)); then ui_title '轻量模式管理参数与生成配置'
    else ui_title '管理参数、生成配置与站点'; fi
    if initial_pending; then issue "$(initial_status)"; fi
    if config_apply_pending; then issue "$(config_apply_status)"; fi
    STAGE=$(mktemp -d "$WORK/audit.XXXXXXXX")
    if ! xray_absent_for_apps; then
        require_v2
        ui_row '校验候选配置' '若生成失败，请在菜单 1 → 5 核对参数和规则库。'
        render_all >"$STAGE/render.log" 2>&1
        stage_services
        shopt -s nullglob dotglob
        for ref in "$STAGE/config"/*; do
            path=$CONF/${ref##*/}
            same_file "$path" "$ref"
            if [[ -f $path && $(stat -c '%a %U:%G' "$path") != '640 root:xray' ]]; then issue "文件权限应为 640 root:xray  $path"; fi
        done
        for path in "$CONF"/*; do
            if [[ ! -f $STAGE/config/${path##*/} ]]; then issue "配置目录有额外文件  $path"; fi
        done
        shopt -u nullglob dotglob
        same_file "$STATE_DIR/settings.json" "$STAGE/settings.json"
        same_file "$UNIT" "$STAGE/unit"
        same_file "$ROTATE" "$STAGE/rotate"
        if ((web)); then same_file "$SITE" "$STAGE/site.conf"; fi
        for path in "$STATE_DIR" "$STATE_DIR/settings.json" "$CONF"; do
            case $path in "$CONF") mode='750 root:xray' ;; "$STATE_DIR") mode='700 root:root' ;; *) mode='600 root:root' ;; esac
            if [[ $(stat -c '%a %U:%G' "$path") != "$mode" ]]; then issue "$path 权限应为 $mode"; fi
        done
    else
        detached=1
        ui_row '检查范围' 'Xray 已卸载，核对保留组件'
        if ! (diagnose_removed_xray); then issue 'Xray 服务状态与卸载记录冲突'; fi
        if ! retained_nginx; then web=0; fi
        if ! retained_tls; then check_tls=0; fi
        if [[ -f $STATE_DIR/settings.json ]]; then
            read_state "$STATE_DIR/settings.json"
            validate_settings fields
            audit_path "$STATE_DIR/settings.json" f '600 root:root'
            if ((check_tls)); then
                DOMAIN=$(site_cert_domain) || die '无法确认保留站点的域名，请检查 Nginx 与 ACME。'
            fi
        elif ((check_tls)); then
            retained_site_parameters || die '无法确认保留站点的域名或路径，请检查 Nginx 与 ACME。'
        else DOMAIN=''; fi
        P_TLS=0
        if ((web)) && [[ -f $SITE ]]; then
            if retained_http_only; then
                render_site | sed -n '1,/^}/p' | sed 's@return 301 [^;]*;@return 404;@' >"$STAGE/site.conf"
            else render_site >"$STAGE/site.conf"; fi
            same_file "$SITE" "$STAGE/site.conf"
        fi
    fi
    render_job_rotation >"$STAGE/jobs.std"
    if ((web)); then
        render_bark_site >"$STAGE/bark.std"
        render_home >"$STAGE/home.std"
        render_ng_main >"$STAGE/nginx.std"
        render_ng_limit >"$STAGE/limit.std"
        render_ng_rotate >"$STAGE/rotate.std"
        same_file "$NG_MAIN" "$STAGE/nginx.std" optional
        if [[ -e $BARK_SITE || -L $BARK_SITE ]]; then
            same_file "$BARK_SITE" "$STAGE/bark.std" optional
        elif bark_managed; then
            note '已安装 Bark，未配置受管站点，外部访问需自行提供反代'
        fi
        if ((!detached)) || { [[ -e $SITE ]] && ! retained_http_only; }; then
            same_file "$WEB_DIR/index.html" "$STAGE/home.std" optional
        fi
        same_file "${UNIT%/*}/nginx.service.d/override.conf" "$STAGE/limit.std" optional
        same_file "${ROTATE%/*}/nginx" "$STAGE/rotate.std" optional
    fi
    same_file "${ROTATE%/*}/xray_manager_jobs" "$STAGE/jobs.std"
    if [[ -x $AGH_BIN || -e $AGH_UNIT ]]; then
        if (agh_guard_unit); then
            same=$((same+1))
            [[ $(systemctl show -p WorkingDirectory --value AdGuardHome) == "$AGH_WORK" ]] || issue 'AdGuard Home 的工作目录不匹配'
        else issue 'AdGuard Home 的服务单元不匹配'; fi
        if [[ ! -x $AGH_BIN || ! -f $AGH_CONF || ! -d $AGH_WORK/data ]] ||
           ! agh_check_as_user; then
            issue 'AdGuard Home 程序、配置或数据目录检查失败'
        elif ((light)); then
            if light_agh_check; then ui_row 'AdGuard Home' '本机 DNS 与面板监听符合轻量模式'
            else issue 'AdGuard Home 不符合轻量模式的本机 DNS 和面板设置'; fi
        else
            agh_template | sed "s/__MANAGED_DOMAIN__/$DOMAIN/g" > "$STAGE/default-agh.yml"
            local diff_keys
            if diff_keys=$(python3 -I - "$AGH_CONF" "$STAGE/default-agh.yml" 2>/dev/null <<'PY'
@@file tools/audit_install.py
PY
            ); then
                if [[ -n $diff_keys ]]; then note "AdGuard Home 与默认设置不同  $diff_keys"; fi
            else issue '无法检查 AdGuard Home 字段或登录配置'; fi
        fi
    fi
    if ((!detached)); then
        ui_row 'Xray 参数' '已按保存的参数核对运行配置'
        ui_row '出站解析' "$DOMAIN_STRATEGY"
        if ((light)); then
            ui_row '服务器 IP' "$SERVER_IP"
            ui_row 'REALITY 目标' "$DOMAIN"
            ui_light_ports
        else ui_row '独立端口' "$P_VIS / $P_REAL / $P_TLS" 'Vision / REALITY XHTTP / TLS XHTTP'; fi
    fi
    if ((web)); then
        if ! nginx -T >"$STAGE/ng.dump" 2>&1; then issue 'Nginx 配置检查失败'
        else
            if ((!detached)) || [[ -f $SITE ]]; then
                grep -Fq "configuration file $SITE:" "$STAGE/ng.dump" || issue '未加载受管站点'
            fi
            if awk -v a="$SITE:" -v b="$BARK_SITE:" '$1=="#" && $2=="configuration" && $3=="file" && $4~/^\/etc\/nginx\/conf[.]d\// && $4!=a && $4!=b {found=1} END{exit !found}' "$STAGE/ng.dump"; then
                note 'Nginx 还加载了其他站点配置，已保留'
            fi
            if managed_bark; then grep -Fq "configuration file $BARK_SITE:" "$STAGE/ng.dump" || issue '未加载 Bark 站点'; fi
        fi
    fi
    ui_row '与模板一致' "$same 个文件"
    logrotate -d /etc/logrotate.conf >"$STAGE/rotate.log" 2>&1 || issue '日志轮转验证失败'
    # 下方 daily_verify 在启用受管项目时核对 cron 及开机状态。
    for svc in nginx xray; do
        if [[ $svc == xray && $detached == 1 || $svc == nginx && $web == 0 ]]; then continue; fi
        if ! systemctl is-active --quiet "$svc" || ! service_autostart_enabled "$svc"; then issue "$svc 未运行或未设为开机启动"; fi
    done
    if ((!detached)); then (health) || issue '服务监听检查失败'
    elif ((web)); then (patrol_ports nginx) || issue 'Nginx 监听检查失败'; fi
    if guard_present; then
        local guard_notes
        if guard_notes=$(guard_health); then
            ui_row '安全防护' '配置与运行状态一致'
            if [[ -n $guard_notes ]]; then note "${guard_notes//$'\n'/，}"; fi
        else issue '安全防护检查失败'; fi
    fi
    audit_structure "$detached" "$web" "$light"
    host_audit "$web" "$light"
    for path in /root/log/{nginx,xray}_{access,error}.log; do
        t=${path##*/}
        if [[ $t == xray_* && $detached == 1 || $t == nginx_* && $web == 0 ]]; then continue; fi
        [[ -L $path && -e $path && $path -ef /var/log/${t/_//} ]] || note "日志别名缺失或自定义  $path"
    done
    ui_title '计划任务与系统调优'
    if t=$(daily_verify time inspect); then
        daily_summary "$t"
        audit_job_defaults "$light" "$t"
    else issue '维护计划需要检查，请选 5 → 3'; fi
    tuning_audit || note '系统参数与推荐值有差异，菜单 5 → 4 可核对'
    if ((check_tls)); then ui_title '证书与交付结构'; fi
    if ((!light)) && [[ ! -s $CERT_DIR/.acme/active && -f $STATE_DIR/daily.json ]] && jq -e '.acme==true' "$STATE_DIR/daily.json" >/dev/null; then
        issue '已开启证书维护但缺少 ACME 接管标记'
    fi
    if ((check_tls)) && [[ -s $CERT_DIR/.acme/active && ( $detached == 0 || -x $ACME ) ]]; then
        if ! grep -qx 'VER=3.1.8' "$ACME"; then note 'acme.sh 与安装版本 3.1.8 不同'; fi
        if [[ $(cert_curve "$CERT_DIR/fullchain.crt") != secp384r1 ]]; then note '当前证书曲线与新装 EC-384 不同'; fi
        if [[ ! -L $CERT_DIR/.xray-current || ! -L $CERT_DIR/fullchain.crt || ! -L $CERT_DIR/private.key ]]; then
            note '部署证书未使用目录链接'
        elif [[ ! $CERT_DIR/fullchain.crt -ef $CERT_DIR/.xray-current/fullchain.crt ||
                ! $CERT_DIR/private.key -ef $CERT_DIR/.xray-current/private.key ]]; then issue '证书或私钥链接不一致'; fi
        if [[ ! -s $CERT_DIR/.acme/$(active_cert_domain)/type ]]; then note '未记录受管证书类型'; fi
        local detail
        if detail=$(cert_stamps check 2>&1); then ui_row '加载记录' '与当前证书指纹一致'
        else issue "${detail#错误：}"; fi
        if [[ -L $CERT_DIR/.xray-current ]] && ((P_TLS)); then
            if [[ $(stat -Lc '%a %U:%G' "$CERT_DIR/.xray-current") != '711 root:root' ||
                  $(stat -Lc '%a %U:%G' "$CERT_DIR/fullchain.crt") != '644 root:root' ]]; then
                issue '证书目录或证书文件权限与交付模板不同'
            fi
            if [[ $(stat -Lc '%a %U:%G' "$CERT_DIR/private.key") != '640 root:xray' ]] || ! xray_cert_access_ready; then issue 'Xray 对当前证书或私钥的读取权限异常'; fi
        fi
        (set -e; check_acme passive) || issue '证书归档、计划或端口检查失败'
    elif ((check_tls)); then
        if cert_delivery_ready; then note '证书有效，未由本脚本接管 ACME'
        else issue '缺少有效证书或部署回调尚未完成'; fi
    fi
    ui_row '核对完成' "异常 $faults 项，提示 $notes 项" '未修改配置或执行更新'
    if ((faults)); then rc=3; fi
    exit "$rc"
)
