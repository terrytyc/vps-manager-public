job_rotation() (
    local f=${ROTATE%/*}/xray_manager_jobs tmp committed=0
    if [[ -L $f || ( -e $f && ! -f $f ) ]]; then die '维护日志轮转文件路径异常'; fi
    if [[ -e $f ]]; then
        if ! job_rotation_managed "$f"; then
            if [[ ${1:-} == ensure ]]; then log '保留自定义维护日志轮转文件。'; return 0; fi
            die '已有同名或混合轮转配置，请先核对。'
        fi
        if [[ ${1:-} == ensure ]] && cmp -s "$f" <(render_job_rotation); then return 0; fi
    fi
    tmp=$(mktemp -d "$WORK/rotation.XXXXXXXX") || return 1
    trap '
        [[ $tmp == "$WORK"/rotation.???????? ]] && rm -rf -- "$tmp"
        if [[ $committed == 1 ]]; then
            log "轮转配置提交或验证失败，请手动检查 $f 并执行 logrotate -d /etc/logrotate.conf"
        fi
    ' EXIT
    # 按系统配置的原顺序在临时目录里检查整组规则，提前发现重复条目。
    mkdir "$tmp/rules" || return 1
    cp -a /etc/logrotate.d/. "$tmp/rules/" || return 1
    rm -f -- "$tmp/rules/xray_manager_jobs" || return 1
    render_job_rotation > "$tmp/rules/xray_manager_jobs" || return 1
    awk -v dir="$tmp/rules" '
        $1=="include" && ($2=="/etc/logrotate.d" || $2=="/etc/logrotate.d/") { $2=dir; count++ }
        { print }
        END { if (count!=1) exit 1 }
    ' /etc/logrotate.conf > "$tmp/main.conf" || die "无法定位系统轮转配置的 include，未提交"
    if ! logrotate -d "$tmp/main.conf" > "$tmp/check" 2>&1; then
        grep '^error:' "$tmp/check" >&2 || :
        die "维护日志轮转预检失败，未提交"
    fi
    if cmp -s "$tmp/rules/xray_manager_jobs" "$f"; then log "维护日志轮转规则已生效"; return 0; fi
    cb_before edit system || die '轮转规则备份失败，未保存'
    committed=1
    xm_install "$tmp/rules/xray_manager_jobs" "$f" 0644 || return 1
    if ! logrotate -d /etc/logrotate.conf > "$tmp/check" 2>&1; then
        grep '^error:' "$tmp/check" >&2 || :
        return 1
    fi
    committed=0
    log "维护日志轮转检查通过"
)



# 覆盖重装只替换所选程序。配置修复、证书签发和计划管理走各自菜单。
ri_nginx_candidate() {
    local installed candidate
    installed=$(dpkg-query -W -f='${Version}' nginx) || die "未检测到 Debian 的 nginx 包"
    candidate=$(LC_ALL=C apt-cache policy nginx | awk '$1=="Candidate:" {print $2; exit}')
    [[ -n $candidate && $candidate != '(none)' ]] || die "找不到 nginx 候选包，请核对 APT 软件源"
    dpkg --compare-versions "$candidate" ge "$installed" || die "拒绝将 nginx 从 $installed 降级到 $candidate"
    printf '%s\n' "$candidate"
}

ri_apt() {
    LC_ALL=C DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get \
        -o "Dir::Cache::archives=$1/archives/" -o Dpkg::Options::=--force-confold \
        --no-remove --no-install-recommends --reinstall -y "$3" install "nginx=$2"
}

ri_nginx_prepare() {
    local dir=$1 version=$2 cache=$3
    local -a debs
    # 仅将包缓存放在 _apt 可进入的独立目录，候选程序及安装计划仍在私有工作区。
    install -d -m 0755 "$cache/archives"
    install -d -m 0700 -o _apt -g root "$cache/archives/partial"
    chmod 0711 "$cache"
    ri_apt "$cache" "$version" -s > "$dir/plan"
    if ! awk '
        /^(Remv|Purg) / {bad=1}
        /^(Inst|Conf) / && $2!="nginx" && $2!="nginx-common" {bad=1}
        /^Inst nginx / {found=1}
        END {exit (bad || !found)}' "$dir/plan"; then
        cat "$dir/plan" >&2
        die "APT 无法仅重装 nginx 及必要的 nginx-common，请核对软件源、版本和待处理的软件包"
    fi
    ri_apt "$cache" "$version" --download-only || die "nginx 包下载失败，尚未安装。请检查 APT 索引及网络"
    debs=("$cache"/archives/nginx_*.deb)
    [[ ${#debs[@]} == 1 && -s ${debs[0]} ]] || die "没有唯一的 nginx 安装包"
    [[ $(dpkg-deb -f "${debs[0]}" Package) == nginx &&
       $(dpkg-deb -f "${debs[0]}" Version) == "$version" ]] || die "nginx 包名或版本不匹配"
    dpkg-deb -x "${debs[0]}" "$dir/pkg"
    "$dir/pkg/usr/sbin/nginx" -t -c "$NG_MAIN" || die "新版 nginx 未通过现有配置检查"
}

ri_nginx_process() {
    local pid
    pid=$(systemctl show -p MainPID --value nginx) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef /usr/sbin/nginx ]]
}

ri_nginx_install() {
    local cache=$1 version=$2 i
    systemctl is-active --quiet nginx || die "Nginx 已停用，取消安装以免包管理器启动服务"
    ri_apt "$cache" "$version" --no-download || die "nginx 软件包安装失败，请检查 dpkg --audit 和 nginx -t"
    [[ $(dpkg-query -W -f='${Version}' nginx) == "$version" ]] || die "nginx 安装后的版本异常"
    nginx_check -c "$NG_MAIN"
    # Debian postinst 会尝试在线升级，已切换到新文件时不再发第二次重启。
    for ((i=0; i<10; i++)); do
        if ri_nginx_process; then break; fi
        sleep 0.3
    done
    if ! ri_nginx_process; then
        systemctl is-active --quiet nginx || die "nginx 包已安装但服务未运行，请检查 journalctl -u nginx"
        systemctl try-restart nginx
    fi
    if ! systemctl is-active --quiet nginx || ! ri_nginx_process; then die "nginx 新进程检查失败，请检查 journalctl -u nginx"; fi
    if managed_bark; then check_bark_listener; fi
    log "nginx $version 覆盖安装完成"
}

ri_acme_prepare() {
    local dir=$1 current='' version=3.1.8
    if [[ -f $ACME ]]; then
        current=$(awk -F= '$1=="VER" {gsub(/["\047[:space:]]/, "", $2); print $2;exit}' "$ACME")
        if [[ $current =~ ^[0-9]+(\.[0-9]+)*$ && $(printf '%s\n' "$current" "$version" | sort -V | tail -1) != "$version" ]]; then
            die "现有 acme.sh 高于 $version，未降级"
        fi
    fi
    curl -qfsSL --retry 3 --proto '=https' --proto-redir '=https' --max-time 120 -o "$dir/acme.tar.gz" \
        https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/tags/3.1.8
    printf '%s  %s\n' 86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7 \
        "$dir/acme.tar.gz" | sha256sum -c --status || die "acme.sh 发行包 SHA-256 校验失败"
    tar -xzf "$dir/acme.tar.gz" -C "$dir"
    sh -n "$dir/acme.sh-$version/acme.sh"
    grep -qx "VER=$version" "$dir/acme.sh-$version/acme.sh" || die "acme.sh 版本不符"
}

ri_acme_install() {
    local src=$1/acme.sh-3.1.8 home=${ACME%/*} folder file dst
    # 不调用 --install，避免改动续期计划、账户参数、域名记录和自定义 hook。
    mkdir -p "$home"
    for folder in dnsapi notify deploy; do
        mkdir -p "$home/$folder"
        for file in "$src/$folder"/*.sh; do
            [[ -f $file ]] || continue
            dst=$home/$folder/${file##*/}
            if [[ ! -e $dst && ! -L $dst ]]; then xm_install "$file" "$dst" 0700; fi
        done
    done
    xm_install "$src/acme.sh" "$ACME" 0700
    if ! cmp -s "$src/acme.sh" "$ACME" || [[ ! -x $ACME ]]; then die "acme.sh 程序写入后检查失败"; fi
    log "acme.sh 3.1.8 主程序已覆盖，保留现有插件和 hook 并补齐缺失插件。未签发或续期。"
}

component_agh_managed() {
    if [[ -n ${AGH_UNIT:-} ]] && declare -F agh_guard_unit >/dev/null; then (agh_guard_unit) || return 1; fi
    local bin=${AGH_BIN:-${AGH_CONF%/*}/AdGuardHome} data=${AGH_WORK:-${AGH_CONF%/*}} start
    [[ -f $bin && -x $bin && -f $AGH_CONF && -d $data && $(realpath -e "$data") == "$data" &&
       $(realpath -e "$bin") == "$bin" && $(realpath -e "$AGH_CONF") == "$AGH_CONF" ]] || return 1
    start=$(systemctl show -p ExecStart --value AdGuardHome) || return 1
    [[ $start == *"path=$bin ;"* && $start == *"argv[]=$bin -s run -c $AGH_CONF -w $data --no-check-update ;"* ]]
}
agh_binary_valid() {
    [[ -x $1 && -f $1 && ! -L $1 && $(stat -c '%u:%g:%a:%h' -- "$1") == 0:0:755:1 ]]
}
ri_agh_version() {
    local version
    agh_binary_valid "$1" || die 'AdGuard Home 程序权限异常，未执行'
    version=$("$1" --version 2>&1) || die '无法读取 AdGuard Home 版本'
    [[ $version =~ v([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || die '无法核实 AdGuard Home 稳定版版本，已取消'
    printf '%s\n' "${BASH_REMATCH[1]}"
}
ri_agh_revision() {
    local status cert_users
    component_agh_managed || die '未找到受管的 AdGuard Home 程序、配置和服务，取消操作'
    agh_update_layout || return 1
    cert_users=$(agh_cert_users) || return 1
    if [[ $cert_users == @agh* ]]; then
        agh_cert_access_ready || die 'AdGuard Home 证书读取检查失败，取消替换'
    fi
    ri_agh_version "$AGH_BIN" >/dev/null || return 1
    status=$(agh_update_state) || die 'AdGuard Home 运行状态异常，请先核对服务'
    if [[ $status == active ]]; then agh_runtime_check || die 'AdGuard Home 进程身份异常，取消操作'; fi
    printf '%s ' "$status"
    sha256sum -- "$AGH_BIN" "$AGH_CONF" "$AGH_UNIT" | sha256sum
}
# 仅 root 可替换受管程序。手动更新、每日维护和保留配置重装共用一次原子发布。
agh_publish_candidate() {
    local candidate=$1 revision=$2
    [[ $(ri_agh_revision) == "$revision" ]] || die 'AdGuard Home 程序、配置或服务已变化，取消替换'
    xm_install "$candidate" "$AGH_BIN" 0755 || return 1
    cmp -s "$candidate" "$AGH_BIN" && agh_update_layout || die 'AdGuard Home 程序替换后校验失败'
    if [[ $revision == active\ * ]]; then
        systemctl try-restart AdGuardHome && agh_runtime_check ||
            die 'AdGuard Home 程序已替换，重启或进程身份检查失败'
    elif [[ $(agh_update_state) != inactive ]]; then
        die 'AdGuard Home 停止状态已变化，请核对服务'
    fi
}
ri_bark_revision() {
    local state revision
    bark_managed || die '未找到受管的 Bark 程序、服务和账号，取消重装'
    state=$(systemctl show -p ActiveState --value "$BARK_SERVICE") || return 1
    [[ $state == active || $state == inactive ]] || die 'Bark 服务状态异常，请先核对服务'
    if [[ $state == active ]]; then
        bark_listener || die 'Bark 端口或监听进程异常，取消重装'
    else
        local listeners
        listeners=$(ss -H -lnt 'sport = :8111') || return 1
        [[ -z $listeners ]] || die '本机 8111 端口已被其他程序使用，取消重装'
    fi
    bark_data_layout guard || die 'Bark 注册数据目录异常，取消重装'
    revision=$(bark_revision) || die '无法核对 Bark 服务和程序，取消重装'
    [[ -n $revision ]] || die '未读到 Bark 状态，取消重装'
    printf '%s %s' "$state" "$revision"
}
# 组合操作已在外层调用 lock_edit。校验实际持有的管理锁和编辑版本，不再抢锁。
ri_check_edit_lock() {
    local fd=/proc/$BASHPID current
    if [[ ! $fd/fd/9 -ef /run/lock/xray-manager.lock ]] ||
        ! grep -Eq '^lock:[[:space:]]+[0-9]+:[[:space:]]+FLOCK[[:space:]]+ADVISORY[[:space:]]+WRITE[[:space:]]' "$fd/fdinfo/9"; then
        die '重装前必须持有管理操作锁'
    fi
    current=$(config_revision) || die '重装前无法核对配置版本'
    [[ -n ${EDIT_REVISION:-} && $EDIT_REVISION == "$current" ]] || die '重装前配置已变化，请重新确认'
}
# require_v2 在重装子进程中读回了原参数。用锁内保留的候选端口核对一起发布的程序和配置。
ri_check_combined() (
    local dir=$1 main=$NG_MAIN bark=keep binary=''
    local P_VIS=${ri_ports[0]} P_REAL=${ri_ports[1]} P_TLS=${ri_ports[2]}
    install_candidate_check prepared "$setup"
    [[ -n ${STAGE:-} ]] || return 0
    if ((core)); then
        xray_check "$dir/xray" "$STAGE/probe" || die '新版 Xray 未通过候选配置检查，未覆盖程序'
    fi
    if [[ -s $CERT_DIR/fullchain.crt && -s $CERT_DIR/private.key ]]; then
        if ((web)); then binary=$dir/pkg/usr/sbin/nginx; fi
        if [[ -f $STAGE/nginx.conf ]]; then main=$STAGE/nginx.conf; fi
        if [[ -f $STAGE/bark.conf ]]; then bark=$STAGE/bark.conf; fi
        nginx_preflight "$STAGE/site.conf" "$main" "$bark" "$binary"
    fi
)

# 程序和配置都由同一个 Xray 进程加载。仅在对应文件即将变更时登记，保留同进程的 Geo 标志。
ri_track_xray() {
    local restart=1 before_id='' before_pid='' pending_error=''
    batch_xray_pending 1
    [[ -z $pending_error ]] || die "$pending_error，未写入 Xray ${1}"
}
ri_publish_core() {
    local dir=$1 marker=$STATE_DIR/xray.pending-update saved=$1/before.pending
    local restart=0 before_id='' before_pid='' pending_error='' pending_retry=0 tracked=0
    rm -f -- "$WORK/xray.pending-update"
    if ((running)) && ! cmp -s "$dir/xray" "$XRAY"; then
        if [[ -f $marker && ! -L $marker ]]; then cp -- "$marker" "$saved" || die '无法保留已有待应用记录'; fi
        ri_track_xray 程序
        tracked=1
    elif ((running && !defer_xray)) && [[ -e $marker || -L $marker ]]; then
        # 同版单独覆盖时只补应用当前进程尚未加载的文件。显式重装与定时任务开关无关。
        local DAILY_XRAY=true DAILY_GEO=true
        batch_xray_pending
        [[ -z $pending_error ]] || die "$pending_error，未覆盖程序"
        if ((pending_retry)); then cp -- "$marker" "$WORK/xray.pending-update"; fi
    fi
    if ! xm_install "$dir/xray" "$XRAY" 0755; then
        if ((tracked)); then
            if [[ -f $saved ]]; then xm_install "$saved" "$marker" 0600 || die 'Xray 覆盖失败，原待应用记录恢复失败'
            else rm -f -- "$marker"; fi
        fi
        die 'Xray 程序替换失败'
    fi
    cmp -s "$dir/xray" "$XRAY" || die "Xray 覆盖后校验失败"
}
ri_core_applied() {
    local marker=$STATE_DIR/xray.pending-update before_id before_pid kind
    [[ -f $WORK/xray.pending-update ]] || return 0
    [[ ! -L $marker ]] && cmp -s "$WORK/xray.pending-update" "$marker" &&
        read -r before_id before_pid kind <"$marker" || die 'Xray 待应用记录已变化，请核对'
    xm_process_changed || die 'Xray 进程尚未切换，已保留待应用记录'
    rm -f -- "$marker" || die 'Xray 已重启，待应用记录清理失败'
}
# 1 → 6 成功重启后，只移除已由新进程接手的同次程序/Geo 更新标记。
ri_clear_confirmed_update() {
    local marker=$STATE_DIR/xray.pending-update before_id before_pid kind extra
    [[ -f $marker && ! -L $marker ]] || return 0
    if read -r before_id before_pid kind extra <"$marker" &&
        [[ $before_id =~ ^[0-9a-f]{32}$ && $before_pid =~ ^[1-9][0-9]*$ && $kind =~ ^(core|geo|both)$ && -z $extra ]]; then
        xm_process_changed || die 'Xray 进程尚未切换，已保留待应用记录'
        rm -f -- "$marker" || die 'Xray 已重启，待应用记录清理失败'
    fi
}
reinstall_flow() (
    local preview=0 ri_locked=0 defer_xray=0
    case ${1:-} in
        --preview) preview=1; shift ;;
        --locked) ri_locked=1; shift ;;
        --locked-defer-xray) ri_locked=1 defer_xray=1; shift ;;
    esac
    [[ $# == 5 && $* =~ ^[01](\ [01]){4}$ ]] || die '重装选项无效'
    local core=$1 web=$2 with_acme=$3 with_agh=$4 with_bark=$5
    local confirm='' nginx_version='' running=0 dir cmd apt_dir='' agh_rev='' bark_rev='' agh_domain=''
    local -a deps=(sha256sum flock) reinstall_selected=()
    if ((ri_locked)); then ri_check_edit_lock || return 1; fi
    if ((!core && !web && !with_acme && !with_agh && !with_bark)); then return 0; fi
    if ((core || web || with_acme)); then
        if ((!ri_locked)); then begin_edit || return 1; fi
        if ((core)); then require_v2; else require_v2 site; fi
        deps+=(jq)
    fi
    if ((core)); then reinstall_selected+=(Xray); fi
    if ((web)); then reinstall_selected+=(Nginx); fi
    if ((with_acme)); then reinstall_selected+=(acme.sh); fi
    if ((with_agh)); then reinstall_selected+=('AdGuard Home'); deps+=(realpath curl tar sort jq runuser); fi
    if ((with_bark)); then reinstall_selected+=(Bark); deps+=(curl jq ss systemctl python3 getent runuser); fi
    if ((!ri_locked)); then
        ui_row '已选组件' "${reinstall_selected[*]}"
        if ((!preview)); then log '重装保留配置、应用数据、证书和计划任务。'; fi
    fi
    if (( core )); then deps+=(curl unzip sort ss); fi
    if (( web )); then deps+=(apt-get apt-cache dpkg dpkg-query dpkg-deb ss realpath install); fi
    if (( with_acme )); then deps+=(curl tar sh sort); fi
    for cmd in "${deps[@]}"; do need "$cmd" || return 1; done
    if ((!ri_locked && (core || web || with_acme))); then
        log "目标域名 $DOMAIN。先验证候选程序，按自动备份策略保留所选组件的配置与数据。"
    fi
    if (( core )); then
        if systemctl is-active --quiet xray; then
            running=1
            if ((!ri_locked)); then log "Xray 最新稳定版，即使同版本也覆盖。仅在程序或配置变更、有更新待应用时重启，已有连接会断开。"; fi
        elif ((preview)) && [[ -n ${STAGE:-} ]] && jq -e '.xray=="start"' "$STAGE/.plan.json" >/dev/null; then
            log "Xray 最新稳定版，即使同版本也覆盖。当前未运行，配置提交时按计划启动。"
        elif ((!ri_locked)); then
            log "Xray 最新稳定版，即使同版本也覆盖。当前服务未运行，将保持停用。"
        fi
    fi
    if (( web )); then
        systemctl is-active --quiet nginx || die "Nginx 已停用。Debian 安装包可能自动启动服务，请改选其他单项或先手动启动 Nginx"
        nginx_version=$(ri_nginx_candidate) || return 1
        if ((!ri_locked)); then
            log "APT 将重装 nginx $nginx_version，保留配置。可能连带更新 nginx-common 和重启 Nginx，影响网站及关联服务。"
        fi
    fi
    if ((with_acme && !ri_locked)); then
        log "acme.sh 3.1.8 覆盖主程序，补齐缺失插件。保留账户、证书、hook 与现有计划，不重启服务。"
    fi
    if ((with_agh)); then
        agh_rev=$(ri_agh_revision) || return 1
        if [[ $agh_rev == active\ * ]]; then agh_domain=$(agh_admin_data domain) || return 1; fi
        if ((!ri_locked)); then
            if [[ $agh_rev == active* ]]; then
                log 'AdGuard Home 使用官方稳定版覆盖并重启，拒绝降级，DNS 解析会短暂中断。'
            else log 'AdGuard Home 使用官方稳定版覆盖，拒绝降级，保持服务停用。'; fi
        fi
    fi
    if ((with_bark)); then
        bark_rev=$(ri_bark_revision) || return 1
        if ((!ri_locked)); then
            if [[ $bark_rev == active* ]]; then
                log '使用最新稳定版覆盖 Bark 程序并重启服务，保留注册数据，推送会短暂中断。'
            else log '使用最新稳定版覆盖 Bark 程序，保留注册数据和停用状态。'; fi
        fi
    fi
    if ((preview)); then return 0; fi
    if ((!ri_locked)); then
        ask confirm "输入 REINSTALL 确认，回车取消"
        [[ $confirm == REINSTALL ]] || { ui_feedback '已取消，未覆盖安装。'; return 0; }
        ui_report
        if ((core)); then lock_edit; require_v2
        elif ((web || with_acme)); then lock_edit; require_v2 site
        else lock_manager; fi
    fi
    dir=$(mktemp -d "$WORK/reinstall.XXXXXXXX")
    trap '
        if [[ $apt_dir =~ ^/var/tmp/xray-reinstall-apt\.[a-zA-Z0-9]{8}$ && -d $apt_dir && -O $apt_dir &&
              ! -L $apt_dir && $(realpath -e -- "$apt_dir") == "$apt_dir" ]]; then
            rm -rf -- "$apt_dir" || log "请手动清理 APT 包缓存 $apt_dir"
        fi
        [[ $dir == "$WORK"/reinstall.???????? ]] && rm -rf -- "$dir"
    ' EXIT
    trap 'exit 1' HUP INT TERM
    if (( core )); then
        xm_core "$dir" reinstall || die "无法取得并校验 Xray 稳定版，未写入"
        xray_check "$dir/xray" "$CONF" || die "新版 Xray 未通过现有配置检查"
    fi
    if (( web )); then
        apt_dir=$(mktemp -d /var/tmp/xray-reinstall-apt.XXXXXXXX)
        ri_nginx_prepare "$dir" "$nginx_version" "$apt_dir"
    fi
    if (( with_acme )); then ri_acme_prepare "$dir"; fi
    if ((with_agh)); then
        # 复用安装包下载与 SHA-256 校验，仅把候选程序写入私有临时目录。
        [[ $(ri_agh_revision) == "$agh_rev" ]] || die 'AdGuard Home 已变化，请重新确认'
        (AGH_BIN=$dir/AdGuardHome WORK=$dir agh_fetch) || return 1
        local installed_agh candidate_agh
        installed_agh=$(ri_agh_version "$AGH_BIN") || return 1
        candidate_agh=$(ri_agh_version "$dir/AdGuardHome") || return 1
        [[ $(printf '%s\n' "$installed_agh" "$candidate_agh" | sort -V | tail -1) == "$candidate_agh" ]] ||
            die 'AdGuard Home 官方候选版本低于本机版本，拒绝降级'
        run_checked 'AdGuard Home 候选配置校验' agh_check_as_user "$dir/AdGuardHome" "$AGH_CONF" || return 1
    fi
    if ((with_bark)); then
        [[ $(ri_bark_revision) == "$bark_rev" ]] || die 'Bark 已变化，请重新确认'
        bark_fetch "$dir/bark-server" || die '下载或校验 Bark 失败，未覆盖原程序'
    fi
    if (( core )); then
        if systemctl is-active --quiet xray; then
            (( running )) || die "Xray 状态发生变化，请重新确认计划"
        else
            (( ! running )) || die "Xray 已停止，请重新确认计划"
        fi
    fi
    if ((ri_locked)) && [[ -n ${ri_ports[0]:-} ]]; then ri_check_combined "$dir"; fi
    local -a cb_parts=()
    if ((core)); then cb_parts+=(xray); fi
    if ((web)); then cb_parts+=(nginx); fi
    if ((with_acme)); then cb_parts+=(acme); fi
    if ((with_agh)); then cb_parts+=(agh); fi
    if ((with_bark)); then cb_parts+=(bark); fi
    cb_before install "${cb_parts[@]}" || die '覆盖前备份失败，未替换程序'
    local CB_SKIP=1
    if (( web )); then ri_nginx_install "$apt_dir" "$nginx_version"; fi
    if (( core )); then
        ri_publish_core "$dir"
        if (( running )); then
            if ((!defer_xray)) && [[ -f $WORK/xray.pending-update ]]; then
                systemctl try-restart xray
                sleep 3
            fi
            systemctl is-active --quiet xray || die "Xray 未运行，请检查 journalctl -u xray"
            if ((!defer_xray)); then ri_core_applied; fi
        fi
        log "Xray 程序覆盖完成"
    fi
    if (( with_acme )); then ri_acme_install "$dir"; fi
    if ((with_agh)); then
        agh_publish_candidate "$dir/AdGuardHome" "$agh_rev" || return 1
        if [[ $agh_rev == active\ * ]]; then DOMAIN=$agh_domain agh_wait || return 1; fi
        log 'AdGuard Home 程序覆盖完成'
    fi
    if ((with_bark)); then
        [[ $(ri_bark_revision) == "$bark_rev" ]] || die 'Bark 在准备期间发生变化，停止后续重装'
        bark_reinstall "$dir/bark-server"
    fi
    if (( core || web )) && systemctl is-active --quiet xray && systemctl is-active --quiet nginx; then
        health || die "请手动核对服务及监听端口"
    fi
    if ((core && running && defer_xray)); then
        log '所选组件重装完成，Xray 将在随后提交配置时重启生效。'
    else log '所选组件重装完成，继续使用原有配置。'; fi
)
