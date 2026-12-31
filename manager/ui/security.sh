# shellcheck shell=bash
# 操作页只组装命令和预览，不解释日志、不修改防火墙。
guard_snapshot() {
    guard_call status --json | jq -ce '
        select((.config.mode == "off" or .config.mode == "observe" or .config.mode == "enforce")
                and (.config.rules|type=="object") and (.bans|type=="object"))'
}
guard_mode_label() {
    case $1 in
        off) printf '关闭' ;;
        observe) printf '仅监控' ;;
        enforce) printf '自动封禁' ;;
        *) return 1 ;;
    esac
}
guard_duration() {
    local n=$1
    if ((n==0)); then printf '永久'
    elif ((n%86400==0)); then printf '%dd' "$((n/86400))"
    elif ((n%3600==0)); then printf '%dh' "$((n/3600))"
    elif ((n%60==0)); then printf '%dm' "$((n/60))"
    else printf '%ds' "$n"; fi
}
guard_summary() {
    local data=$1 state mode active temporary permanent allowed
    IFS=$'\t' read -r state mode active temporary permanent allowed < <(
        jq -r '[
            (if .running then "运行中" elif .installed then "已停止" else "未安装" end),
            .config.mode,
            ([.config.rules | to_entries[] | select(.value.enabled) |
                ({"ssh":"SSH","agh":"AdGuard Home","nginx":"Nginx","custom":"自定义"}[.key])]
                | if length>0 then join("、") else "无" end),
            ([.bans[]|select(.until!=0)]|length), ([.bans[]|select(.until==0)]|length),
            (.config.allow|length)] | @tsv' <<<"$data")
    ui_row 防护状态 "$state" "$(guard_mode_label "$mode")"
    ui_row 监控规则 "$active"
    ui_row 封禁记录 "临时 $temporary  永久 $permanent" "白名单 $allowed"
    if ! jq -e '.config.installed==.installed and (.running==(.config.mode!="off"))
            and (.table==(.config.mode=="enforce"))' <<<"$data" >/dev/null; then
        ui_warn '实际服务与配置不一致，请在 8 执行自检。'
    elif [[ $mode == observe ]]; then
        ui_row 生效范围 '仅记录事件，不拦截流量'
    fi
}

# 运行监控独立于用户操作。批量解除前核对列表，避免同时解除刚产生的封禁。
guard_revision() {
    case $2 in
        unban-all) jq -cS '[.config,.bans]' <<<"$1" ;;
        ban|unban) jq -cS --arg ip "$3" '[.config,.bans[$ip]]' <<<"$1" ;;
        *) jq -cS '.config' <<<"$1" ;;
    esac
}
# 预览时不加锁。确认后复核配置和目标动作，只备份实际持久化的系统设置。
guard_commit() {
    local expected=$1 now result have_lock=1 kind=write
    shift
    case $1 in
        off|unban|unban-all) kind=urgent; lock_manager urgent defer || have_lock=0 ;;
        *) lock_manager write defer ;;
    esac
    now=$(guard_snapshot) || return 1
    [[ $(guard_revision "$now" "$@") == "$expected" ]] ||
        die '防护策略或封禁记录已变化，请重新预览。'
    result=$(guard_call preview "$@") || return 1
    case $result in
        same) ui_feedback '防护设置无变化。'; return 0 ;;
        change) ;;
        *) die '防护操作预检失败。' ;;
    esac
    ui_report
    if declare -F overview_note_action >/dev/null; then overview_note_action "$kind"; fi
    if ((have_lock)); then guard_before "$now" "$@" || return 1
    else
        ui_warn '管理锁不可用，跳过备份，仅执行本次紧急停用或解封。'
    fi
    guard_call "$@"
}
guard_submit() {
    local data=$1 caption=$2 result
    shift 2
    if ! result=$(guard_call preview "$@"); then ui_pause; return 0; fi
    case $result in
        same) ui_feedback '防护设置无变化。'; return 0 ;;
        change) ;;
        *) ui_warn '无法预览防护操作。'; ui_pause; return 0 ;;
    esac
    ui_row 变更 "$caption"
    if [[ $1 == allow && ${2:-} == add ]]; then
        ui_warn '匹配的临时和永久封禁会解除，移出白名单后不会恢复旧封禁。'
    fi
    if [[ $1 == enable ]]; then
        ui_warn '启用后按来源 IP 拦截本机所有入站端口。'
        ui_warn 'SSH 来源和本机地址均不自动加白，请先添加可信管理地址。'
    fi
    yesno '确认应用？' n || { ui_feedback '已取消，防护设置未修改。'; return 0; }
    ui_run guard_commit "$(guard_revision "$data" "$@")" "$@"
}
guard_toggle() {
    local label=$2 current=$3 target=off
    if [[ $current == false ]]; then target=on; fi
    guard_submit "$1" "$(ui_toggle "$label" "$current")" set "$4" "$5" "$target"
}

guard_rule_ui() {
    local UI_FOCUS='' key=$1 label=$2 data op enabled limit window duration consecutive path uri choice prompt proposal last
    while :; do
        data=$(guard_snapshot) || return 1
        IFS=$'\t' read -r enabled limit window duration consecutive path uri < <(
            jq -r --arg k "$key" '.config.rules[$k] |
                [.enabled,.limit,.window,.duration,.consecutive,.path,.uri] | @tsv' <<<"$data")
        window=$(guard_duration "$window")
        duration=$(guard_duration "$duration")
        ui_page "安全防护 > 监控规则 > $label"
        case $key in
            ssh) ui_row 日志来源 'SSH 服务日志' ;;
            agh) ui_row 日志来源 'AdGuard Home 服务日志'
                 ui_row 内置保护 'ADG 自身登录限制保留' '封锁期间的 429 不重复计数' ;;
            nginx) ui_row 日志要求 '可信来源的登录请求' 'POST，401 失败，2xx 成功' ;;
            custom) ui_row 日志要求 '专用 JSON 行日志' '字段 ip、result（success / failure）' ;;
        esac
        ui_row 计数规则 '按服务和来源 IP 分开计数' '连续模式登录成功即清零'
        ui_row 封禁范围 '本机全部入站端口'
        printf '\n'
        ui_options 1 "$(ui_toggle 监控 "$enabled")" 2 "统计周期  $window" 3 "失败阈值  $limit 次" 4 "封禁时长  $duration"
        ui_options 5 "$(ui_toggle 统计方式 "$consecutive" 连续失败 累计失败)"
        if [[ $key == nginx || $key == custom ]]; then ui_options 6 "日志文件  $path"; fi
        if [[ $key == nginx ]]; then ui_options 7 "登录路径  $uri"; fi
        ui_options 0 返回上一级
        ui_choice op
        case $op in
            0) return 0 ;;
            1) guard_toggle "$data" "$label 监控" "$enabled" "$key" enabled; continue ;;
            2) choice=window; prompt='统计周期（s / m / h / d）'; last=$window ;;
            3) choice=limit; prompt='失败阈值（次）'; last=$limit ;;
            4) choice=duration; prompt='封禁时长（s / m / h / d 或永久）'; last=$duration ;;
            5) proposal=off
               if [[ $consecutive == false ]]; then proposal=on; fi
               guard_submit "$data" "$(ui_toggle 统计方式 "$consecutive" 连续失败 累计失败)" set "$key" consecutive "$proposal"
               continue ;;
            6) [[ $key == nginx || $key == custom ]] || continue
               choice=path; prompt='日志文件（/var/log/ 下）'; last=$path ;;
            7) [[ $key == nginx ]] || continue
               choice=uri; prompt='登录接口路径'; last=$uri ;;
            *) ui_warn '无效选项'; continue ;;
        esac
        proposal=$last
        ask proposal "$prompt"
        if [[ $proposal == "$last" ]]; then ui_feedback '规则无变化。'; continue; fi
        if [[ $choice == duration ]]; then
            case $proposal in 永久|permanent|0) proposal=forever ;; esac
        fi
        guard_submit "$data" "$label  $last → ${proposal/#forever/永久}" set "$key" "$choice" "$proposal"
    done
}

guard_rules_ui() {
    local UI_FOCUS='' op data i
    local -a labels=('' SSH 'AdGuard Home' Nginx 自定义) keys=('' ssh agh nginx custom) states
    while :; do
        data=$(guard_snapshot) || return 1
        mapfile -t states < <(jq -r '.config.rules | (.ssh,.agh,.nginx,.custom) |
            if .enabled then "开启" else "关闭" end' <<<"$data")
        ui_page '安全防护 > 监控服务与规则'
        for i in 1 2 3 4; do ui_options "$i" "${labels[i]}  ${states[i-1]}"; done
        ui_options 0 返回上一级
        ui_choice op
        case $op in
            0) return 0 ;;
            [1-4]) guard_rule_ui "${keys[op]}" "${labels[op]}" ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

guard_notifications_ui() {
    local UI_FOCUS='' op data login ban dedup interval proposal
    while :; do
        data=$(guard_snapshot) || return 1
        read -r login ban dedup interval < <(
            jq -r '.config.notify | [.login,.ban,.dedup,.interval] | @tsv' <<<"$data")
        interval=$(guard_duration "$interval")
        ui_page '安全防护 > Bark 通知'
        ui_row 通知设备 '与维护任务共用 Bark 令牌'
        if [[ $login == true || $ban == true ]]; then
            if service_paused "$BARK_SERVICE"; then ui_warn 'Bark 已临时停止，安全通知暂停投递。'
            elif ! bark_exists; then
                if bark_backend_required; then ui_warn 'Bark 后端缺失，安全通知无法投递。'
                else ui_warn 'Bark 未安装，安全通知无法投递。'; fi
            elif ! bark_managed || ! bark_running; then ui_warn 'Bark 后端不可用，安全通知无法投递。'
            elif ! (local bn_enabled bn_custom bn_token bn_use_default; notify_read && notify_valid "$bn_token"); then
                ui_warn 'Bark 令牌不可用，请在系统维护中核对通知设置。'
            fi
        fi
        ui_row 去重规则 '同一 IP 跨服务去重，从首次登录通知开始计时。'
        ui_row 适用范围 '只影响登录成功通知，不影响事件记录和封禁。'
        ui_options 1 "$(ui_toggle 登录成功通知 "$login")" 2 "$(ui_toggle 封禁通知 "$ban")" \
            3 "$(ui_toggle '同一 IP 登录通知去重' "$dedup")" 4 "去重时间  $interval" 0 返回上一级
        ui_choice op
        case $op in
            0) return 0 ;;
            1) guard_toggle "$data" 登录成功通知 "$login" notify login ;;
            2) guard_toggle "$data" 封禁通知 "$ban" notify ban ;;
            3) guard_toggle "$data" '同一 IP 登录通知去重' "$dedup" notify dedup ;;
            4) proposal=$interval
               ask proposal '去重时间（1s 至 30d，可用 s / m / h / d）'
               [[ $proposal != "$interval" ]] || { ui_feedback '去重时间无变化。'; continue; }
               guard_submit "$data" "去重时间  $interval → $proposal" set notify interval "$proposal" ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

guard_mode_ui() {
    local UI_FOCUS='' data current op
    while :; do
        data=$(guard_snapshot) || return 1
        current=$(guard_mode_label "$(jq -r '.config.mode' <<<"$data")")
        ui_page '安全防护 > 防护模式'
        ui_row 当前模式 "$current"
        ui_row 停用说明 '关闭时撤销防护规则，保留设置和白名单。'
        ui_row 卸载说明 '移除监控服务和临时记录，保留设置与永久封禁记录。'
        printf '\n'
        if jq -e '.installed or .config.installed' <<<"$data" >/dev/null; then
            ui_options 1 '仅监控' 2 '自动封禁' 3 '关闭防护' 4 '卸载防护服务'
        else
            ui_options 1 '安装并仅监控' 2 '安装并启用自动封禁'
        fi
        ui_options 0 返回上一级
        ui_choice op
        case $op in
            0) return 0 ;;
            1) guard_submit "$data" "$current → 仅监控" observe ;;
            2) guard_submit "$data" "$current → 自动封禁" enable ;;
            3) guard_submit "$data" "$current → 关闭" off ;;
            4) guard_submit "$data" '卸载防护服务' uninstall ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

guard_bans_ui() {
    local UI_FOCUS='' data op row ip REPLY
    local -a records
    while :; do
        data=$(guard_snapshot) || return 1
        ui_page '安全防护 > 封禁列表与解除'
        mapfile -t records < <(jq -r '.bans | to_entries | sort_by(.value.at) | reverse[] |
            [.key, ({"ssh":"SSH","agh":"AdGuard Home","nginx":"Nginx","custom":"自定义","manual":"手动"}[.value.source] // .value.source),
             (if .value.until == 0 then "永久" else
              ((.value.until+28800)|strftime("%F %T")) end)] | @tsv' <<<"$data")
        if ((${#records[@]}==0)); then ui_row 封禁列表 '暂无封禁记录'; ui_pause; return 0; fi
        local -a cells=(编号 地址 来源 '解除时间（北京）')
        for row in "${!records[@]}"; do
            local source end
            IFS=$'\t' read -r ip source end <<<"${records[row]}"
            cells+=("$((row+1))" "$ip" "$source" "$end")
        done
        ui_table 4 "${cells[@]}"
        ui_options 1 '选择地址解除' 2 '解除全部封禁' 0 返回上一级
        ui_choice op
        case $op in
            0) return 0 ;;
            1) ui_index '选择解除编号' "${#records[@]}"
               [[ $REPLY != 0 ]] || continue
               if [[ ! $REPLY =~ ^[1-9][0-9]{0,8}$ || $REPLY -gt ${#records[@]} ]]; then
                   ui_feedback '封禁编号无效，请重新选择。'; continue
               fi
               ip=${records[REPLY-1]%%$'\t'*}
               guard_submit "$data" "解除 $ip 的封禁" unban "$ip" ;;
            2) guard_submit "$data" "解除全部 ${#records[@]} 个地址的封禁（含永久）" unban-all ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

guard_allow_ui() {
    local UI_FOCUS='' op data entry kind detail REPLY
    local -a entries
    while :; do
        data=$(guard_snapshot) || return 1
        ui_page '安全防护 > 白名单'
        ui_row 适用范围 'SSH 来源和本机地址均不自动加白' 'IP 和网段需手动更新'
        ui_row 'DDNS 刷新' '监控时每 5 分钟，失败后每分钟重试' '上次成功后缓存 30 分钟'
        # 只展示引擎确认仍生效的地址。解析暂时失败时，未过期的缓存仍可豁免。
        entries=()
        while IFS=$'\t' read -r entry kind detail; do
            entries+=("$entry")
            ui_row "${#entries[@]}  $kind" "$entry" "$detail"
        done < <(jq -r '
            def brief: (.[:2] | join("、")) + (if length>2 then " 等 \(length) 个" else "" end);
            .config.allow[] as $entry |
            (.resolved[$entry] // []) as $ips |
            ((.unresolved // []) | index($entry)) as $failed |
            [$entry] + (
                if ($ips|length)>0 then
                    ["DDNS", (if $failed then "解析失败，缓存生效  " else "生效地址  " end) + ($ips|brief)]
                elif $failed then ["DDNS", "待解析，暂无生效地址"]
                else ["手动", ""] end
            ) | @tsv' <<<"$data")
        if ((!${#entries[@]})); then ui_row 白名单 '尚未添加地址、网段或 DDNS 域名'; fi
        printf '\n'
        ui_options 1 '添加地址、网段或自有 DDNS 域名' 2 '移除白名单项' 0 返回上一级
        ui_choice op
        case $op in
            0) return 0 ;;
            1) entry=''
               ask entry 'IPv4、IPv6、CIDR 或自有域名，留空返回'
               [[ -n $entry ]] || continue
               guard_submit "$data" "加入白名单  $entry" allow add "$entry" ;;
            2) ((${#entries[@]})) || { ui_feedback '白名单为空，没有可移除的项目。'; continue; }
               ui_index '选择移除编号' "${#entries[@]}"
               [[ $REPLY != 0 ]] || continue
               if [[ ! $REPLY =~ ^[1-9][0-9]{0,8}$ || $REPLY -gt ${#entries[@]} ]]; then
                   ui_feedback '白名单编号无效，请重新选择。'; continue
               fi
               entry=${entries[REPLY-1]}
               guard_submit "$data" "移出白名单  $entry" allow remove "$entry" ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}

guard_ban_ui() {
    local data ip='' duration=24h
    data=$(guard_snapshot) || return 1
    ui_page '安全防护 > 手动封禁'
    if ! jq -e '.config.mode=="enforce" and .running and .table' <<<"$data" >/dev/null; then
        ui_warn '请先启用自动封禁并通过防护自检。'
        ui_pause; return 0
    fi
    ask ip '来源 IP 地址，留空返回'
    [[ -n $ip ]] || return 0
    # 与 security.rules.address 保持同一地址键，预览、版本核对和永久记录备份均使用标准写法。
    if ! ip=$(python3 -I -B -c 'import ipaddress, sys
try:
    addr = ipaddress.ip_address(sys.argv[1])
    if "%" in sys.argv[1]: raise ValueError
    print(getattr(addr, "ipv4_mapped", None) or addr)
except ValueError:
    sys.exit(1)' "$ip"); then
        ui_warn 'IP 地址无效。'; ui_pause; return 0
    fi
    ask duration '封禁时长（s / m / h / d 或永久）'
    case $duration in 永久|permanent|0) duration=forever ;; esac
    guard_submit "$data" "$ip 全部入站端口  ${duration/#forever/永久}" ban "$ip" "$duration"
}

guard_deps() {
    if command -v jq >/dev/null && command -v python3 >/dev/null; then return 0; fi
    yesno '安全防护需要 jq 和 Python 3，确认安装缺少的依赖？' n || { ui_feedback '已取消安装依赖。'; return 1; }
    (lock_manager && apt_refresh &&
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run_checked '安装安全防护依赖' \
        apt-get install -y --no-remove --no-install-recommends jq python3) || die '未能安装安全防护依赖。'
    command -v jq >/dev/null && command -v python3 >/dev/null || die '安全防护依赖仍不可用。'
    ui_feedback '安全防护依赖已安装。'
}
guard_ui() {
    local UI_FOCUS='' data op
    guard_deps || return 0
    while :; do
        data=$(guard_snapshot) || return 1
        ui_page '安全防护'
        guard_summary "$data"
        printf '\n'
        ui_options 1 '防护状态与事件' 2 '监控服务与规则' 3 '封禁列表与解除' \
            4 '白名单管理' 5 '手动封禁' 6 '防护模式与卸载'
        if ! light_installed; then ui_options 7 '安全通知'; fi
        ui_options 8 '配置与规则自检' 0 返回主菜单
        ui_choice op
        case $op in
            0) return 0 ;;
            1) ui_result -t '安全防护 > 防护状态与事件' guard_call status ;;
            2) ui_run guard_rules_ui ;;
            3) ui_run guard_bans_ui ;;
            4) ui_run guard_allow_ui ;;
            5) ui_run guard_ban_ui ;;
            6) ui_run guard_mode_ui ;;
            7) if ! light_installed; then ui_run guard_notifications_ui; fi ;;
            8) ui_result -t '安全防护 > 配置与规则自检' guard_call check ;;
            *) ui_warn '无效选项' ;;
        esac
    done
}
