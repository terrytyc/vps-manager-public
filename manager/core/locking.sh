# 用户输入期间不占管理锁。提交前检查编辑期间配置是否变化。
config_revision() (
    local f
    local -a present=()
    local -a paths=("$STATE_DIR/settings.json" "$STATE_DIR/initial.pending.json" "$STATE_DIR/config.pending-apply"
                    "$UNIT" "$ROTATE" "${ROTATE%/*}/xray_manager_jobs" "$CONF"/*.json "$CONF/pubkey.txt")
    if [[ ${EDIT_LIGHT:-0} != 1 ]]; then
        # 同样缺少反代文件时，主动移除标记决定是否允许修复。
        paths+=("$SITE" "$BARK_SITE" "$STATE_DIR/bark-site.removed" "$NG_MAIN" "${UNIT%/*}/nginx.service.d/override.conf" "${ROTATE%/*}/nginx")
    fi
    for f in "${paths[@]}"; do
        if [[ -f $f ]]; then present+=("$f"); fi
    done
    sha256sum -- "${present[@]}" </dev/null | sha256sum
)
begin_edit() {
    # 首次进入向导时可能还没有 jq。即使随后加载了临时 jq，两次检查也使用相同范围。
    EDIT_LIGHT=0
    if [[ ${1:-} != full ]] && light_installed; then EDIT_LIGHT=1; fi
    EDIT_REVISION=$(config_revision)
}
lock_edit() {
    local now
    lock_manager
    now=$(config_revision)
    [[ -n ${EDIT_REVISION:-} && $EDIT_REVISION == "$now" ]] || die "编辑期间配置已变化，尚未写入。请重新进入菜单。"
}
