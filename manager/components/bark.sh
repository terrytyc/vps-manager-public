BARK_SERVICE="bark-server"
BARK_USER="bark-server"
BARK_BIN=/usr/local/bin/bark-server
BARK_UNIT=/etc/systemd/system/bark-server.service
BARK_DATA=/var/lib/bark-server
BARK_FETCH_FILE=''
BARK_FETCH_SHA=''
BARK_FETCH_TAG=''

bark_render_unit() {
    cat <<EOF
@@file templates/bark_render_unit.conf
EOF
}
bark_user_ok() {
    local uid gid
    uid=$(id -u "$BARK_USER" 2>/dev/null) && gid=$(id -g "$BARK_USER") || return 1
    [[ $uid -gt 0 && $uid -lt 1000 && $gid -gt 0 && $gid -lt 1000 &&
       $(id -gn "$BARK_USER") == "$BARK_USER" && $(id -G "$BARK_USER") == "$gid" &&
       $(getent passwd "$BARK_USER" | cut -d: -f6,7) == /nonexistent:/usr/sbin/nologin ]]
}
bark_ensure_user() {
    if ! getent passwd "$BARK_USER" >/dev/null; then
        if ! getent group "$BARK_USER" >/dev/null; then groupadd --system "$BARK_USER" || return 1; fi
        getent group "$BARK_USER" | awk -F: '$3>0 && $3<1000 && $4=="" {ok=1} END{exit !ok}' || return 1
        useradd --system --no-create-home --gid "$BARK_USER" --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$BARK_USER" || return 1
    fi
    bark_user_ok || { log 'Bark 系统账号或主组用途不明，未接管'; return 1; }
}
bark_exists() {
    [[ -e $BARK_BIN || -L $BARK_BIN || -e $BARK_UNIT || -L $BARK_UNIT ||
       -n $(systemctl show -p FragmentPath --value "$BARK_SERVICE" 2>/dev/null) ]]
}
# 清单丢失或未同步时，仍在使用的反代站点本身就要求有后端。
bark_backend_required() {
    [[ -e $BARK_SITE || -L $BARK_SITE ]] || jq -e '.bark==true' "$STATE_DIR/stack.json" >/dev/null 2>&1
}
bark_running() { systemctl is-active --quiet "$BARK_SERVICE"; }
# 仅记录从菜单主动停止的服务。重启主机后旧记录自动失效，不随组件备份迁移。
service_pause_record() {
    local file=$STATE_DIR/$1.stopped
    if [[ $2 == stop ]]; then
        [[ -d $STATE_DIR && ! -L $STATE_DIR ]] || return 1
        cat /proc/sys/kernel/random/boot_id >"$WORK/stopped" && [[ -s $WORK/stopped ]] &&
            xm_install "$WORK/stopped" "$file" 0600 || die '服务已停止，未能保存临时停止状态，请核对巡检结果。'
    elif [[ -e $file || -L $file ]]; then
        rm -f -- "$file" || die '无法清除临时停止状态。'
    fi
}
service_paused() {
    local file=$STATE_DIR/$1.stopped state boot
    [[ -f $file && ! -L $file && -s $file ]] || return 1
    IFS= read -r boot </proc/sys/kernel/random/boot_id || return 1
    [[ -n $boot && $(<"$file") == "$boot" ]] || return 1
    state=$(systemctl is-active "$1" 2>/dev/null) || :
    [[ $state == inactive ]] || return 1
    case $1 in
        AdGuardHome) [[ -x $AGH_BIN && -s $AGH_CONF ]] && (agh_guard_unit) >/dev/null 2>&1 ;;
        "$BARK_SERVICE") bark_managed ;;
        *) return 1 ;;
    esac
}
bark_configured() {
    [[ -f $BARK_UNIT && ! -L $BARK_UNIT && $(realpath -e "$BARK_UNIT") == "$BARK_UNIT" &&
       $(stat -c '%u:%g:%a:%h' "$BARK_UNIT") == 0:0:644:1 ]] &&
        cmp -s "$BARK_UNIT" <(bark_render_unit) &&
        [[ $(systemctl show -p FragmentPath --value "$BARK_SERVICE") == "$BARK_UNIT" &&
           -z $(systemctl show -p DropInPaths --value "$BARK_SERVICE") &&
           $(systemctl show -p NeedDaemonReload --value "$BARK_SERVICE") == no ]]
}
bark_managed() {
    [[ -f $BARK_BIN && ! -L $BARK_BIN && $(realpath -e "$BARK_BIN") == "$BARK_BIN" &&
       $(stat -c '%u:%g:%a:%h' "$BARK_BIN") == 0:0:755:1 &&
       -d $BARK_DATA && ! -L $BARK_DATA && $(realpath -e "$BARK_DATA") == "$BARK_DATA" ]] &&
        bark_configured && bark_user_ok
}
bark_guard_install() {
    local p fragment overrides
    for p in "$BARK_BIN" "$BARK_UNIT" "$BARK_DATA"; do
        [[ ! -L $p && $(realpath -m "$p") == "$p" ]] || return 1
    done
    if bark_exists; then bark_managed; return; fi
    fragment=$(systemctl show -p FragmentPath --value "$BARK_SERVICE" 2>/dev/null) || return 1
    overrides=$(systemctl show -p DropInPaths --value "$BARK_SERVICE" 2>/dev/null) || return 1
    [[ -z $fragment && -z $overrides && ! -e $BARK_UNIT.d && ! -L $BARK_UNIT.d ]] && ! bark_running
}
bark_revision() {
    bark_managed || return 1
    {
        sha256sum "$BARK_BIN" "$BARK_UNIT" || return 1
        stat -c '%d:%i:%u:%g:%a' "$BARK_DATA" || return 1
        systemctl show -p MainPID -p ActiveState -p UnitFileState "$BARK_SERVICE"
    } | sha256sum | cut -d' ' -f1
}
# 仅 create 可校正目录和 bark.db 权限，不跟随软链接或挂载。
bark_data_layout() {
    local mode=$1
    [[ $BARK_DATA == /var/lib/bark-server && ! -L $BARK_DATA &&
       $(realpath -m "$BARK_DATA") == "$BARK_DATA" ]] || return 1
    if [[ $mode == create && ! -e $BARK_DATA ]]; then
        install -d -m 0700 -o "$BARK_USER" -g "$BARK_USER" "$BARK_DATA" || return 1
    fi
    python3 -I - "$BARK_DATA" "$mode" "$BARK_USER" <<'PY'
@@file tools/bark_data_layout.py
PY
}
bark_binary_version() {
    local tag
    tag=$(timeout 8 "$1" --version 2>&1 | awk '$1=="bark-server" && $2=="version" {print $3}') || return $?
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s\n' "$tag"
}
bark_version() {
    [[ -f $BARK_BIN && ! -L $BARK_BIN && $(stat -c '%u:%g:%a:%h' "$BARK_BIN") == 0:0:755:1 ]] &&
        bark_binary_version "$BARK_BIN"
}
bark_release() {
    local arch asset
    case $(uname -m) in
        x86_64|amd64) arch=amd64 ;;
        arm64|aarch64) arch=armv8 ;;
        armv7l) arch=armv7 ;;
        i?86) arch=386 ;;
        *) log 'Bark 不支持当前系统架构'; return 1 ;;
    esac
    asset=bark-server_linux_$arch
    curl -qfsSL --proto '=https' --retry 2 --connect-timeout 10 --max-time 45 \
        https://api.github.com/repos/Finb/bark-server/releases/latest |
        jq -er --arg asset "$asset" '
            select(.draft==false and .prerelease==false) | .tag_name as $v |
            select($v|test("^v[0-9]+[.][0-9]+[.][0-9]+$")) |
            [.assets[] | select(.name==$asset)] | select(length==1) | .[0] |
            select(.digest|test("^sha256:[0-9a-f]{64}$")) |
            select((.browser_download_url|ascii_downcase)==
                ("https://github.com/finb/bark-server/releases/download/"+$v+"/"+$asset)) |
            [$v,.digest[7:],.browser_download_url]|@tsv'
}
bark_fetch() {
    local dest=$1 release=${2:-} tag hash url actual rc=0
    BARK_FETCH_FILE='' BARK_FETCH_SHA='' BARK_FETCH_TAG=''
    [[ $dest == "$WORK/"* && ! -e $dest && ! -L $dest && $(realpath -m "$dest") == "$dest" ]] || return 1
    if [[ -z $release ]]; then release=$(bark_release) || return 1; fi
    IFS=$'\t' read -r tag hash url <<<"$release"
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && $hash =~ ^[a-f0-9]{64}$ &&
       ${url,,} == "https://github.com/finb/bark-server/releases/download/$tag/bark-server_linux_"* ]] || return 1
    curl -qfsSL --proto '=https' --retry 2 --connect-timeout 12 --max-time 180 -o "$dest" "$url" || return 1
    [[ $(sha256sum "$dest" | cut -d' ' -f1) == "$hash" ]] || { log 'Bark 官方文件摘要不匹配'; return 1; }
    chmod 0700 "$dest" || return 1
    actual=$(bark_binary_version "$dest") || rc=$?
    case $rc in
        0) ;;
        132) log 'Bark 版本检查触发非法指令，请检查 CPU 指令集与程序架构'; return 1 ;;
        124) log 'Bark 版本检查超时'; return 1 ;;
        *) log "无法运行 Bark 或识别其版本（退出码 $rc）"; return 1 ;;
    esac
    [[ $actual == "$tag" ]] || { log 'Bark 程序与发布版本不匹配'; return 1; }
    BARK_FETCH_FILE=$dest BARK_FETCH_SHA=$hash BARK_FETCH_TAG=$tag
}
bark_listener() {
    local pid listeners exe group uid
    pid=$(systemctl show -p MainPID --value "$BARK_SERVICE") || return 1
    [[ $pid =~ ^[1-9][0-9]+$ && $(stat -c %U "/proc/$pid") == "$BARK_USER" ]] || return 1
    if exe=$(readlink "/proc/$pid/exe"); then
        [[ $exe == "$BARK_BIN" ]] || return 1
        listeners=$(ss -H -lntp 'sport = :8111') || return 1
        awk -v pid="$pid" 'NR==1 && $4=="127.0.0.1:8111" && index($0,"pid="pid","){ok=1}
            END{exit !(NR==1 && ok)}' <<<"$listeners"
        return
    fi
    # 安全防护没有跨用户读取 exe 和 fd 的权限。只为通知核对单进程受管服务及套接字所属组。
    [[ ${1:-} == notify && $(<"/proc/$pid/comm") == "${BARK_BIN##*/}" ]] || return 1
    group=$(systemctl show -p ControlGroup --value "$BARK_SERVICE") || return 1
    [[ $group == "/system.slice/$BARK_SERVICE.service" && $(<"/sys/fs/cgroup$group/cgroup.procs") == "$pid" ]] || return 1
    uid=$(id -u "$BARK_USER") || return 1
    listeners=$(ss -H -lnte --cgroup 'sport = :8111') || return 1
    awk -v uid="uid:$uid" -v group="cgroup:$group" '
        NR==1 && $4=="127.0.0.1:8111" {
            for (i=6; i<=NF; i++) { if ($i==uid) user=1; if ($i==group) service=1 }
        }
        END{exit !(NR==1 && user && service)}' <<<"$listeners"
}
bark_health() {
    local tag limit=${2:-3}
    if (($#)); then
        # 概览和详情已确认 active 并读取版本，按同一版本核对运行中的后端。
        tag=$1
        [[ -n $tag ]] && bark_listener || return 1
    else
        bark_running && bark_listener || return 1
        tag=$(bark_version) || return 1
    fi
    curl -qfsS --noproxy '*' --connect-timeout 1 --max-time "$limit" http://127.0.0.1:8111/ping 2>/dev/null |
        jq -e '.code==200 and .message=="pong"' >/dev/null 2>&1 || return 1
    curl -qfsS --noproxy '*' --connect-timeout 1 --max-time "$limit" http://127.0.0.1:8111/info 2>/dev/null |
        jq -e --arg tag "$tag" '.version==$tag' >/dev/null 2>&1
}
bark_wait() {
    local i
    for ((i=0;i<24;i++)); do
        if bark_health; then return 0; fi
        sleep .5
    done
    log "Bark 监听或版本检查失败，请查看 journalctl -u $BARK_SERVICE"
    return 1
}
bark_layout_check() {
    if ! bark_managed; then echo 'Bark 程序、系统账号或 systemd 配置不符合模板'; return 1; fi
    if ! bark_data_layout check; then echo 'Bark 数据目录或数据库权限不符合模板'; return 1; fi
    if ! service_autostart_enabled "$BARK_SERVICE"; then echo 'Bark 未设置开机启动'; return 1; fi
    if [[ ${1:-} != paused ]] && ! bark_health; then echo 'Bark 未运行或本机监听、版本不符合模板'; return 1; fi
}
bark_backend_check() {
    if ! bark_managed || ! bark_health; then die "Bark 服务、版本或 127.0.0.1:8111 检查失败"; fi
}
bark_diagnose() {
    [[ -n ${DOMAIN:-} ]] || die "请先加载站点域名"
    if [[ ${1:-} != paused ]]; then bark_backend_check; fi
    managed_bark || die "Bark 反代站点不受管"
    systemctl is-active --quiet nginx || die "Nginx 未运行"
    check_bark_listener
    if [[ ${1:-} == paused ]]; then return 0; fi
    curl -qfsS --noproxy '*' --connect-timeout 2 --max-time 5 --resolve "$DOMAIN:65432:127.0.0.1" \
        "https://$DOMAIN:65432/ping" | jq -e '.code==200 and .message=="pong"' >/dev/null ||
        die "Bark HTTPS /ping 检查失败，请核对 Nginx 反代和站点证书"
}
bark_backend_state() {
    local state
    if ! bark_exists; then
        if bark_backend_required; then echo missing; else echo absent; fi
    elif ! bark_managed 2>/dev/null; then echo unmanaged
    else
        state=$(systemctl is-active "$BARK_SERVICE" 2>/dev/null) || :
        if [[ $state == inactive ]] && service_paused "$BARK_SERVICE"; then echo paused
        else echo "${state:-unknown}"; fi
    fi
}
bark_status() {
    local enabled=关闭 tag state
    state=$(bark_backend_state)
    case $state in
        missing) ui_row Bark '后端缺失' '请核对反代站点和组件清单'; return 0 ;;
        absent) ui_row Bark '未安装'; return 0 ;;
        unmanaged) ui_row Bark '同名程序或服务不受管'; return 0 ;;
    esac
    tag=$(bark_version) || tag=''
    if service_autostart_enabled "$BARK_SERVICE"; then enabled=开启; fi
    if [[ $state == paused ]]; then ui_row Bark '临时停止' "${tag:-未知}"
    else ui_row Bark "$(service_badge "$BARK_SERVICE" "$state")" "${tag:-未知}"; fi
    ui_row 开机启动 "$enabled"
    ui_row 服务单元 "$BARK_UNIT"
    ui_row 程序 "$BARK_BIN"
    ui_row 数据目录 "$BARK_DATA"
    if [[ $state == paused ]]; then ui_row 健康检查 '已跳过'
    elif [[ $state == active ]] && bark_health "$tag"; then ui_row 健康检查 '正常' '127.0.0.1:8111'
    else ui_row 健康检查 '未通过'; fi
}
bark_apply() (
    set -Eeuo pipefail
    local mode=$1 src=${2:-} active=0 present=0 latest='' release='' old='' listener='' dir
    bark_guard_install || die '存在同名程序、非受管服务或异常路径，未接管 Bark'
    if bark_exists; then
        present=1
        if bark_running; then active=1; fi
    elif [[ $mode == reinstall || $mode == update ]]; then
        die '请先安装 Bark'
    fi
    if ((active)); then
        bark_listener || die '运行中 Bark 的进程或监听与受管配置不符'
    else
        listener=$(ss -H -lntp 'sport = :8111') || die '无法检查 Bark 监听端口'
        [[ -z $listener ]] || die '本机 8111 端口已被其他程序使用'
    fi
    dir=$(mktemp -d "$WORK/bark.XXXXXXXX") || return 1
    if [[ $mode == update ]]; then
        if ((!active)) && [[ $(systemctl is-active "$BARK_SERVICE" 2>/dev/null || :) != inactive ]]; then
            die 'Bark 服务状态异常，请先检查服务。'
        fi
        old=$(bark_version) || die '无法读取 Bark 当前版本'
        release=$(bark_release) || die '无法获取 Bark 正式版信息'
        latest=${release%%$'\t'*}
        if [[ $latest == "$old" || $(printf '%s\n' "$old" "$latest" | sort -V | tail -1) != "$latest" ]]; then
            if [[ -z ${batch_origin:-} ]]; then log "Bark $old，无需更新"; fi
            return 0
        fi
    fi
    if ((!present)) || [[ $mode == update || $mode == reinstall ]]; then
        if [[ -z $src ]]; then
            src=$dir/bark-server
            bark_fetch "$src" "$release" || die 'Bark 下载或校验失败，未覆盖原程序'
        fi
        [[ $src == "$BARK_FETCH_FILE" && -f $src && ! -L $src &&
           $(sha256sum "$src" | cut -d' ' -f1) == "$BARK_FETCH_SHA" ]] ||
            die 'Bark 候选文件未校验或文件已变化'
    elif [[ -n $src ]]; then
        die '已有 Bark 服务，更新或覆盖请选对应操作'
    fi
    bark_guard_install || die 'Bark 安装状态已变化'
    if ((present)); then bark_managed || die 'Bark 已被替换'
    elif bark_exists; then die '检测到新安装的 Bark'; fi
    if [[ $mode == update ]]; then
        cb_before update bark || die 'Bark 更新前备份失败，未覆盖程序'
    elif [[ $mode == repair ]]; then
        cb_before install bark || die 'Bark 修复前备份失败'
    fi
    bark_ensure_user || die 'Bark 账号准备失败'
    bark_data_layout create || die 'Bark 数据目录权限、文件或挂载异常'
    if [[ -n $src ]]; then
        if [[ ! -d ${BARK_BIN%/*} ]]; then install -d -m 0755 "${BARK_BIN%/*}" || return 1; fi
        xm_install "$src" "$BARK_BIN" 0755 || die 'Bark 程序安装失败'
    fi
    if ((!present)); then
        bark_render_unit > "$dir/bark-server.service" || return 1
        xm_install "$dir/bark-server.service" "$BARK_UNIT" 0644 || die 'Bark 服务单元安装失败'
        systemctl daemon-reload || return 1
    fi
    if [[ $mode == update || $mode == reinstall ]]; then
        if ((!active)); then
            [[ $(bark_version) == "$BARK_FETCH_TAG" ]] || die 'Bark 安装后版本核对失败'
            if [[ -z ${batch_origin:-} ]]; then log "Bark $BARK_FETCH_TAG 已写入，保持停止状态"; fi
            return 0
        fi
        systemctl restart "$BARK_SERVICE" || return 1
    else
        service_enable_autostart "$BARK_SERVICE" || die '未能启用 Bark 开机启动'
        if ((!active)); then systemctl start "$BARK_SERVICE" || return 1
        elif [[ $mode == repair ]] && ! bark_health; then systemctl restart "$BARK_SERVICE" || return 1; fi
    fi
    service_pause_record "$BARK_SERVICE" start
    bark_wait || return 1
    if [[ -z ${batch_origin:-} ]]; then log "Bark $(bark_version) 已就绪，监听 127.0.0.1:8111"; fi
)
bark_install() { bark_apply install; }
bark_repair() { bark_apply repair; }
bark_reinstall() { bark_apply reinstall "$@"; }
bark_update() { bark_apply update; }
bark_start() {
    bark_managed || die 'Bark 程序或服务不受管'
    systemctl start "$BARK_SERVICE" && service_pause_record "$BARK_SERVICE" start && bark_wait || return 1
    log 'Bark 已启动，健康检查通过。'
}
bark_restart() {
    bark_managed || die 'Bark 程序或服务不受管'
    systemctl restart "$BARK_SERVICE" && service_pause_record "$BARK_SERVICE" restart && bark_wait || return 1
    log 'Bark 已重启，健康检查通过。'
}
bark_stop() {
    bark_managed || die 'Bark 程序或服务不受管'
    systemctl stop "$BARK_SERVICE" || return 1
    service_pause_record "$BARK_SERVICE" stop
    log 'Bark 已停止'
}
bark_uninstall() {
    if ! bark_exists; then log 'Bark 未安装，数据保留'; return 0; fi
    bark_managed || die 'Bark 程序或服务不受管，未卸载'
    systemctl disable --now "$BARK_SERVICE" >/dev/null 2>&1 || die '无法停用 Bark'
    if bark_running; then die 'Bark 未停止'; fi
    rm -f -- "$BARK_UNIT" "$BARK_BIN" || die 'Bark 文件移除失败'
    service_pause_record "$BARK_SERVICE" remove
    systemctl daemon-reload || return 1
    log "已卸载 Bark，保留系统账号和 $BARK_DATA 注册数据"
}
