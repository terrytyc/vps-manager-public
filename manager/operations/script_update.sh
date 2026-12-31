# 只在用户打开更新页或指定命令时联网，首页和每日维护不查询 GitHub。
script_update_fetch() {
    local url=https://github.com/terrytyc/vps-manager-public/releases/latest/download max=8388608
    if [[ $1 == config_xray.sh.sha256 ]]; then max=128; fi
    curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 \
        --max-time 45 --max-filesize "$max" --retry 1 --retry-max-time 45 -o "$2" "$url/$1"
}
script_update_tool() {
    vps_engine script_update "$1" "$SELF" "$WORK" "${@:2}"
}
script_update() {
    local mode=$1 result state before expected next
    ui_page '系统维护 > 更新管理脚本'
    ui_row '当前版本' "$SCRIPT_VERSION"
    ui_row '更新来源' 'GitHub · terrytyc/vps-manager-public · 最新正式版'
    need curl
    need python3
    if [[ $mode != check && $SELF != /root/config_xray.sh ]]; then
        die '请从 /root/config_xray.sh 打开更新，其他副本不会覆盖正式脚本。'
    fi
    log '正在检查公开发行版…'
    script_update_fetch config_xray.sh.sha256 "$WORK/release.sha256" || die '下载校验文件失败，请检查 GitHub 连接。'
    result=$(script_update_tool compare "$SCRIPT_VERSION") || return 1
    read -r state before expected <<<"$result"
    if [[ $state == same ]]; then
        ui_row '检查结果' '已是最新版本，无需更新。'
        ui_report
        return 0
    fi
    script_update_fetch config_xray.sh "$WORK/release.sh" || die '管理脚本下载失败，原版未修改。'
    next=$(script_update_tool verify) || return 1
    ui_row '公开版本' "$next"
    ui_row '文件校验' 'SHA-256 和脚本语法通过'
    if [[ $next == "$SCRIPT_VERSION" ]]; then
        ui_warn '版本号相同，但文件内容不同。更新将覆盖本地改动。'
    fi
    if [[ $mode == check ]]; then log '有可用更新，请用 --update-script 或菜单 5 → 8 更新。'; return 0; fi
    ui_row '更新范围' '备份并替换正式脚本，保留配置，同步已启用的防护。'
    if ! yesno '确认更新管理脚本？' n; then ui_feedback '已取消脚本更新。'; return 0; fi
    ui_report
    lock_manager write defer
    script_update_tool commit /root/bak "$STATE_DIR/security.json" /etc/systemd/system/vps-guard.service "$before" "$expected" || return 1
    if [[ $mode == menu ]]; then : >"$OVERVIEW_SESSION/.script-updated"; fi
    log "管理脚本已更新到 $next。请重新运行 bash /root/config_xray.sh。"
}
