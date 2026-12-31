# 核对 ifupdown、管理员的附加 sysctl 以及日志。只选择完全匹配的旧项。
host_plan() {
    local stage=$1 base=$2
    python3 -I - "$stage" "$base" <<'PY'
@@file tools/host_plan.py
PY
}
host_align() (
    set -Eeuo pipefail
    local d again part dst backup f
    local -A host_targets=([interfaces]=/etc/network/interfaces [legacy]=/etc/sysctl.d/sysctl.conf [tuning]=/etc/sysctl.d/99-xray.conf)
    d=$(mktemp -d "$WORK/host.XXXXXXXX")
    host_plan "$d" /
    if [[ -z $(ls -A "$d") ]]; then ui_feedback '没有需要整理的标准项目'; return 0; fi
    if [[ -f $d/interfaces ]]; then
        log '检测到 eth0 存在且 eth1 缺失。仅移除 eth1 的自动 DHCP 配置及已知旧参数。'
        if ! command -v ifquery >/dev/null || ! ifquery -i "$d/interfaces" eth0 >/dev/null; then
            die '候选网络配置未通过 ifquery 校验'
        fi
        [[ $(ip -4 route show default) == *" dev eth0 "* && $(cat /sys/class/net/eth0/operstate) == up ]] ||
            die '无法确认 eth0 为活动出口，未改动网络设置'
    fi
    log '保留现有路由、镜像调优和自定义值。不重启网络，持久化设置在下次启动时生效。'
    yesno '已确认无需预留 eth1，按预览整理并保存手动副本？' n || { ui_feedback '已取消，主机配置未修改。'; return 0; }
    ui_report
    lock_manager
    again=$(mktemp -d "$WORK/recheck.XXXXXXXX")
    host_plan "$again" / >/dev/null
    diff -qr "$d" "$again" >/dev/null || die '检查后主机设置有变化，取消写入'
    [[ ! -L /root/bak ]] || die '备份目录不符合要求'
    mkdir -p /root/bak
    # 此操作还涉及非受管的 interfaces 和镜像配置，保留现有手工副本。
    if [[ -f $d/tuning ]]; then cb_before edit system || die '网络参数备份失败'; fi
    backup=$(mktemp -d /root/bak/host.XXXXXXXX)
    for part in legacy tuning interfaces; do
        if [[ -f $d/$part ]]; then
            dst=${host_targets[$part]}
            cmp -s "$dst" "$d/$part.orig" || die '原配置已改变'
            cp -p --parents "$dst" "$backup/"
        fi
    done
    for part in legacy tuning interfaces; do
        if [[ -f $d/$part ]]; then
            dst=${host_targets[$part]}
            xm_install "$d/$part" "$dst" "$(stat -c %a "$dst")" || die "无法更新 $dst"
        fi
    done
    for f in maintenance.log update.log system.log acme.log; do
        if [[ -f $d/$f.mode && -f /root/log/$f && ! -L /root/log/$f ]]; then chmod 0600 "/root/log/$f"; fi
    done
    log "主机整理完成，手动副本 $backup"
)
# 仅在存在待办时核对实际进程，读取失败不能当作已经重启。
xray_update_state() {
    local marker=$STATE_DIR/xray.pending-update pending_id pending_pid kind extra id pid
    if [[ -L $marker || ! -f $marker ]] ||
       ! read -r pending_id pending_pid kind extra <"$marker" ||
       [[ ! $pending_id =~ ^[0-9a-f]{32}$ || ! $pending_pid =~ ^[1-9][0-9]*$ || ! $kind =~ ^(core|geo|both)$ || -n $extra ]]; then
        printf invalid
    elif ! id=$(systemctl show -p InvocationID --value xray 2>/dev/null) ||
         ! pid=$(systemctl show -p MainPID --value xray 2>/dev/null) ||
         [[ ! $id =~ ^[0-9a-f]{32}$ || ! $pid =~ ^[1-9][0-9]*$ ]]; then
        printf unknown
    elif [[ $id == "$pending_id" && $pid == "$pending_pid" ]]; then printf '%s' "$kind"
    else printf restarted; fi
}
host_audit() {
    local msg rc=0 pid path t latest light=${2:-0}
    ui_title '系统与更新状态'
    msg=$(os_kernel_check) || rc=$?
    case $rc in
        0) if [[ -n $msg ]]; then ui_row '内核' "$msg"; fi ;;
        2) note "$msg" ;;
        *) note "内核检查  $msg" ;;
    esac
    if systemctl is-failed --quiet networking.service; then issue 'networking.service 启动失败，请检查网卡和启动日志'; fi
    if [[ ! -e /sys/class/net/eth1 && -f /etc/network/interfaces ]] && grep -Eq '^[ ]*(auto|allow-hotplug) +eth1([[:space:]]|$)' /etc/network/interfaces; then
        note '系统配置了未检测到的 eth1，确认无预留网卡后可选 5 → 4 → 5'
    fi
    path=$(mktemp -d "$WORK/audit-host.XXXXXXXX")
    if ! host_plan "$path" / >/dev/null; then note '未能核对附加主机设置'
    elif [[ -e $path/tuning || -e $path/legacy ]]; then note '发现重复的网络调优或失效的网卡设置，可选 5 → 4 → 5'; fi
    for t in /root/log/{maintenance,update,system,acme}.log; do
        if ((light)) && [[ $t == */acme.log ]]; then continue; fi
        if [[ -e $t || -L $t ]]; then audit_path "$t" f '600 root:root'; fi
    done
    # 安装自检已逐字核对轮转模板，这里只查定时器、执行结果与日志文件。
    if msg=$(job_rotation_runtime); then ui_row '日志轮转' "$msg"
    else issue "${msg:-无法核对日志轮转状态}"; fi
    if [[ ${1:-1} == 1 ]]; then
        pid=$(systemctl show -p MainPID --value nginx) || pid=0
        if [[ ! $pid =~ ^[1-9][0-9]*$ || ! /proc/$pid/exe -ef /usr/sbin/nginx ]]; then issue 'Nginx 正在运行的版本与磁盘程序不一致'; fi
    fi
    if [[ -e $STATE_DIR/xray.pending-update || -L $STATE_DIR/xray.pending-update ]]; then
        audit_path "$STATE_DIR/xray.pending-update" f '600 root:root'
        case $(xray_update_state) in
            invalid) issue 'Xray 待应用标记异常' ;;
            core|geo|both) note 'Xray 更新待生效，请核对维护记录' ;;
            restarted) ui_row 'Xray 更新' '记录后已重新启动，等待维护清除标记' ;;
            *) note '无法核对 Xray 更新后的进程状态' ;;
        esac
    fi
    latest=$(daily_result_file)
    if [[ $latest == "$STATE_DIR/daily.last" && -f $LOG_LINK_DIR/daily.last.failed ]]; then
        note '上次汇总或通知回执保存失败，请检查维护日志。'
    elif ((!light)) && [[ -f $latest && ! -L $latest ]] && grep -qE '通知[ ]*((发送)?失败|未受理|发送异常|配置异常)' "$latest"; then
        note '上次定时通知未成功，请检查 Bark'
    fi
    if [[ -e /run/reboot-required ]]; then ui_row '系统' '已标记需要重启'; fi
}



# Bark 使用专用系统账号运行，只向本机 Nginx 与维护脚本提供 HTTP 服务。
