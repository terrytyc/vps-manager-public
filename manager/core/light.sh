# 公网连接地址与 TLS 目标分开保存。仅检查用户选定的 HTTPS 目标。
light_endpoint() {
    command -v python3 >/dev/null || { log '轻量模式校验 IP 和目标需要 python3，请先安装。'; return 1; }
    python3 -ISB - "$@" <<'PY'
@@file tools/light_endpoint.py
PY
}
light_dns() {
    if [[ ${1:-0} == 1 ]]; then dns_default
    else printf '%s\n' '{"servers":["1.1.1.1","8.8.8.8"],"disableCache":true}'; fi
}
light_target_check() {
    (validate_settings fields) || return 1
    light_endpoint check "$SERVER_IP" "$DOMAIN"
}
light_agh_tool() {
    vps_engine light_agh "$@"
}
light_agh_check() {
    light_agh_tool "${1:-$AGH_CONF}" check "${2:-}"
}
# 只探测经 YAML 校验的本机端点。安装和恢复可传入尚未发布的管理参数。
light_agh_probe() {
    local settings=$1 plan
    local -a probes
    light_agh_check "$AGH_CONF" || return 1
    plan=$(light_agh_tool "$settings" probe "${2:-}") || return 1
    while IFS=$'\t' read -r -a probes; do
        ((${#probes[@]} >= 2)) || return 1
        light_agh_probe_group "${2:-}" "${probes[@]}" || return 1
    done <<<"$plan"
}
light_agh_probe_group() {
    local mode=$1 kind=$2 DOMAIN attempt tries=1 rejected warning passed
    shift 2
    if [[ $mode == wait ]]; then tries=10; fi
    for ((attempt=0; attempt<tries; attempt++)); do
        rejected=0 passed=0
        for DOMAIN in "$@"; do
            agh_wait_remaining || break 2
            if agh_health light 2>/dev/null; then
                # 具体分流域名必须逐一成功，不能用另一个域名的应答代替。
                passed=$((passed+1))
                if [[ $kind != explicit ]]; then break; fi
            elif [[ $? == 2 ]]; then
                if [[ $kind == explicit ]]; then
                    log '本机 DNS 未给分流域名返回可用 IPv4 地址，请核对域名和过滤规则。'
                    return 1
                fi
                rejected=$((rejected+1))
            elif [[ $kind == explicit ]]; then break; fi
        done
        # 规则表达式和后缀没有具体查询名，探测成功也只能说明本机 DNS 有应答。
        if [[ $kind == rule ]] && ((passed || rejected == $#)); then
            warning='本机 DNS 已应答，未验证实际分流规则，请核对规则对应的域名。'
            if [[ $mode == patrol ]]; then printf '提示 %s\n' "$warning"
            else ui_warn "$warning"; fi
            return 0
        fi
        if [[ $kind == explicit ]]; then
            if ((passed == $#)); then return 0; fi
        elif ((passed)); then return 0; fi
        if ((rejected == $#)); then
            log '本机 DNS 已应答，但未返回可用 IPv4 地址，请核对域名和过滤规则。'
            return 1
        fi
        if ((attempt+1 < tries)); then
            agh_wait_remaining 100 || break
            sleep 1
        fi
    done
    log '本机 DNS 未正常应答，请核对 AdGuard Home 服务和上游。'
    return 1
}
light_agh_convert() {
    # DNS 草稿和原站点域名只通过私有描述符交给转换器。
    light_agh_tool "$1" convert 3<<<"${2:-}" 4<<<"${3:-}"
}
