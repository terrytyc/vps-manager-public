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
    python3 -IB - "$@" <<'PY'
@@file tools/light_agh.py
PY
}
light_agh_check() {
    light_agh_tool "${1:-$AGH_CONF}" check "${2:-}"
}
# 只探测经 YAML 校验的本机端点。安装和恢复可传入尚未发布的管理参数。
light_agh_probe() {
    local settings=$1 plan DOMAIN attempt tries=1 rejected warning
    local -a probes
    light_agh_check "$AGH_CONF" || return 1
    plan=$(light_agh_tool "$settings" probe) || return 1
    mapfile -t probes <<<"$plan"
    ((${#probes[@]} >= 2)) || return 1
    if [[ ${2:-} == wait ]]; then tries=10; fi
    for ((attempt=0; attempt<tries; attempt++)); do
        rejected=0
        for DOMAIN in "${probes[@]:1}"; do
            if agh_health light 2>/dev/null; then return 0
            elif [[ $? == 2 ]]; then rejected=$((rejected+1)); fi
        done
        if ((rejected == ${#probes[@]} - 1)); then
            # geosite 等规则没有可直接查询的名字。过滤无关的公网域名不能证明服务停机。
            if [[ ${probes[0]} == rule ]]; then
                warning='本机 DNS 已应答，探测域名未返回可用 IPv4 地址，请核对实际分流规则。'
                if [[ ${2:-} == patrol ]]; then printf '提示 %s\n' "$warning"
                else ui_warn "$warning"; fi
                return 0
            fi
            log '本机 DNS 已应答，但未返回可用 IPv4 地址，请核对域名和过滤规则。'
            return 1
        fi
        if ((attempt+1 < tries)); then sleep 1; fi
    done
    log '本机 DNS 未正常应答，请核对 AdGuard Home 服务和上游。'
    return 1
}
light_agh_convert() {
    # DNS 草稿和原站点域名只通过私有描述符交给转换器。
    light_agh_tool "$1" convert 3<<<"${2:-}" 4<<<"${3:-}"
}
