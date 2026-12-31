# 统一新装和目录调整时使用的 systemd 单元。仅向标准输出写入模板。
agh_user_valid() {
    local uid gid
    uid=$(id -u "$AGH_USER" 2>/dev/null) && gid=$(id -g "$AGH_USER") || return 1
    [[ $uid -gt 0 && $uid -lt 1000 && $gid -gt 0 && $gid -lt 1000 &&
       $(id -gn "$AGH_USER") == "$AGH_GROUP" && $(id -G "$AGH_USER") == "$gid" &&
       $(getent passwd "$uid" | cut -d: -f1,6,7) == "$AGH_USER:/nonexistent:/usr/sbin/nologin" &&
       $(getent group "$gid" | cut -d: -f1,4) == "$AGH_GROUP:" ]]
}
agh_ensure_user() {
    agh_acl_tools || return 1
    if ! getent passwd "$AGH_USER" >/dev/null; then
        if ! getent group "$AGH_GROUP" >/dev/null; then groupadd --system "$AGH_GROUP" || return 1; fi
        getent group "$AGH_GROUP" | awk -F: '$3>0 && $3<1000 && $4=="" {ok=1} END{exit !ok}' || return 1
        useradd --system --no-create-home --gid "$AGH_GROUP" --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$AGH_USER" || return 1
    fi
    agh_user_valid || { log 'AdGuard Home 同名账号或组用途不明，未接管。'; return 1; }
}
agh_acl_tools() {
    if command -v setfacl >/dev/null && command -v getfacl >/dev/null; then return 0; fi
    log '安装部署证书只读授权工具 acl'
    apt_refresh || return 1
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run_checked '安装 acl' \
        apt-get install -y --no-remove --no-install-recommends acl || return 1
    command -v setfacl >/dev/null && command -v getfacl >/dev/null
}
agh_config_safe() {
    [[ -f $AGH_CONF && -s $AGH_CONF && ! -L $AGH_CONF && $(stat -c %h "$AGH_CONF") == 1 &&
       $(realpath -e -- "$AGH_CONF") == "$AGH_CONF" ]]
}
# 只处理服务自己的目录。先检查完整目录树，再通过文件描述符修改，拒绝链接和跨文件系统的挂载。
agh_fix_permissions() {
    agh_user_valid && agh_config_safe || return 1
    python3 -I - "$AGH_USER" "$AGH_GROUP" "${AGH_CONF%/*}" "$AGH_WORK" <<'PY' || return 1
@@file tools/agh_fix_permissions.py
PY
    local p mode
    for p in "$AGH_BIN" "$AGH_UNIT"; do
        if [[ ! -e $p && ! -L $p ]]; then continue; fi
        [[ -f $p && ! -L $p && $(realpath -e "$p") == "$p" && $(stat -c '%u:%h' "$p") == 0:1 ]] || return 1
        mode=0755; if [[ $p == "$AGH_UNIT" ]]; then mode=0644; fi
        chown root:root "$p" && chmod "$mode" "$p" || return 1
    done
}
# 候选程序与配置可能位于 root 的私有暂存目录。仅为本次校验复制一份，不开放原目录。
agh_check_as_user() (
    local bin=${1:-$AGH_BIN} conf=${2:-$AGH_CONF} dir
    agh_user_valid || exit 1
    [[ -f $bin && -x $bin && ! -L $bin && -f $conf && ! -L $conf ]] || exit 1
    if [[ $conf == "$AGH_CONF" ]]; then
        agh_config_safe && runuser -u "$AGH_USER" -- test -r "$conf" || exit 1
    fi
    dir=$(mktemp -d /var/tmp/agh-check.XXXXXXXX) || exit 1
    trap 'rm -rf -- "$dir"' EXIT
    chgrp "$AGH_GROUP" "$dir" && chmod 0710 "$dir" || exit 1
    if [[ $bin != "$AGH_BIN" ]]; then
        install -o root -g "$AGH_GROUP" -m 0750 "$bin" "$dir/AdGuardHome" || exit 1
        bin=$dir/AdGuardHome
    fi
    install -o "$AGH_USER" -g "$AGH_GROUP" -m 0600 "$conf" "$dir/check.yaml" || exit 1
    install -o "$AGH_USER" -g "$AGH_GROUP" -m 0700 -d "$dir/work" || exit 1
    cd "$dir" || exit 1
    runuser -u "$AGH_USER" -- "$bin" --check-config -c "$dir/check.yaml" -w "$dir/work" >/dev/null 2>&1
)
agh_runtime_check() {
    local pid
    agh_user_valid || return 1
    pid=$(systemctl show -p MainPID --value AdGuardHome) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef $AGH_BIN && /proc/$pid/cwd -ef $AGH_WORK &&
       $(stat -c '%U:%G' "/proc/$pid") == "$AGH_USER:$AGH_GROUP" ]] || return 1
    cmp -s "/proc/$pid/cmdline" <(printf '%s\0' "$AGH_BIN" -s run -c "$AGH_CONF" -w "$AGH_WORK" --no-check-update)
}
agh_render_unit() {
    local flag=''
    cat <<UNIT
@@file templates/agh_render_unit.service
UNIT
    if [[ ${1:-} != legacy ]]; then
        flag=' --no-check-update'
        cat <<UNIT
@@file templates/agh_render_unit_part2.service
UNIT
    fi
    cat <<UNIT
@@file templates/agh_render_unit_part3.service
UNIT
}
# 不替换同名服务、用户自定义的单元或额外的 systemd 覆盖设置。
agh_guard_unit() {
    local fragment drops file
    [[ ! -L $AGH_UNIT && $(realpath -m -- "$AGH_UNIT") == "$AGH_UNIT" ]] || die 'AdGuard Home 单元路径异常'
    for file in "$AGH_UNIT".d/*.conf; do
        if [[ -e $file || -L $file ]]; then die '检测到 AdGuard Home 自定义覆盖设置，停止操作'; fi
    done
    if [[ ! -e $AGH_UNIT && ${1:-} == install ]]; then
        if systemctl cat AdGuardHome >/dev/null 2>&1 || systemctl is-active --quiet AdGuardHome; then
            die '检测到其他 AdGuard Home 服务，停止操作'
        fi
        return 0
    fi
    if [[ ! -f $AGH_UNIT || $(stat -c '%u:%h' "$AGH_UNIT") != 0:1 ]]; then die 'AdGuard Home 服务单元缺失或归属异常'; fi
    if ! cmp -s "$AGH_UNIT" <(agh_render_unit); then
        if [[ ${1:-} != install ]] || ! cmp -s "$AGH_UNIT" <(agh_render_unit legacy); then
            die 'AdGuard Home 服务单元未受管或需要先执行 --repair-agh。'
        fi
    fi
    fragment=$(systemctl show -p FragmentPath --value AdGuardHome) || die '无法核对 AdGuard Home 服务路径'
    drops=$(systemctl show -p DropInPaths --value AdGuardHome) || die '无法核对 AdGuard Home 服务覆盖设置'
    [[ $fragment == "$AGH_UNIT" && -z $drops ]] || die '检测到其他 AdGuard Home 服务或自定义覆盖设置，停止操作'
}
# 初装时传入随机备用 DNS，自检使用固定模板。
agh_template() {
    local fallback=${1:-${PUBLIC_DNS[0]}}
    if [[ ${MODE:-full} == light ]]; then
        agh_template_base | sed -e 's/0\.0\.0\.0:3000/127.0.0.1:3000/' \
            -e '/^  bind_hosts:$/,+1s/0\.0\.0\.0/127.0.0.1/' \
            -e '/^tls:$/,/^querylog:$/ {
                s/^  enabled: true/  enabled: false/
                s/^  server_name:.*/  server_name: ""/
                s/^  port_https:.*/  port_https: 0/
                s/^  \(certificate_path\|private_key_path\):.*/  \1: ""/
            }'
    else agh_template_base; fi
}
agh_template_base() {
    cat <<YAML
@@file templates/agh_template.yaml
YAML
}
agh_stable_asset() {
    local asset=$1
    curl -qfsSL --proto '=https' --retry 2 --connect-timeout 10 --max-time 45 \
        https://api.github.com/repos/AdguardTeam/AdGuardHome/releases/latest |
        jq -er --arg file "$asset" '
            select(.draft==false and .prerelease==false) | .tag_name as $v |
            select($v|test("^v[0-9]+[.][0-9]+[.][0-9]+$")) |
            [.assets[]|select(.name==$file)] | select(length==1) | .[0] |
            select(.digest|test("^sha256:[0-9a-f]{64}$")) |
            select((.browser_download_url|ascii_downcase)==
                ("https://github.com/adguardteam/adguardhome/releases/download/"+$v+"/"+($file|ascii_downcase))) |
            [$v,.digest[7:]]|@tsv'
}
agh_fetch() {
    local arch hash pin asset metadata version observed
    case $(uname -m) in
        x86_64) arch=amd64 hash=65272303eebdbf85f12a752e3c6e779c2761aa77f98ee03f9ff20134314fec2c ;;
        aarch64|arm64) arch=arm64 hash=811d8c8a0ef66cc2950b98b0becf62d2f065b0306d2d8b5fba4f60c763ea0835 ;;
        *) die '当前架构未配置 AdGuard Home 校验值' ;;
    esac
    asset=AdGuardHome_linux_$arch.tar.gz
    pin=$hash
    metadata=$(agh_stable_asset "$asset") || die '无法获取 AdGuard Home 官方稳定版及摘要，未安装或降级'
    IFS=$'\t' read -r version hash <<<"$metadata"
    [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && $hash =~ ^[a-f0-9]{64}$ ]] || die 'AdGuard Home 版本或摘要格式异常'
    [[ $(printf '%s\n' v1.0.2 "$version" | sort -V | tail -1) == "$version" ]] || die 'AdGuard Home 稳定版过旧'
    [[ $version != v1.0.2 || $hash == "$pin" ]] || die 'AdGuard Home 官方摘要与内置记录不符'
    if [[ -n ${1:-} && $(printf '%s\n' "v$1" "$version" | sort -V | tail -1) == "v$1" ]]; then
        log "AdGuard Home v$1，无需更新"
        return 0
    fi
    curl -qfsSL --proto '=https' --retry 3 --max-time 240 -o "$WORK/agh.tgz" \
        "https://github.com/AdguardTeam/AdGuardHome/releases/download/$version/$asset" || return 1
    printf '%s  %s\n' "$hash" "$WORK/agh.tgz" | sha256sum -c - >/dev/null || die 'AdGuard Home 安装包校验失败'
    tar -xOzf "$WORK/agh.tgz" ./AdGuardHome/AdGuardHome >"$WORK/agh.bin" 2>/dev/null ||
        tar -xOzf "$WORK/agh.tgz" AdGuardHome/AdGuardHome >"$WORK/agh.bin" || return 1
    chmod 755 "$WORK/agh.bin" || return 1
    observed=$("$WORK/agh.bin" --version 2>&1) || die '无法读取 AdGuard Home 版本'
    [[ $observed =~ (v[0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) && ${BASH_REMATCH[1]} == "$version" ]] ||
        die 'AdGuard Home 版本与官方发布记录不符'
    xm_install "$WORK/agh.bin" "$AGH_BIN" 0755
}
agh_require_htpasswd() {
    if ! command -v htpasswd >/dev/null; then
        apt_refresh || return 1
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run_checked '安装口令工具' \
            apt-get install -y --no-remove --no-install-recommends apache2-utils || return 1
        command -v htpasswd >/dev/null
    fi
}
agh_password_valid() {
    local LC_ALL=C
    [[ -n ${INSTALL_AGH_PASSWORD:-} && $INSTALL_AGH_PASSWORD != *$'\n'* && $INSTALL_AGH_PASSWORD != *$'\r'* ]] &&
        ((${#INSTALL_AGH_PASSWORD}>=12 && ${#INSTALL_AGH_PASSWORD}<=72))
}
# 手工设置和随机口令只经标准输入交给 htpasswd。
agh_bcrypt() {
    local record
    record=$(htpasswd -niBC 12 admin 2>/dev/null) || return 1
    [[ $record =~ ^admin:(\$2[aby]\$12\$[./A-Za-z0-9]{53})$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}
agh_prepare_initial_account() {
    local -n hash_out=$1 generated_out=$2
    local INSTALL_AGH_PASSWORD=${INSTALL_AGH_PASSWORD:-}
    export -n INSTALL_AGH_PASSWORD
    hash_out=${INSTALL_AGH_HASH:-}
    generated_out=''
    # 单独补装时一次读取同一份初装文件。向导已选的文件、随机和手填草稿均不再读取。
    if [[ -z $hash_out && -z $INSTALL_AGH_PASSWORD && ${INITIAL_READY:-0} != 1 ]]; then
        local -a fields
        mapfile -t fields < <(initial_data agh_install "$INITIAL_FILE")
        [[ ${#fields[@]} == 3 && ${fields[2]} == end ]] || die '初装文件中的 AdGuard Home 设置无效。'
        hash_out=${fields[0]} INITIAL_AGH_DNS=${fields[1]}
        profile_dns_validate || die '初装文件中的 AdGuard Home DNS 设置无效。'
    fi
    if [[ -n $hash_out ]]; then
        [[ -z $INSTALL_AGH_PASSWORD && $hash_out =~ ^\$2[aby]\$12\$[./A-Za-z0-9]{53}$ ]] ||
            die 'AdGuard Home 密码来源冲突或摘要无效。'
        return 0
    fi
    if [[ -z $INSTALL_AGH_PASSWORD ]]; then
        generated_out=$(python3 -ISB -c 'import secrets; print(secrets.token_urlsafe(24))') ||
            die '无法生成 AdGuard Home 初始密码。'
        INSTALL_AGH_PASSWORD=$generated_out
    fi
    agh_password_valid || die 'AdGuard Home 密码应为 12 至 72 字节的单行文字。'
    agh_require_htpasswd || die '无法准备 AdGuard Home 口令工具。'
    hash_out=$(printf '%s\n' "$INSTALL_AGH_PASSWORD" | agh_bcrypt) || die '生成 AdGuard Home 密码摘要失败。'
}
agh_new_config() (
    set +x
    set +a
    local digest='' generated='' f=$STATE_DIR/agh-initial.txt tmp line
    export -n digest generated INSTALL_AGH_HASH INSTALL_AGH_PASSWORD
    validate_domain
    [[ ! -e $AGH_CONF && ! -L $AGH_CONF ]] || die 'AdGuard Home 配置已存在，未创建账号。'
    [[ ! -L $STATE_DIR && ! -L $f && ( ! -e $f || -f $f ) ]] || die '初始凭据文件路径异常，未创建账号。'
    agh_prepare_initial_account digest generated
    agh_template "$(public_dns)" | sed "s/__MANAGED_DOMAIN__/$DOMAIN/g" | while IFS= read -r line; do
        printf '%s\n' "${line/__ADMIN_HASH__/$digest}"
    done | profile_agh_render >"$WORK/agh.yml" || die '生成 AdGuard Home 配置失败。'
    # 先发布仅 root 可读的随机凭据，避免配置已生效却无法取回密码。
    if [[ -n $generated ]]; then
        tmp=$(mktemp "$STATE_DIR/.agh-initial.XXXXXXXX") || die '无法创建初始凭据文件。'
        trap 'rm -f -- "$tmp"' EXIT
        printf 'root\n%s\n' "$generated" >"$tmp" && mv -fT -- "$tmp" "$f" || die '无法保存初始凭据。'
    fi
    if ! xm_install "$WORK/agh.yml" "$AGH_CONF" 0600; then
        if [[ -n $generated && ! -e $AGH_CONF ]]; then rm -f -- "$f"; fi
        die '安装 AdGuard Home 配置失败。'
    fi
    if [[ -n $generated ]]; then
        log "初始账号和随机密码已保存至 $f，仅 root 可读。请在取回后删除该文件。"
    elif [[ -f $f ]]; then rm -f -- "$f" || die '配置已保存，请清理失效的初始凭据文件。'; fi
    log '已创建 AdGuard Home 账号 root。密码管理请选 3 → 4。'
)
# 只向本机 AdGuard Home 请求 A 记录。健康检查与菜单使用相同的应答校验。
agh_lookup() {
    local target=$1 endpoint probe=''
    if ! systemctl is-active --quiet AdGuardHome; then log 'AdGuard Home 未运行，无法检测解析。'; return 1; fi
    # 轻量探测已用 YAML 校验固定监听，内网规则名不放在命令行中。
    if [[ ${3:-} == light ]]; then endpoint='127.0.0.1 53335'; probe=$target; target=''
    elif [[ ${2:-show} == show ]] && light_installed; then
        light_agh_check || return 1
        endpoint='127.0.0.1 53335'
    else endpoint=$(agh_admin_data endpoint) || return 1; fi
    XRAY_AGH_DEADLINE_CS=${agh_until:-} python3 - "$endpoint" "$target" "${2:-show}" 3<<<"$probe" <<'PY'
@@file tools/agh_lookup.py
PY
}
agh_health() { agh_lookup "$DOMAIN" health "$@" >/dev/null; }
# Linux /proc/uptime 和 Python CLOCK_BOOTTIME 共用计时基准，系统校时不延长等待。
agh_uptime_cs() {
    local up
    read -r up _ </proc/uptime || return 1
    [[ $up =~ ^[0-9]+\.[0-9]{2}$ ]] || return 1
    printf '%d\n' "$((10#${up/./}))"
}
agh_wait_remaining() {
    local now
    [[ -n ${agh_until:-} ]] || return 0
    now=$(agh_uptime_cs) || return 1
    (( now + ${1:-0} < agh_until ))
}
agh_wait() {
    local i now agh_until
    now=$(agh_uptime_cs) || die '无法确认 DNS 探测时限。'
    # 服务启动最多十轮。所有域名、连接、收包及重试间隔共用 12 秒。
    agh_until=$((now+1200))
    # 重装、重启和编辑器可能没有载入 MODE。切换期间优先使用显式传入的候选配置。
    if [[ -n ${1:-} ]] || light_installed; then
        light_agh_probe "${1:-$STATE_DIR/settings.json}" wait || die 'AdGuard Home 解析检查未通过，请核对 DNS 配置及服务日志'
        return 0
    fi
    for ((i=0; i<10; i++)); do
        agh_wait_remaining || break
        if agh_health 2>/dev/null; then return 0; fi
        if ((i==9)) || ! agh_wait_remaining 100; then break; fi
        sleep 1
    done
    die 'AdGuard Home 解析检查未通过，请核对 DNS 配置及服务日志'
}
agh_wait_configured() {
    local DOMAIN=${1:-}
    if [[ -n ${2:-} || ${MODE:-full} == light ]]; then
        agh_wait "${2:-$STATE_DIR/settings.json}"
        return
    fi
    if [[ -z $DOMAIN ]]; then DOMAIN=$(agh_admin_data domain) || return 1; fi
    agh_wait
}
agh_install() {
    local path replace=0 active=0 tls='' repair=0
    if [[ ${1:-} == repair ]]; then
        repair=1
        [[ -f $AGH_UNIT && -x $AGH_BIN ]] && agh_config_safe || die '仅可修复已安装的 AdGuard Home，请先核对程序、单元和配置。'
    fi
    agh_guard_unit install
    for path in "$AGH_BIN" "$AGH_CONF" "$AGH_WORK" "$AGH_WORK/data" "$AGH_WORK/userfilters"; do
        [[ ! -L $path && $(realpath -m -- "$path") == "$path" ]] || die 'AdGuard Home 路径含软链接，停止操作'
    done
    if [[ -e $AGH_BIN ]]; then
        [[ -f $AGH_BIN && $(stat -c '%u:%h:%a' "$AGH_BIN") =~ ^0:1:[0-7][0145][0145]$ ]] || die 'AdGuard Home 程序归属或权限异常。'
    fi
    if [[ -e $AGH_CONF ]]; then agh_config_safe || die 'AdGuard Home 配置文件异常。'; fi
    if [[ ! -e $AGH_UNIT ]] || ! cmp -s "$AGH_UNIT" <(agh_render_unit); then replace=1; fi
    if systemctl is-active --quiet AdGuardHome; then active=1; fi
    for path in "${AGH_BIN%/*}" "${AGH_UNIT%/*}"; do
        if [[ ! -d $path ]]; then install -d -m 0755 "$path"; fi
    done
    if [[ -e $AGH_CONF && ( ! -x $AGH_BIN || $replace == 1 ) ]]; then
        cb_before install agh || die 'AdGuard Home 修复前备份失败'
    fi
    agh_ensure_user || die '准备 AdGuard Home 账号或证书权限工具失败。'
    mkdir -p "${AGH_CONF%/*}" "$AGH_WORK/data" "$AGH_WORK/userfilters" || return 1
    install -d -m 0700 "$STATE_DIR"
    if [[ ! -x $AGH_BIN ]]; then agh_fetch; fi
    if [[ ! -e $AGH_CONF ]]; then
        if ! is_light; then cert_ready || die '需先完成域名和证书配置'; fi
        agh_new_config || return 1
    fi
    if is_light || light_installed; then light_agh_check || die '请核对本机 AdGuard Home 配置。'; fi
    tls=$(agh_cert_users) || die '无法核对 AdGuard Home 证书路径。'
    if [[ $tls == @agh* ]]; then
        agh_ensure_cert_access || die 'AdGuard Home 证书授权失败。'
    elif agh_cert_access_ready 2>/dev/null; then
        agh_release_cert_access || die '撤销不再使用的 AdGuard Home 证书权限失败。'
    fi
    if ((replace)); then
        agh_guard_unit install
        agh_render_unit >"$WORK/AdGuardHome.service"
        if command -v systemd-analyze >/dev/null; then
            run_checked 'AdGuard Home 单元校验' systemd-analyze verify "$WORK/AdGuardHome.service" || return 1
        fi
    fi
    agh_fix_permissions || die 'AdGuard Home 文件权限调整失败。'
    agh_update_layout || die 'AdGuard Home 运行目录或更新权限异常。'
    agh_check_as_user || die "无法以 $AGH_USER 通过 AdGuard Home 配置校验。"
    if ((replace)); then
        xm_install "$WORK/AdGuardHome.service" "$AGH_UNIT" 0644 || return 1
    fi
    if ((replace)) || [[ $(systemctl show -p NeedDaemonReload --value AdGuardHome) == yes ]]; then
        systemctl daemon-reload || return 1
    fi
    agh_guard_unit
    service_enable_autostart AdGuardHome || die '未能启用 AdGuard Home 开机启动'
    if ((repair && !active)); then
        log "AdGuard Home 权限和单元已核对，保持停止。"
        return 0
    fi
    if ((!active)); then systemctl start AdGuardHome || return 1
    elif ((replace)) || ! agh_runtime_check; then
        log "配置校验已通过，仅重启 AdGuard Home，切换至 $AGH_USER。"
        systemctl restart AdGuardHome || return 1
    fi
    agh_runtime_check || die 'AdGuard Home 服务身份或程序核验失败。'
    service_pause_record AdGuardHome start
    agh_wait_configured || return 1
    # 首次整机部署时证书交付早于 AdGuard Home 安装，启动成功后补记。
    if [[ $tls == @agh* && -s $CERT_DIR/.acme/active ]]; then cert_stamps sync agh || return 1; fi
    log "AdGuard Home 以 $AGH_USER 运行，配置与本机解析检查通过。"
}
agh_repair() {
    local DOMAIN
    agh_config_safe || die '找不到安全的 AdGuard Home 配置。'
    DOMAIN=$(agh_admin_data domain) || die '无法读取 AdGuard Home 检查域名。'
    agh_install repair
}
agh_remove() {
    [[ -f $AGH_BIN && -x $AGH_BIN && $(realpath -e "$AGH_BIN") == "$AGH_BIN" ]] || die '没有可卸载的受管 AdGuard Home'
    agh_guard_unit
    systemctl disable --now AdGuardHome || die '停止和禁用 AdGuard Home 失败，未删除程序'
    if systemctl is-active --quiet AdGuardHome; then die 'AdGuard Home 仍在运行'; fi
    agh_guard_unit
    rm -f -- "$AGH_UNIT"
    systemctl daemon-reload
    rm -f -- "$AGH_BIN"
    agh_release_cert_access || die '已卸载 AdGuard Home，请核对证书额外读取权限。'
    service_pause_record AdGuardHome remove
    log '已卸载 AdGuard Home 程序，保留配置、数据和对应系统账号。'
}
agh_show_version() {
    local version
    if version=$(agh_display_version "$1"); then
        ui_row '版本' "$version"
    else ui_row '版本' '无法识别'; fi
}
agh_action() {
    local bin=$AGH_BIN
    case "$1" in
        update)
            local state hint='短时间内可能中断解析。' DOMAIN=${DOMAIN:-}
            [[ -x $bin && -s $AGH_CONF ]] || die '请先安装 AdGuard Home 并检查配置。'
            if ! xray_absent_for_apps; then require_v2; fi
            state=$(agh_update_state) || die 'AdGuard Home 服务状态异常，已取消更新。'
            if [[ $state == inactive ]]; then hint='服务已停止，更新后保持停止。'
            else DOMAIN=$(agh_admin_data domain) || return 1; fi
            yesno "更新 AdGuard Home？$hint" || { ui_feedback '已取消更新。'; return 0; }
            ui_report
            lock_manager; agh_guard_unit
            cb_before update agh || die 'AdGuard Home 更新前备份失败'
            run_checked '更新 AdGuard Home' agh_update_checked "$state" || return 1
            if [[ $state == active ]]; then agh_wait; else log 'AdGuard Home 保持停止。'; fi
            agh_show_version "$bin" ;;
        service-[1-3])
            local action=start verb=启动 hint='' DOMAIN=${DOMAIN:-}
            [[ -x $bin && -s $AGH_CONF ]] || die '请先安装 AdGuard Home 并检查配置。'
            if [[ $1 == service-3 ]]; then action=restart; verb=重启; hint='解析会短暂中断。'
            elif [[ $1 == service-2 ]]; then action=stop; verb=临时停止; hint='本机 DNS 和管理面板将不可用，保留开机启动设置和受管放行规则。'; fi
            if [[ $action == stop ]]; then dns_agh_preflight || { ui_feedback '已取消停止 AdGuard Home。'; return 0; }; fi
            yesno "$verb AdGuard Home？$hint" n || { ui_feedback '已取消，服务状态未改变。'; return 0; }
            ui_report
            if [[ $action != stop ]]; then DOMAIN=$(agh_admin_data domain) || return 1; fi
            lock_manager; agh_guard_unit; systemctl "$action" AdGuardHome
            service_pause_record AdGuardHome "$action"
            if [[ $action != stop ]]; then
                agh_wait
                if [[ -s $CERT_DIR/.acme/active && $(agh_cert_users) == @agh* ]]; then
                    cert_stamps sync agh || log '请通过证书诊断核对 AdGuard Home 的证书加载记录。'
                fi
            fi
            firewall_sync
            log "AdGuard Home 已$verb。" ;;
    esac
}
# YAML 未指定有效域名时，优先用分项卸载后保留的站点，再用管理参数。
# 仅提取域名，独立安装或恢复不要求 Xray 配置完整。
agh_fallback_domain() {
    local DOMAIN='' settings=$STATE_DIR/settings.json retained=0
    if xray_intentionally_absent; then
        retained=1
        DOMAIN=$(site_cert_domain 2>/dev/null) || DOMAIN=''
    fi
    if [[ -z $DOMAIN && -f $settings && ! -L $settings ]]; then
        DOMAIN=$(jq -ers 'select(length==1 and .[0].version==2) | .[0].DOMAIN | strings' "$settings" 2>/dev/null) || DOMAIN=''
        (validate_domain) 2>/dev/null || DOMAIN=''
    fi
    if [[ -z $DOMAIN && $retained == 0 ]]; then DOMAIN=$(site_cert_domain 2>/dev/null) || DOMAIN=''; fi
    printf '%s\n' "$DOMAIN"
}
# 只提取 AdGuard Home 自身写出的固定字段。未知的格式保留给程序校验，不回显原始配置。
agh_admin_data() {
    local fallback=''
    case $1 in
        domain|panel) fallback=$(agh_fallback_domain) || return 1 ;;
    esac
    # 仅供 DNS 解析测试。不能把探测用域名作为管理面板地址。
    if [[ $1 == domain && -z $fallback ]]; then fallback=example.com; fi
    python3 - "$AGH_CONF" "$1" "$fallback" <<'PY'
@@file tools/agh_admin_data.py
PY
}
