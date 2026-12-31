# DNS_JSON 保留停用项和编辑状态，写入 Xray 时只生成有效项。
# Debian 最小系统可能尚无 jq。安装向导读取内置参数时无须安装软件。
PUBLIC_DNS=(1.1.1.1 8.8.8.8 9.9.9.9)
public_dns() { printf '%s' "${PUBLIC_DNS[RANDOM % ${#PUBLIC_DNS[@]}]}"; }
dns_default() {
    printf '%s\n' '{"servers":["tcp+local://127.0.0.1:53335","8.8.8.8"],"disableCache":true}'
}

# 新机预检仅用标准库。地址可能含私有查询参数，传入、返回均走私有描述符。
profile_dns_validate() {
    if [[ -n ${INITIAL_AGH_DNS:-} ]]; then
        vps_engine profile_dns check "${MODE:-full}" 3<<<"$INITIAL_AGH_DNS" 4<<<"${DOMAIN:-}" || return 1
    fi
    if [[ -n ${INITIAL_XRAY_DNS:-} ]]; then
        vps_engine profile_dns xray <<<"$INITIAL_XRAY_DNS" >/dev/null || return 1
    fi
}
profile_xray_dns_json() {
    vps_engine profile_dns xray <<<"$DNS_JSON"
}
profile_agh_read() {
    agh_config_safe || return 1
    vps_engine profile_dns agh "${MODE:-full}" 4<<<"${DOMAIN:-}" <"$AGH_CONF"
}
profile_agh_render() {
    if [[ -z ${INITIAL_AGH_DNS:-} ]]; then cat; return; fi
    vps_engine profile_dns render "${MODE:-full}" 3<<<"$INITIAL_AGH_DNS" 4<<<"${DOMAIN:-}"
}

render_dns() {
    jq --indent 2 -e '
        .servers |= map(if type=="object" then select(.enabled!=false) | del(.enabled)
          | if ((.domains // [])|length)>0 and (has("skipFallback")|not)
            then .skipFallback=true else . end else . end)
        | if any(.servers[]; type=="string" or (type=="object" and
            ((.domains // [])|length)==0 and .skipFallback!=true))
          then {dns:.} else error("至少需要一个启用的通用 DNS") end
    ' <<<"$DNS_JSON"
}

dns_agh_impact() {
    # 与转换预检共用 URL 和 IP 解析。轻量模式的 AGH 只监听 IPv4 回环。
    light_agh_tool "$2" impact "${3:-${MODE:-full}}" 3<<<"$1"
}

# 停用或移除 AdGuard Home 前检查 Xray 真正会查询的服务器。自选安装以即将发布的草稿为准。
dns_agh_preflight() {
    local mode=${1:-live} port=53335 endpoint dns strategy impact profile=${MODE:-full}
    if [[ $mode == live ]]; then
        if xray_intentionally_absent || [[ ! -e $CONF/11_dns.json && ! -e $CONF/01_reality_vision_443.json ]]; then
            return 0
        fi
        dns=$(jq -ce '.dns' "$CONF/11_dns.json" 2>/dev/null) || dns=''
        strategy=$(outbound_strategy "$CONF" 2>/dev/null) || strategy=''
        if light_installed; then profile=light; fi
    else
        strategy=$DOMAIN_STRATEGY
        # 无 jq 的新机也可预览已校验的文件草稿。impact 自行跳过停用项。
        if ! command -v jq >/dev/null; then
            if [[ $DNS_JSON == "$(dns_default)" ]]; then
                ui_warn 'Xray 默认使用本机 53335 和 8.8.8.8。不安装 AdGuard Home 时请确认其他 DNS 可用。'
                return 0
            fi
            dns=$(profile_xray_dns_json) || die '无法核对 Xray DNS 草稿，请检查分流设置。'
        else
            dns=$(render_dns | jq -ce '.dns') || die '无法核对 Xray DNS 草稿，请检查分流设置。'
        fi
    fi
    if [[ -s ${AGH_CONF:-} ]]; then
        if ! endpoint=$(agh_admin_data endpoint); then
            yesno '无法核对 AdGuard Home 监听端口，确认 Xray 解析不受影响并继续？' n
            return
        fi
        port=${endpoint##* }
    fi
    impact=$(dns_agh_impact "$dns" "$port" "$profile") || impact=unknown
    case $impact in
        only)
            ui_danger "Xray 的通用 DNS 全部依赖本机 AdGuard Home（$port）。"
            if [[ $strategy == ForceIPv4 ]]; then
                ui_danger 'ForceIPv4 下，无法取得 IPv4 的域名连接会失败。'
            else ui_warn '请确认存在可用的替代解析方式。'; fi ;;
        rule) ui_danger 'Xray 分流规则使用本机 AdGuard Home，普通 DNS 回退已关闭，命中规则的域名可能无法解析。' ;;
        shared) ui_warn "Xray 仍使用本机 AdGuard Home（$port），请核对其他 DNS 是否可用。"; return 0 ;;
        none) return 0 ;;
        *) ui_warn '无法核对 Xray 当前 DNS，继续前请确认解析不依赖 AdGuard Home。'; return 0 ;;
    esac
    yesno '已了解 Xray 解析可能中断，继续操作？' n
}

dns_read() {
    if [[ ${3:-} == address ]]; then
        local hint=$2
        if [[ $hint == *://* ]]; then hint='回车保留当前地址'; fi
        read -rs -p "$(ui_prompt "$1" "$hint")" REPLY || die "DNS 设置输入中断"
        if [[ -t 0 ]]; then printf '\n'; fi
    else
        read -r -p "$(ui_prompt "$1" "${2-}")" REPLY || die "DNS 设置输入中断"
    fi
    REPLY=${REPLY:-${2-}}
}

# 只比较编辑器自动补出的默认项。语义相同则保留原条目，避免字符串、对象、
# 显式默认端口或启用标记变化触发写入。条目顺序和未管理字段仍参与比较。
dns_keep_equivalent() {
    local reference=$1 rebuilt
    [[ $DNS_JSON != "$reference" ]] || return 0
    rebuilt=$(jq -cs '
        def comparable:
            if type=="string" then {address:.} else . end |
            if .enabled==true then del(.enabled) else . end |
            # URL 与 localhost 在编辑器中不提供独立端口，恢复相同地址时沿用原值。
            if .port==53 or .address=="localhost" or (.address|contains("://"))
                then del(.port) else . end |
            if ((.domains // [])|length)>0 then
                .domains |= unique |
                if .skipFallback==true then del(.skipFallback) else . end
            else . end;
        .[0] as $old | .[1] |
        .servers |= (to_entries | map(.key as $i | .value as $new | $old.servers[$i] as $was |
            if $was!=null and ($was|comparable)==($new|comparable) then $was else $new end)) |
        if .==$old then null else . end' <<<"$reference $DNS_JSON") || return 1
    if [[ $rebuilt == null ]]; then DNS_JSON=$reference; else DNS_JSON=$rebuilt; fi
}
dns_edit() {
    local idx=$1 preset=${2-} old addr port domains rules next REPLY initial=$DNS_JSON
    old=$(jq -c --argjson i "$idx" '.servers[$i] | if type=="string" then {address:.} else . // {} end' <<<"$DNS_JSON")
    domains=$(jq -r '(.domains // [])|join(",")' <<<"$old")
    addr=$(jq -r '.address // empty' <<<"$old")
    if [[ -n $domains || -n $preset ]]; then
        [[ $preset != custom ]] || preset=""
        dns_read "域名规则，逗号分隔。可输入 n 使用 Netflix、o 使用 OpenAI" "${domains:-$preset}"
        case "$REPLY" in
            n|N) REPLY=geosite:netflix ;;
            o|O) REPLY=geosite:openai ;;
            '') return 0 ;;
        esac
        rules=$(jq -cn --arg s "$REPLY" '$s|split(",")|map(gsub("^ +| +$";""))|unique')
        if ! jq -e 'length>0 and all(.[]; length>0 and (test("[[:space:]]")|not))' <<<"$rules" >/dev/null; then
            ui_feedback "规则不能为空或包含空白字符"
            return 0
        fi
        if jq -e --argjson i "$idx" --argjson r "$rules" '
            any(.servers | to_entries[] | select(.key!=$i) | .value | objects | .domains[]?;
                . as $name | ($r|index($name))!=null)' <<<"$DNS_JSON" >/dev/null; then
            ui_feedback "规则已存在，请修改或启用已有项"
            return 0
        fi
        old=$(jq -c --argjson r "$rules" '
            if (.domains // [] | length)==0 then .skipFallback=true else . end |
            if (.domains // [] | unique)!=$r then .domains=$r else . end' <<<"$old")
    fi
    dns_read "解析地址（IP 或完整 DNS URL，输入隐藏）" "${addr:-$(public_dns)}" address
    addr=$REPLY
    if [[ $addr == *[[:space:]]* ]]; then
        ui_feedback "解析地址不能包含空白字符"
        return 0
    fi
    if [[ $addr == *://* || $addr == localhost ]]; then
        port=null
    else
        dns_read "解析端口" "$(jq -r '.port // 53' <<<"$old")"
        port=$REPLY
        if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || ((port>65535)); then
            ui_feedback "端口应在 1 到 65535 之间"
            return 0
        fi
    fi
    # DNS URL 的路径和查询参数可能含私密值，编辑时也只通过描述符传递。
    next=$(jq -c --rawfile raw /dev/fd/3 --argjson p "$port" '
        ($raw | rtrimstr("\n")) as $a |
        if $p==null and .address==$a then .
        elif $p==null then del(.port) else .port=$p end | .address=$a' 3<<<"$addr" <<<"$old")
    DNS_JSON=$(jq -cs --argjson i "$idx" '.[1] as $s | .[0] | .servers[$i]=$s' <<<"$DNS_JSON $next")
    dns_keep_equivalent "$initial"
    if [[ $DNS_JSON == "$initial" ]]; then ui_feedback '该项无变化。'; fi
}

# 列表、服务端详情和变更预览共用同一套显示规则，不展示私有 URL 参数。
DNS_VIEW_JQ='
    def dns_fallback:
        if .disableFallback then "全局关闭"
        elif .disableFallbackIfMatch then "关闭" else "开启" end;
    def dns_entry:
        (if type=="string" then {address:.} else . end) |
        (if .enabled==false then "停用" else "启用" end) as $state |
        (if ((.domains // [])|length)>0 then (.domains|join(",")) else "通用" end) as $rule |
        (if (.address|contains("://")) then
            (.address | capture("^(?<scheme>[^:]+://)(?<host>[^/?#]*)(?<tail>.*)$")) as $url |
            ($url.host | split("@")[-1]) as $host |
            $url.scheme + $host +
            (if .port and ($host|test(":[0-9]+$")|not) then ":" + (.port|tostring) else "" end) +
            (if $url.tail!="" then "/…" else "" end)
         elif .port then
            (if (.address|contains(":")) then "["+.address+"]" else .address end) + ":" + (.port|tostring)
         else .address end) as $address |
        [$state, $rule, $address];
'
dns_show() {
    local number state rule address heading=状态
    local -a rules=()
    if [[ ${1:-} == toggle ]]; then heading='当前 → 切换后'; fi
    while IFS=$'\t' read -r number state rule address; do
        if [[ ${1:-} == toggle ]]; then
            if [[ $state == 启用 ]]; then state='启用 → 停用'; else state='停用 → 启用'; fi
        fi
        rules+=("$number" "$state" "$rule" "$address")
    done < <(jq -r "$DNS_VIEW_JQ"'
        .servers | to_entries[] | [(.key+1)] + (.value | dns_entry) | @tsv
    ' <<<"$DNS_JSON")
    if ((${#rules[@]})); then ui_table 4 编号 "$heading" 规则 解析地址 "${rules[@]}"; fi
}
dns_modify_row() {
    local op=$1 n=$2 idx REPLY
    ui_index 'DNS 条目编号，0 取消' "$n"
    [[ $REPLY != 0 ]] || return 0
    if [[ ! $REPLY =~ ^[1-9][0-9]{0,5}$ ]] || ((REPLY>n)); then
        ui_feedback "序号无效"; return 0
    fi
    idx=$((REPLY-1))
    case $op in
        3) dns_edit "$idx" ;;
        4) DNS_JSON=$(jq -c --argjson i "$idx" '
            .servers[$i] |= (if type=="string" then {address:.,enabled:false}
                else .enabled=(.enabled==false) end)' <<<"$DNS_JSON") ;;
        7) DNS_JSON=$(jq -c --argjson i "$idx" 'del(.servers[$i])' <<<"$DNS_JSON") ;;
    esac
}
dns_menu() {
    local UI_FOCUS=''
    local original=$DNS_JSON original_strategy=$DOMAIN_STRATEGY op pending note fallback next_strategy
    local batch=0 install=0 n UI_ESC=0
    if [[ ${1-} == install ]]; then batch=1; install=1; fi
    while :; do
        pending=0
        dns_keep_equivalent "$original"
        if [[ $DNS_JSON != "$original" || $DOMAIN_STRATEGY != "$original_strategy" ]]; then pending=1; fi
        if ((pending && !batch)); then
            if render_dns >/dev/null; then return 0; fi
            ui_pause
            DNS_JSON=$original DOMAIN_STRATEGY=$original_strategy
            pending=0
        fi
        if ((install)); then ui_page '安装参数 · Xray DNS 分流'
        elif ((batch)); then
            ui_page 'Xray 配置 > DNS 分流 · 批量编辑'
            if ((pending)); then
                printf '  草稿尚未应用。可继续修改，按 0 统一预览，按 q 全部放弃。\n'
            else
                printf '  可连续修改多项，最后一次确认。当前没有改动。\n'
            fi
        else ui_page 'Xray 配置 > DNS 分流'; fi
        if [[ $DOMAIN_STRATEGY == ForceIPv4 ]]; then
            next_strategy=UseIPv4
            note='无 IPv4 时  终止连接 → 系统解析'
        else
            next_strategy=ForceIPv4
            note='无 IPv4 时  系统解析 → 终止连接'
        fi
        read -r n fallback < <(jq -r "$DNS_VIEW_JQ"'[(.servers|length), dns_fallback] | @tsv' <<<"$DNS_JSON")
        dns_show toggle
        printf '\n'
        ui_options 1 '添加通用 DNS' 2 '添加分流规则或预设'
        ui_options 3 '修改条目' 4 '切换条目状态'
        if [[ $fallback == 全局关闭 ]]; then
            ui_nav_line '' '普通 DNS 回退  全局关闭（disableFallback）'
        else
            ui_options 5 "$(ui_toggle '普通 DNS 回退' "$fallback")"
            ui_nav_line '' '     仅影响命中分流规则的域名'
        fi
        ui_options 6 "出站策略  $DOMAIN_STRATEGY → $next_strategy"
        ui_nav_line '' "     $note"
        if ((batch)); then ui_options 7 '删除条目'
        else ui_options 7 '删除条目' 8 '批量编辑（多项修改，一次确认）'; fi
        if ((install)); then
            if ((pending)); then ui_options 0 '返回安装参数（保留编辑）' q '放弃 DNS 修改并返回'
            else ui_options 0 '返回安装参数'; fi
        elif ((pending)); then ui_options 0 '预览修改' q '放弃本次修改'
        else ui_options 0 '返回上一级'; fi
        UI_ESC=0
        if ((pending)); then UI_ESC=discard; fi
        ui_choice op '' draft
        case "$op" in
            discard)
                if yesno '放弃未保存的 DNS 修改并返回？' n; then
                    DNS_JSON=$original; DOMAIN_STRATEGY=$original_strategy; return 0
                fi ;;
            0) if ((!pending)); then return 0; fi
               if render_dns >/dev/null; then return 0; fi
            ui_pause ;;
            q|Q) DNS_JSON=$original; DOMAIN_STRATEGY=$original_strategy; return 0 ;;
            1) dns_edit "$n" ;;
            2) dns_edit "$n" custom ;;
            3|4|7) dns_modify_row "$op" "$n" ;;
            8) if ((!batch)); then batch=1; else log '无效选项'; fi ;;
            5) if [[ $fallback == 全局关闭 ]]; then ui_feedback '已全局关闭 DNS 回退，无法单独切换分流回退。'; continue; fi
               DNS_JSON=$(jq -cs '.[0] as $saved | .[1] | .disableFallbackIfMatch |= not |
                   if .disableFallbackIfMatch or ($saved|has("disableFallbackIfMatch"))
                   then . else del(.disableFallbackIfMatch) end' <<<"$original $DNS_JSON") ;;
            6) DOMAIN_STRATEGY=$next_strategy ;;
            *) log "无效选项" ;;
        esac
    done
}
