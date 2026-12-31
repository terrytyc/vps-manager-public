# AdGuard Home 参数、订阅及手动恢复共用事务。仅编辑时才检查可选依赖。
agh_edit_begin() {
    set +x
    agh_config_safe || die 'AdGuard Home 配置文件缺失或路径异常。'
    [[ -f $AGH_BIN && -x $AGH_BIN && ! -L $AGH_BIN && -d $AGH_WORK && ! -L $AGH_WORK &&
       -s $AGH_CONF && ! -L $AGH_CONF && ! -L ${AGH_CONF%/*} ]] ||
        die '请先检查 AdGuard Home 程序和配置。'
    if ! python3 -I -c 'import yaml' >/dev/null 2>&1; then
        yesno '编辑需要 python3-yaml。现在安装该依赖？' n || { ui_feedback '已取消，未安装依赖。'; return 1; }
        (
            lock_manager
            apt_refresh || exit 1
            DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run_checked '安装 YAML 解析器' apt-get install -y --no-remove --no-install-recommends python3-yaml
        ) || die '未能安装 YAML 解析器，未修改配置。'
        python3 -I -c 'import yaml' >/dev/null 2>&1 || die 'YAML 解析器仍不可用。'
    fi
    exec 5<&0
    install -m 0600 "$AGH_CONF" "$WORK/agh-edit.origin" || die '读取原始配置失败。'
}
agh_edit_python() {
    cat <<'PY'
@@file tools/agh_edit_python.py
PY
    if declare -F agh_filter_python >/dev/null; then agh_filter_python; fi
    agh_settings_python
    cat <<'PY'
@@file tools/agh_edit_python_part2.py
PY
}
agh_edit_view() {
    python3 -I <(agh_edit_python) view "$1" "$2" "$WORK/agh-edit.origin" "$WORK/agh-edit.candidate" "$CERT_DIR"
}
agh_edit_apply() (
    set +x
    local before_tls after_tls revoke=0
    local src=$WORK/agh-edit.origin dst=$WORK/agh-edit.candidate dir=${AGH_CONF%/*} name=''
    local tmp='' active=0 stopped=0 probe='' initial_file=''
    [[ -s $src ]] || die '未读取原配置。'
    rm -f -- "$dst" "$dst.changed" "$dst.tls" "$dst.invalidate"
    python3 -I <(agh_edit_python) change "$1" "$2" "$src" "$dst" "$CERT_DIR" "$AGH_WORK" || exit 1
    if [[ ! -f $dst.changed ]]; then ui_feedback '配置未改变。'; exit 0; fi
    if [[ -f $dst.invalidate ]]; then
        initial_file=$STATE_DIR/agh-initial.txt
        if [[ -L $initial_file || -L $STATE_DIR || ( -e $initial_file && ! -f $initial_file ) ]]; then
            die '初始凭据文件路径异常，未修改配置。'
        fi
        if [[ -f $initial_file ]]; then log '提交后将移除失效的初始登录凭据文件。'; fi
    fi
    if [[ -f $dst.tls ]]; then
        name=$(<"$dst.tls")
        cert_ready "$CERT_DIR" "$name" || die '本机证书与域名、密钥或证书链不匹配。'
    fi
    before_tls=$(agh_cert_users "$src") || exit 1
    after_tls=$(agh_cert_users "$dst") || exit 1
    if systemctl is-active --quiet AdGuardHome; then active=1; fi
    if ((active)); then log '将短暂停止并启动 AdGuard Home，其他服务保持运行。'
    else log 'AdGuard Home 当前未运行，仅修改配置并保留停用状态。'; fi
    yesno '确认保存以上变更？' n <&5 || { ui_feedback '已取消。'; exit 0; }
    ui_report
    lock_manager || exit 1
    if light_installed; then light_agh_check "$dst" || exit 1; fi
    if ! agh_config_safe || ! cmp -s "$src" "$AGH_CONF"; then die '配置已被修改，请重新检查。'; fi
    agh_update_layout || die '请先执行 --repair-agh 核对服务账号和目录权限。'
    if systemctl is-active --quiet AdGuardHome; then
        ((active)) || die '服务状态已改变，请重新操作。'
        agh_guard_unit
    elif ((active)); then die '服务状态已改变，请重新操作。'; fi
    if [[ -n $name ]]; then cert_ready "$CERT_DIR" "$name" || die '证书已变化，请重新检查。'; fi
    agh_edit_cleanup() {
        if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
        if ((revoke)); then agh_release_cert_access || log '未能撤销本次证书授权，请核对。'; fi
        if ((stopped)) && ! systemctl is-active --quiet AdGuardHome; then
            systemctl start AdGuardHome || log 'AdGuard Home 启动失败，请检查服务。'
        fi
    }
    trap agh_edit_cleanup EXIT
    trap 'exit 1' HUP INT TERM
    if [[ $after_tls == @agh* ]] && ! agh_cert_access_ready; then
        if [[ $before_tls != @agh* ]]; then revoke=1; fi
        agh_ensure_cert_access || die '无法授予 AdGuard Home 证书读取权限。'
    fi
    agh_check_as_user "$AGH_BIN" "$dst" || die 'AdGuard Home 未通过候选校验，未改动当前配置。'
    cb_before edit agh || die 'AdGuard Home 备份失败，未应用。'
    cmp -s "$src" "$AGH_CONF" || die '备份期间配置已改变，请重新确认。'
    if ((active)); then
        stopped=1
        systemctl stop AdGuardHome || die '无法停止服务，未提交。'
    fi
    if ! agh_config_safe || ! cmp -s "$src" "$AGH_CONF"; then die '停止期间配置另有变化，已保留最新内容。'; fi
    tmp=$(mktemp "$dir/.agh-settings.XXXXXXXX") || exit 1
    install -m 0600 -o "$AGH_USER" -g "$AGH_GROUP" "$dst" "$tmp" || exit 1
    mv -fT "$tmp" "$AGH_CONF" || die '配置写入失败。'
    tmp=''; revoke=0
    if [[ -n $initial_file ]]; then
        rm -f -- "$initial_file" || die '配置已保存，请手动清理失效的初始登录凭据文件。'
    fi
    if ((active)); then
        systemctl start AdGuardHome || die '配置已保存但服务启动失败，请核对或手动恢复。'
        stopped=0
        probe=$(agh_admin_data domain) || exit 1
        DOMAIN="$probe" agh_wait
        if [[ -n $name ]]; then
            curl -qfsS --noproxy '*' --max-time 5 --resolve "$name:1029:127.0.0.1" \
                --cacert "$CERT_DIR/fullchain.crt" "https://$name:1029/" -o /dev/null 2>/dev/null ||
                die '已保存配置，但管理面板 HTTPS 校验失败，请检查服务或手动恢复。'
            ui_row '管理面板' "https://$name:1029/  活体检查通过"
        fi
    fi
    if [[ $before_tls == @agh* && $after_tls != @agh* ]]; then agh_release_cert_access || exit 1; fi
    log 'AdGuard Home 配置已保存。'
)
agh_settings_python() {
    agh_dns_address_python
    cat <<'PY'
@@file tools/agh_settings_python.py
PY
}
# y 始终表示开启，n 始终表示关闭。这里只提示改变当前值所需的按键。
agh_setting_prompt() {
    local field=$1 current=$2
    case "$field:$current" in
        证书来源:受管链接) ui_prompt '证书来源  已使用受管链接（回车继续）' ;;
        证书来源:自定义) ui_prompt '证书来源  自定义 → 受管链接（输入 y）' '保留' ;;
        *:开启) ui_prompt "$(ui_toggle "$field" true)（输入 n）" '保留' ;;
        *:关闭) ui_prompt "$(ui_toggle "$field" false)（输入 y）" '保留' ;;
        *) ui_prompt "$field" "$current" ;;
    esac
}
agh_settings_edit() {
    local op=$1 i current input='' payload='' opt
    local -a defaults labels
    agh_edit_begin || return 0
    agh_edit_view settings "$op" </dev/null >"$WORK/agh-defaults" || return 1
    mapfile -t defaults <"$WORK/agh-defaults"
    case $op in
        1)
            log '用空格分隔上游地址，可填 IP、IP:端口、DoH 或 DoT 地址。输入隐藏，回车保留。'
            labels=('上游 DNS' '策略 1 负载均衡 / 2 并行 / 3 最快地址') ;;
        2)
            log '用于解析加密上游的主机名，输入以空格分隔的 IP 或 IP:端口。'
            labels=('Bootstrap DNS') ;;
        3) labels=('缓存' '容量 MiB' '最小 TTL 秒' '最大 TTL 秒，0 不限' '乐观缓存') ;;
        4) labels=('查询日志' '保留时间，例如 6h、1d、7d 或 30d') ;;
        5)
            log '保留管理面板 1029、原有监听及端口。只使用本机已有证书，不申请或续签。'
            labels=('TLS 域名' 'HTTP 跳转 HTTPS' '严格 SNI' '证书来源') ;;
        *) die '无效的 DNS 设置项。' ;;
    esac
    for i in "${!labels[@]}"; do
        current=${defaults[i]}
        opt=${labels[i]}
        if [[ $op == 1 && $i == 0 ]]; then
            ui_row '当前上游' "$current"
            IFS= read -rs -p "$(ui_prompt '新上游 DNS')" input || return 0
            if [[ -t 0 ]]; then printf '\n'; fi
        else
            IFS= read -r -p "$(agh_setting_prompt "$opt" "$current")" input || return 0
        fi
        if ((i)); then payload+=$'\n'; fi
        payload+=$input
    done
    agh_edit_apply settings "$op" <<<"$payload"
}
agh_account_action() (
    set +x
    set +a
    local account_op=$1 REPLY index=0 i username='' digest=''
    local -a names
    export -n digest
    if [[ $account_op == 5 ]]; then
        digest=$(initial_agh_hash) || die '初装文件中的 AdGuard Home 密码设置无效，未修改账号。'
        if [[ -z $digest ]]; then
            ui_feedback '初装文件未提供 AdGuard Home 密码摘要。请使用 3 重置密码。'
            return 0
        fi
    fi
    agh_edit_begin || return 0
    agh_edit_view account list </dev/null >"$WORK/agh-accounts" || exit 1
    mapfile -t names <"$WORK/agh-accounts"
    if [[ $account_op == 1 ]] || ((${#names[@]}>1)); then
        for i in "${!names[@]}"; do ui_row "$((i+1))" "${names[i]}"; done
        if [[ $account_op == 1 ]]; then return 0; fi
        ui_index '选择账号编号，0 返回' "${#names[@]}"
        [[ $REPLY != 0 ]] || return 0
        [[ $REPLY =~ ^[1-9][0-9]{0,6}$ && $REPLY -le ${#names[@]} ]] || die '账号编号无效。'
        index=$((REPLY-1))
    fi
    case $account_op in
        2)
            username=${names[index]}
            ask username '新用户名'
            if [[ $username == "${names[index]}" ]]; then ui_feedback '用户名未改变。'; return 0; fi
            printf '%s\n' "$username" | agh_edit_apply account "name:$index" ;;
        3)
            if ! command -v htpasswd >/dev/null; then
                yesno '重置密码需要 apache2-utils，现在安装？' n || { ui_feedback '已取消，未修改密码。'; return 0; }
                (lock_manager && agh_require_htpasswd) || die '无法准备 AdGuard Home 口令工具。'
            fi
            # 不通过外部命令参数、环境变量或文件传递新密码。
            local INSTALL_AGH_PASSWORD='' repeated=''
            export -n INSTALL_AGH_PASSWORD repeated
            IFS= read -rs -p "$(ui_prompt "${names[index]} 的新密码，12 至 72 字节，回车取消")" INSTALL_AGH_PASSWORD || return 0
            if [[ -t 0 ]]; then printf '\n'; fi
            [[ -n $INSTALL_AGH_PASSWORD ]] || { ui_feedback '已取消，未修改密码。'; return 0; }
            agh_password_valid || die '密码应为 12 至 72 字节的单行文字。'
            IFS= read -rs -p "$(ui_prompt '再次输入新密码')" repeated || return 0
            if [[ -t 0 ]]; then printf '\n'; fi
            [[ $INSTALL_AGH_PASSWORD == "$repeated" ]] || die '两次输入的密码不一致，未修改。'
            digest=$(printf '%s\n' "$INSTALL_AGH_PASSWORD" | agh_bcrypt) ||
                die '生成密码摘要失败。'
            unset INSTALL_AGH_PASSWORD repeated
            printf '%s\n' "$digest" | agh_edit_apply account "password:$index" ;;
        5) printf '%s\n' "$digest" | agh_edit_apply account "defaults:$index" ;;
        *) die '无效的账号操作。' ;;
    esac
)
# 登录失败计数由本机进程保存。只允许重启使用受管程序、工作目录和参数的唯一实例。
agh_unlock_procroot() { printf /proc; }
agh_unlock_pid() {
    local pid proc entry name
    [[ -f $AGH_BIN && -x $AGH_BIN && ! -L $AGH_BIN && -d $AGH_WORK && ! -L $AGH_WORK &&
       -f $AGH_CONF && -s $AGH_CONF && ! -L $AGH_CONF && ! -L ${AGH_CONF%/*} ]] || return 1
    agh_guard_unit || return 1
    systemctl is-active --quiet AdGuardHome || return 1
    [[ $(systemctl show -p NeedDaemonReload --value AdGuardHome) == no ]] || return 1
    pid=$(systemctl show -p MainPID --value AdGuardHome) || return 1
    proc=$(agh_unlock_procroot) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && $proc/$pid/exe -ef $AGH_BIN && $proc/$pid/cwd -ef $AGH_WORK ]] || return 1
    [[ $(stat -c '%U:%G' "$proc/$pid") == "$AGH_USER:$AGH_GROUP" ]] || return 1
    cmp -s "$proc/$pid/cmdline" <(printf '%s\0' "$AGH_BIN" -s run -c "$AGH_CONF" -w "$AGH_WORK" --no-check-update) || return 1
    for entry in "$proc"/[0-9]*/exe; do
        [[ $entry != "$proc/$pid/exe" ]] || continue
        if [[ $entry -ef $AGH_BIN ]] ||
           { IFS= read -r name 2>/dev/null <"${entry%/*}/comm" && [[ $name == AdGuardHome ]]; }; then return 1; fi
    done
    printf '%s\n' "$pid"
}
agh_unlock() (
    set +x
    local pid next domain digest
    pid=$(agh_unlock_pid) || die '无法确认唯一运行的受管 AdGuard Home 实例，请检查服务状态与单元配置。'
    log '将重启本机 AdGuard Home，清空所有来源的临时登录失败计数和锁定。'
    log '仅处理面板内置锁定。安全防护的 IP 封禁请在 7 → 3 核对。'
    log 'DNS 解析和管理面板会短暂停顿。账号、密码及配置保持不变。'
    yesno '重启 AdGuard Home 并解除临时登录锁定？' n || { ui_feedback '已取消，未重启服务。'; exit 0; }
    ui_report
    lock_manager || exit 1
    [[ $(agh_unlock_pid) == "$pid" ]] || die '确认期间服务或实例已变化，未重启。'
    domain=$(agh_admin_data domain) || die '无法确定 DNS 检查域名，未重启。'
    digest=$(sha256sum -- "$AGH_CONF") || die '无法读取配置，未重启。'
    agh_check_as_user ||
        die 'AdGuard Home 配置校验失败，未重启。'
    [[ $(sha256sum -- "$AGH_CONF") == "$digest" && $(agh_unlock_pid) == "$pid" ]] ||
        die '校验期间配置或服务已变化，未重启。'
    systemctl try-restart AdGuardHome || die 'AdGuard Home 重启失败，请检查服务状态和日志。'
    next=$(agh_unlock_pid) || die '重启后无法确认受管实例，请检查服务状态和日志。'
    [[ $next != "$pid" ]] || die 'AdGuard Home 进程未更换，无法确认临时锁定已解除。'
    DOMAIN="$domain" agh_wait || die '已重启，但本机 DNS 解析检查失败，请检查服务日志。'
    [[ $(agh_unlock_pid) == "$next" ]] || die '健康检查期间进程再次变化，请检查服务日志。'
    log 'AdGuard Home 已重启，本机 DNS 检查通过，临时登录锁定已解除。'
    log '安全防护的 IP 封禁保持不变，可在 7 → 3 查看。'
)
agh_accounts_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page 'DNS 管理 > AdGuardHome 账号管理'
        ui_options 1 '查看登录账号' 2 '修改用户名' 3 '重置密码'
        ui_options 4 '解除临时登录锁定' 5 '从初装文件恢复 root 账号' 0 '返回上一级'
        ui_choice op
        case $op in
            1) ui_result -t 'AdGuardHome 账号管理 > 查看登录账号' agh_account_action 1 ;;
            2|3|5) ui_run agh_account_action "$op" ;;
            4) ui_run agh_unlock ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
agh_settings_ui() {
    local UI_FOCUS=''
    local op
    while :; do
        ui_page 'DNS 管理 > 参数设置'
        ui_options 1 '上游 DNS' 2 'Bootstrap DNS'
        ui_options 3 '缓存' 4 '查询日志'
        ui_options 5 '加密与证书' 0 '返回上一级'
        ui_choice op
        case $op in
            [1-5]) ui_run agh_settings_edit "$op" ;;
            0) return 0 ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
# 订阅编辑复用 AdGuard Home 配置事务。仅操作 filters 的远程条目。
agh_filter_python() {
    cat <<'PY'
@@file tools/agh_filter_python.py
PY
}
