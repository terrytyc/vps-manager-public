# is-enabled 对 enabled-runtime 等状态也返回成功，只有 enabled 能确认持久自启。
service_autostart_enabled() {
    local state
    state=$(systemctl is-enabled "$1" 2>/dev/null) && [[ $state == enabled ]]
}
service_enable_autostart() {
    if service_autostart_enabled "$1"; then return 0; fi
    systemctl enable "$1" && service_autostart_enabled "$1" || return 1
    log "$1 已设置开机启动。"
}
xray_render_unit() {
    cat <<EOF
@@file templates/xray_render_unit.conf
EOF
}
stage_services() {
    xray_render_unit >"$STAGE/unit" || die '生成 Xray 服务单元失败'
    cat > "$STAGE/rotate" <<EOF
@@file templates/stage_services.conf
EOF
    if ! is_light; then stage_ng_defaults; fi
}
