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
light_agh_convert() {
    # DNS 草稿和原站点域名只通过私有描述符交给转换器。
    light_agh_tool "$1" convert 3<<<"${2:-}" 4<<<"${3:-}"
}
