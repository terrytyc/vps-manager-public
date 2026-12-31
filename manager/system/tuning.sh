# 容量按总内存和可见 cgroup 硬上限计算，不用瞬时空闲量，避免同一机器反复变档。
tuning_capacity() {
    python3 - "$1" <<'PY'
@@file tools/tuning_capacity.py
PY
}

# 自动建议和手动档位共用同一张表。单核另按原规则限制队列。
tuning_values() {
    case $1 in
        1) echo '4 4096' ;;
        2) echo '8 8192' ;;
        3) echo '8 16384' ;;
        4) echo '16 32768' ;;
        5) echo '32 65536' ;;
        *) return 1 ;;
    esac
}
tuning_profile() {
    local mem=$1 cores=$2 level
    if ((mem < 384)); then level=1
    elif ((mem < 768)); then level=2
    elif ((mem < 1536)); then level=3
    elif ((mem >= 6144 && cores >= 4)); then level=5
    elif ((cores < 2)); then echo '16 16384'; return
    else level=4
    fi
    tuning_values "$level"
}

tuning_grade() {
    local level cap depth
    for level in 1 2 3 4 5; do
        read -r cap depth < <(tuning_values "$level")
        if [[ $1 == "$depth" && $2 == "$((cap*1048576))" ]]; then
            printf '%s 档\n' "$level"
            return
        fi
    done
    printf '自定义\n'
}
tuning_match() {
    if [[ $# != 5 || $* == *未知* ]]; then printf '未知\n'
    elif [[ $1 == "$2" && $1 == "$3" && ${4##* } == "${5##* }" ]]; then
        tuning_grade "$1" "${4##* }"
    else printf '自定义\n'; fi
}
tuning_mib() {
    if [[ ${1##* } =~ ^[0-9]+$ ]]; then
        awk -v n="${1##* }" 'BEGIN {printf "%g MiB", n/1048576}'
    else printf '未知'; fi
}

tuning_render() {
    cat <<EOF
@@file templates/tuning_render.conf
EOF
}
tuning_buffers() {
    local a b c n=$(( $3 * 1048576 )) key triple
    printf '# xray-manager\n'
    for key in tcp_rmem tcp_wmem; do
        if [[ $key == tcp_rmem ]]; then triple=$1; else triple=$2; fi
        [[ $triple =~ ^[0-9]+[[:space:]]+[0-9]+[[:space:]]+[0-9]+$ ]] || return 1
        read -r a b c <<< "$triple"
        ((a<=b && b<=c)) || return 1
        if ((c<n)); then c=$n; fi
        printf 'net.ipv4.%s = %s %s %s\n' "$key" "$a" "$b" "$c"
    done
}
tuning_read() {
    sysctl -n "$1" 2>/dev/null | awk 'NF {$1=$1; print}'
}
# 匹配管理员持久化的显式设置（sysctl 允许点号及斜线）。
tuning_setting() {
    local key=$1 file
    shift
    for file in "$@"; do
        [[ -f $file ]] || continue
        awk -v key="$key" '
            {sub(/[;#].*/, ""); sub(/^[ \t]*-?/, ""); gsub(/\//, ".")}
            {n=index($0,"="); name=substr($0,1,n-1); sub(/[ \t]+$/, "", name)}
            n && name==key {$0=substr($0,n+1); $1=$1; print}
        ' "$file" || return 1
    done
}

tuning_snapshot() {
    local root=$1 key f
    if [[ ${2:-} != tcp ]]; then tuning_capacity "$root" || return 1; fi
    for f in "$root"etc/sysctl.conf "$root"{etc,run,usr/local/lib,usr/lib,lib}/sysctl.d/*.conf "$STATE_DIR/tcp.original"; do
        if [[ -L $f ]]; then printf 'link %s\n' "$f"; fi
        if [[ -f $f ]]; then sha256sum -- "$f" || return 1; fi
    done
    for key in $(tuning_render 1 | awk '{print $1}') net.ipv4.tcp_{r,w}mem; do
        printf '%s %s\n' "$key" "$(tuning_read "$key" || :)"
    done
}

# 手动操作只接受内核可用的三元组，同时兼容早期备份中的制表符。
tuning_tcp_triple() {
    [[ $1 =~ ^[0-9]{1,10}[[:blank:]]+[0-9]{1,10}[[:blank:]]+[0-9]{1,10}$ ]] || return 1
    awk '$1+0>$2+0 || $2+0>$3+0 || $3+0>2147483647 {exit 1} {printf "%d %d %d\n",$1,$2,$3}' <<<"$1"
}

tuning_manual_persist() {
    local action=$1 src=$2 dst=$3
    if [[ $action == restore ]]; then
        rm -f -- "$dst"
    elif [[ -e $dst ]]; then
        xm_install "$src" "$dst" "${4:-0644}"
    else
        tuning_publish "$src" "$dst" "${4:-0644}"
    fi
}

# 一次确认同时保存队列与 TCP。先验证两组，最后提交队列。
tuning_preset() {
    tuning_manual_tcp preset "$1"
}

tuning_manual_tcp() (
    local action=$1 level=${2:-} root conf file prev=$STATE_DIR/tcp.original mib=0 r w nr nw oldr='' oldw='' f key v
    local rk=net.ipv4.tcp_rmem wk=net.ipv4.tcp_wmem
    local depth='' old='' base created=0 tcp_changed=1 published=0 mode=644
    local -a saved=()
    case $action in
        preset) read -r mib depth < <(tuning_values "$level") || die '无效档位' ;;
        set)
            log '请输入接收与发送的共同上限（整数 1–2047 MiB，常用 16 或 32，0 返回）。'
            ask mib 'TCP 缓冲上限（MiB）'
            [[ $mib != 0 ]] || return 0
            [[ $mib =~ ^[1-9][0-9]{0,3}$ && $mib -le 2047 ]] || { ui_feedback '请输入 1–2047 之间的整数 MiB'; return 0; } ;;
        restore)
            if [[ ! -e $prev && ! -L $prev ]]; then ui_feedback '尚未保存原始 TCP 缓冲值。'; return 0; fi ;;
        *) die '未知的 TCP 缓冲操作' ;;
    esac
    root=$(tuning_root)
    conf=${root}etc/sysctl.d
    file=$conf/99-zz-xray-buffer.conf
    base=$conf/99-xray.conf
    [[ -d $conf && -w $conf && ! -L $file && ! -L $prev && ! -L $STATE_DIR ]] ||
        die "配置路径异常或不可写，保留当前设置"
    tuning_snapshot "$root" tcp >"$WORK/tcp.before" || die "无法核对当前网络配置"
    if [[ $action == preset ]]; then
        [[ -e $base ]] || die '尚未建立受管队列，请先执行一键自动调优。'
        old=$(tuning_queue_plan "$root" "$depth" "$WORK" "$base" preset) ||
            die '队列配置有自定义项、外部冲突、权限问题或与运行值不同，未切档。请先查看详细参数。'
    fi
    for key in "$rk" "$wk"; do
        tuning_can_write "$root" "$key" || die "内核不支持或无法写入 $key"
        for f in "${root}etc/sysctl.conf" "$root"{etc,run,usr/local/lib,usr/lib,lib}/sysctl.d/*.conf; do
            [[ $f != "$file" && -f $f ]] || continue
            v=$(tuning_setting "$key" "$f") || die "无法检查 $f"
            [[ -z $v ]] || die "已有自定义参数 $key，保留 $f"
        done
    done
    if ! r=$(tuning_read "$rk") || ! w=$(tuning_read "$wk"); then die "无法读取系统 TCP 缓冲值"; fi
    if ! r=$(tuning_tcp_triple "$r") || ! w=$(tuning_tcp_triple "$w"); then die "系统 TCP 缓冲格式异常"; fi
    if [[ -e $prev ]]; then
        [[ -f $prev && $(stat -c %s -- "$prev") -le 256 ]] || die "原始 TCP 缓冲备份异常"
        mapfile -t saved <"$prev"
        if [[ ${#saved[@]} != 2 ]] || ! oldr=$(tuning_tcp_triple "${saved[0]}") ||
           ! oldw=$(tuning_tcp_triple "${saved[1]}"); then die "原始 TCP 缓冲备份异常"; fi
    fi
    if [[ -e $file ]]; then
        if [[ ! -f $file || $(stat -c '%u:%h:%a' -- "$file") != "$EUID:1:6"[04][04] ]] ||
           ! cmp -s "$file" <(printf '# xray-manager\n%s = %s\n%s = %s\n' "$rk" "$r" "$wk" "$w"); then
            die "已有自定义缓冲文件或与实时参数不一致，保留 $file"
        fi
        [[ -n $oldr ]] || die "已有缓冲文件但缺少首次调节前的备份，保留当前设置"
        cp -- "$file" "$WORK/buffer.old" || die '无法暂存现有 TCP 配置'
        mode=$(stat -c %a "$file")
    fi
    if [[ $action == restore ]]; then
        nr=$oldr; nw=$oldw
        log '恢复首次调节前的收发参数，并移除受管 TCP 缓冲文件和原值记录。'
    else
        if ! nr=$(tuning_tcp_triple "${r% *} $((mib*1048576))") ||
           ! nw=$(tuning_tcp_triple "${w% *} $((mib*1048576))"); then die "所选上限小于内核默认缓冲值"; fi
        if [[ $r == "$nr" && $w == "$nw" && -f $file ]]; then
            tcp_changed=0
            if [[ $old == "$depth" ]]; then
                ui_feedback "${level:+当前为 $level 档，}TCP 收发各 $mib MiB，无需更改。"
                return 0
            fi
        fi
        printf '# xray-manager\n%s = %s\n%s = %s\n' "$rk" "$nr" "$wk" "$nw" >"$WORK/manual.buffer"
    fi
    if [[ $action == preset ]]; then
        ui_title "切换到 $level 档"
        if [[ $old != "$depth" ]]; then ui_row '三项队列上限' "$old → $depth"; fi
        if ((tcp_changed)); then
            ui_row 'TCP 接收上限' "$(tuning_mib "$r") → $mib MiB"
            ui_row 'TCP 发送上限' "$(tuning_mib "$w") → $mib MiB"
            if [[ ! -e $file ]]; then ui_row '持久化' '新建 TCP 缓冲配置'; fi
        fi
        log '  影响全机，高档位在高并发时可能占用更多内存。'
    else
        ui_row 'TCP 接收' "$r → $nr" '字节'
        ui_row 'TCP 发送' "$w → $nw" '字节'
    fi
    yesno "确认立即应用并保存上述变更？" n || { ui_feedback '已取消，网络参数未修改。'; return 0; }
    ui_report
    lock_manager || die '无法取得管理锁'
    tuning_snapshot "$root" tcp >"$WORK/tcp.after" || die "无法核对当前网络配置"
    cmp -s "$WORK/tcp.before" "$WORK/tcp.after" || die "确认期间网络参数或配置已改变，请重新确认"
    cb_before edit system || die '网络参数备份失败，未修改'
    if [[ ! -e $prev ]]; then
        mkdir -p "$STATE_DIR"
        printf '%s\n%s\n' "$r" "$w" >"$WORK/tcp.initial"
        tuning_publish "$WORK/tcp.initial" "$prev" 0600 || die "无法保存首次调节前的原始值"
        created=1
    fi
    if { [[ $r == "$nr" ]] || tuning_set "$rk" "$nr"; } &&
       { [[ $w == "$nw" ]] || tuning_set "$wk" "$nw"; } &&
       { (( !tcp_changed )) || tuning_manual_persist "$action" "$WORK/manual.buffer" "$file" "$mode"; }; then
        published=$tcp_changed
        if [[ $action == restore ]]; then
            rm -f -- "$prev" || die "已恢复原始缓冲值，但未能移除 $prev"
            log "已恢复原始 TCP 缓冲值。"
            return 0
        elif [[ $action == set ]]; then
            log "已应用并持久化 $mib MiB 上限，原值保存在 $prev"
            return 0
        elif [[ $old == "$depth" ]] || tuning_queue_apply "$root" "$depth" "$WORK" "$base" "$old" preset; then
            log "  已保存 $level 档，三项队列各 $depth，TCP 收发各 $mib MiB。"
            return 0
        fi
    fi
    # 第二组写入失败时，仅撤销本次已写入且未被第三方改变的值。
    if ((published)); then
        if ! cmp -s "$file" "$WORK/manual.buffer"; then log "请核对 $file"
        elif [[ -f $WORK/buffer.old ]]; then xm_install "$WORK/buffer.old" "$file" "$mode" || log "请核对 $file"
        else rm -f -- "$file" || log "请核对 $file"; fi
    fi
    if [[ $r != "$nr" && $(tuning_read "$rk") == "$nr" ]]; then tuning_set "$rk" "$r" || log "请核对 $rk"; fi
    if [[ $w != "$nw" && $(tuning_read "$wk") == "$nw" ]]; then tuning_set "$wk" "$w" || log "请核对 $wk"; fi
    if ((created)) && [[ ! -e $file && $(tuning_read "$rk") == "$r" && $(tuning_read "$wk") == "$w" ]] &&
       cmp -s "$prev" "$WORK/tcp.initial"; then rm -f -- "$prev"; fi
    die "调整未完成，请核对队列和 TCP 缓冲值。"
)

# 内核已接受并回读一致才可写入持久文件；不执行 sysctl --system。
tuning_set() {
    if [[ $1 == net.core.default_qdisc && $2 == fq ]]; then
        local current
        current=$(tuning_read "$1") && [[ -n $current && $current != cake ]] || return 1
    fi
    sysctl -q -w "$1=$2" >/dev/null 2>&1 && [[ $(tuning_read "$1") == "$2" ]]
}
tuning_publish() (
    local src=$1 dst=$2 mode=$3 tmp
    tmp=$(mktemp "$dst.new.XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    install -m "$mode" "$src" "$tmp" && ln -T -- "$tmp" "$dst"
)
tuning_can_write() {
    local root=$1 k=$2
    [[ -w ${root}proc/sys/${k//.//} ]]
}

# 仅对受管模板操作。自动上调时，省略的网络参数必须由外部提供。
# 明确手选档位时，允许原模板因内核特性或已有设置而省略非队列项。
tuning_queue_plan() {
    local root=$1 depth=$2 dir=$3 file=$4 old key f v want
    local -a others=()
    [[ -f $file && ! -L $file && $(stat -c '%u:%h:%a' -- "$file") == "$EUID:1:6"[04][04] ]] || return 1
    old=$(tuning_setting net.core.somaxconn "$file") || return 1
    [[ $old =~ ^(4096|8192|16384|32768|65536)$ ]] || return 1
    [[ ${5:-} == preset || $old -lt $depth ]] || return 1
    for f in "$root"etc/sysctl.conf "$root"{etc,run,usr/local/lib,usr/lib,lib}/sysctl.d/*.conf; do
        if [[ -f $f && $f != "$file" ]]; then others+=("$f"); fi
    done
    : >"$dir/queue.old" || return 1
    while read -r key _ want; do
        case $key in
            fs.*) grep -Fq "$key " "$file" || continue ;;
            net.core.default_qdisc|net.ipv4.tcp_congestion_control|net.ipv4.tcp_fastopen)
                if ! grep -Fq "$key " "$file"; then
                    if [[ ${5:-} == preset ]]; then continue; fi
                    v=$(tuning_setting "$key" "${others[@]}") || return 1
                    [[ $v == "$want" && $(tuning_read "$key") == "$want" ]] || return 1
                    continue
                fi ;;
            *)
                tuning_can_write "$root" "$key" && [[ $(tuning_read "$key") == "$old" ]] || return 1
                v=$(tuning_setting "$key" "${others[@]}") && [[ -z $v ]] || return 1 ;;
        esac
        printf '%s = %s\n' "$key" "$want" >>"$dir/queue.old" || return 1
    done < <(tuning_render "$old")
    cmp -s "$file" "$dir/queue.old" || return 1
    awk -v n="$depth" '$1=="net.core.somaxconn" || $1=="net.core.netdev_max_backlog" || $1=="net.ipv4.tcp_max_syn_backlog" {$3=n} 1' \
        "$dir/queue.old" >"$dir/queue.new" || return 1
    printf '%s\n' "$old"
}

tuning_queue_apply() {
    local root=$1 depth=$2 dir=$3 file=$4 old=$5 key mode
    local -a updated_queues=()
    [[ $(tuning_queue_plan "$root" "$depth" "$dir" "$file" "${6:-}") == "$old" ]] || return 1
    mode=$(stat -c %a -- "$file") || return 1
    for key in net.core.somaxconn net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog; do
        if [[ $(tuning_read "$key") != "$old" ]] || ! tuning_set "$key" "$depth"; then break; fi
        updated_queues+=("$key")
    done
    if (( ${#updated_queues[@]} == 3 )) && cmp -s "$file" "$dir/queue.old" && xm_install "$dir/queue.new" "$file" "$mode"; then
        if [[ ${6:-} != preset ]]; then log "三项队列上限已同步调整并保存  $old → $depth"; fi
        return 0
    fi
    for key in "${updated_queues[@]}"; do
        if [[ $(tuning_read "$key") == "$depth" ]]; then tuning_set "$key" "$old" || log "请手动核对 $key"; fi
    done
    return 1
}

tuning_base_apply() {
    local root=$1 depth=$2 dir=$3 file=$4 key want old val failed=0
    local -A changed=() saved=()
    if [[ -n ${5:-} ]]; then tuning_queue_apply "$@"; return; fi
    if [[ -e $file || -L $file ]]; then log "保留已有 $file"; return 0; fi
    : >"$dir/base" || return 1
    while read -r key _ want; do
        # 仅恢复基础调优时，模板中的队列深度为 0，跳过这些项。
        if [[ $depth == 0 && $want == 0 ]]; then continue; fi
        if ! tuning_can_write "$root" "$key" || ! old=$(tuning_read "$key") || [[ -z $old ]]; then
            log "跳过 $key（缺少内核支持或只读）"; continue
        fi
        val=$(tuning_setting "$key" "$root"etc/sysctl.conf "$root"etc/sysctl.d/*.conf) || return 1
        if [[ -n $val || $old == cake ]]; then log "保留现有 $key"; continue; fi
        if [[ $want =~ ^[0-9]+$ && $old =~ ^[0-9]+$ ]] && ((old > want)); then
            log "保留更高的 $key = $old"; continue
        fi
        if [[ $old != "$want" ]]; then
            if ! tuning_set "$key" "$want"; then
                log "内核未接受 $key = $want，跳过"; failed=1; continue
            fi
            changed[$key]=$want
            saved[$key]=$old
        fi
        printf '%s = %s\n' "$key" "$want" >>"$dir/base" || return 1
    done < <(tuning_render "$depth")
    # 容器可能允许读取，却拒绝全部写入。仅有恰好相等的项目不应生成配置文件。
    if [[ ! -s $dir/base ]] || (( ${#changed[@]} == 0 )); then return "$failed"; fi
    if ! tuning_publish "$dir/base" "$file" 0644; then
        for key in "${!changed[@]}"; do
            if [[ $(tuning_read "$key") == "${changed[$key]}" ]]; then
                tuning_set "$key" "${saved[$key]}" || log "请手动核对 $key"
            fi
        done
        return 1
    fi
    log "已写入内核支持的参数 $file"
    return "$failed"
}

tuning_tcp_apply() {
    local root=$1 cap=$2 dir=$3 file=$4 prev=$STATE_DIR/tcp.original
    local rk=net.ipv4.tcp_rmem wk=net.ipv4.tcp_wmem key r w nr nw v created=0
    if [[ -e $file || -L $file ]]; then log "保留已有 $file"; return 0; fi
    for key in "$rk" "$wk"; do
        v=$(tuning_setting "$key" "$root"etc/sysctl.conf "$root"etc/sysctl.d/*.conf) || return 1
        if [[ -n $v ]] || ! tuning_can_write "$root" "$key"; then
            log "保留自定义或只读 TCP 缓冲设置"; return 0
        fi
    done
    r=$(tuning_read "$rk") && w=$(tuning_read "$wk") || return 1
    tuning_buffers "$r" "$w" "$cap" >"$dir/buffer" || return 1
    nr=$(tuning_setting "$rk" "$dir/buffer") && nw=$(tuning_setting "$wk" "$dir/buffer") || return 1
    if [[ $nr == "$r" && $nw == "$w" ]]; then log "现有 TCP 缓冲上限已满足目标"; return 0; fi
    if [[ -L $prev || ( -e $prev && ( ! -f $prev || ! -s $prev ) ) ]]; then log "原始缓冲备份异常，跳过调整"; return 1; fi
    if [[ ! -e $prev ]]; then
        mkdir -p "$STATE_DIR" || return 1
        printf '%s\n%s\n' "$r" "$w" >"$dir/original" || return 1
        tuning_publish "$dir/original" "$prev" 0600 || return 1
        created=1
    fi
    if { [[ $r == "$nr" ]] || tuning_set "$rk" "$nr"; } &&
       { [[ $w == "$nw" ]] || tuning_set "$wk" "$nw"; } && tuning_publish "$dir/buffer" "$file" 0644; then
        log "已配置 TCP 缓冲上限，原值保存在 $prev"
    else
        if [[ $r != "$nr" && $(tuning_read "$rk") == "$nr" ]]; then tuning_set "$rk" "$r" || log "请核对 $rk"; fi
        if [[ $w != "$nw" && $(tuning_read "$wk") == "$nw" ]]; then tuning_set "$wk" "$w" || log "请核对 $wk"; fi
        if ((created)) && [[ $(tuning_read "$rk") == "$r" && $(tuning_read "$wk") == "$w" ]] &&
            cmp -s "$dir/original" "$prev"; then rm -f -- "$prev"; fi
        return 1
    fi
}

profile_tuning_json() {
    local root
    root=$(tuning_root) || return 1
    profile_system_data export "${root}etc/sysctl.d" 3< <(tuning_render DEPTH)
}
profile_tuning_row() {
    local depth cap base
    read -r depth cap base < <(profile_system_data tuning 3<<<"$INITIAL_TUNING") || return 1
    if ((!base && !cap)); then ui_row 网络调优 '按初装文件跳过'; return; fi
    if ((depth)); then ui_row 基础调优 "BBR、fq、队列 $depth 和文件上限"
    elif ((base)); then ui_row 基础调优 'BBR、fq、TCP Fast Open 和文件上限，保留原队列'; fi
    if ((cap)); then ui_row TCP缓冲上限 "$cap MiB"; fi
    ui_row 网络调优 '保留已有设置和更高上限'
}
# 整机重装时缺少受管文件可能是用户明确跳过了该组，不能自动补齐。
# 交互式勾选调优仍由安装向导直接调用 tuning_prompt。
tuning_deploy() {
    if [[ ${INITIAL_READY:-0} == 1 ]]; then tuning_prompt auto
    else log '保留现有网络调优设置。'; fi
}
tuning_prompt() {
    (
        local root dir conf mem cores cap depth key writable=0 def=n old='' failed=0 custom=0 base=1
        if [[ ${1:-} == auto && ${INITIAL_READY:-0} == 1 && -n ${INITIAL_TUNING:-} ]]; then
            read -r depth cap base < <(profile_system_data tuning 3<<<"$INITIAL_TUNING") || return 1
            if ((!base && !cap)); then log '已按初装文件跳过网络调优。'; return 0; fi
            custom=1
        fi
        root=$(tuning_root)
        conf=${root}etc/sysctl.d
        while read -r key _; do
            if ((writable == 0)) && tuning_can_write "$root" "$key"; then writable=1; fi
        done < <(tuning_render 4096; printf '%s\n' net.ipv4.tcp_rmem net.ipv4.tcp_wmem)
        if [[ ! -d $conf || ! -w $conf || $writable == 0 ]]; then
            log '无法写入系统网络参数，未执行调优。'; return 1
        fi
        dir=$(mktemp -d "$WORK/tuning.XXXXXXXX") || return 1
        trap 'rm -rf -- "$dir"' EXIT
        tuning_snapshot "$root" >"$dir/before" || { log '读取网络参数失败。'; return 1; }
        read -r mem cores <"$dir/before" || { log '读取主机配额失败。'; return 1; }
        if ((!custom)); then
            read -r cap depth < <(tuning_profile "$mem" "$cores") || { log '计算调优建议失败。'; return 1; }
        fi
        if [[ -e $conf/99-xray.conf && ${1:-} == auto ]]; then
            # 保留已有基础设置，允许独立补上初装文件明确指定的 TCP 上限。
            if ((!custom || !cap)) || [[ -e $conf/99-zz-xray-buffer.conf ]]; then
                log "保留已有调优设置。调整档位请用 5 → 4 → 6。"
                return 0
            fi
            base=0
        elif [[ -e $conf/99-xray.conf ]]; then
            old=$(tuning_queue_plan "$root" "$depth" "$dir" "$conf/99-xray.conf") || old=''
            if [[ -z $old && -e $conf/99-zz-xray-buffer.conf ]]; then
                if tuning_audit quiet; then
                    ui_feedback '当前值已达到本机建议，无需调整。'
                else
                    ui_feedback '已保留与建议不同的配置。选 2 核对，选 6 切换档位。'
                fi
                return 0
            fi
        fi
        ui_row '可用配额' "$mem MiB / $cores 核"
        if [[ -n $old ]]; then
            ui_row '三项队列上限' "$old → $depth"
            log '仅上调受管队列，保留拥塞控制、排队规则和文件句柄设置。'
        elif [[ ! -e $conf/99-xray.conf && $base == 1 ]]; then
            if ((depth)); then ui_row '建议设置' 'BBR / fq / TCP Fast Open' "队列 $depth"
            else ui_row '建议设置' 'BBR / fq / TCP Fast Open' '保留原队列'; fi
            log "同时检查文件句柄上限。影响本机全部连接，保留自定义项及更高上限。"
        fi
        if [[ ! -e $conf/99-zz-xray-buffer.conf && $cap != 0 ]]; then ui_row 'TCP 缓冲上限' "$cap MiB"; fi
        if [[ ${1:-} == install ]]; then def=y; fi
        if [[ ${1:-} != auto ]]; then
            yesno "按本机条件应用网络调优并持久化？" "$def" || { ui_feedback '已取消，网络参数未修改。'; return 0; }
            ui_report
            lock_manager || return 1
        fi
        tuning_snapshot "$root" >"$dir/after" || { log '复核网络参数失败，未修改。'; return 1; }
        cmp -s "$dir/before" "$dir/after" || { log "参数或资源配额已变化，请重新确认"; return 1; }
        cb_before edit system || { log '调优前备份失败，未修改网络参数'; return 1; }
        ((!base)) || tuning_base_apply "$root" "$depth" "$dir" "$conf/99-xray.conf" "$old" ||
            { log "基础调优未完整应用，请核对系统参数"; failed=1; }
        ((cap==0)) || tuning_tcp_apply "$root" "$cap" "$dir" "$conf/99-zz-xray-buffer.conf" ||
            { log "TCP 缓冲调优未完成，请核对当前值和原始备份"; failed=1; }
        return "$failed"
    ) || {
        case ${1:-} in
            auto|install) log '本次网络调优未完整执行，服务安装继续。请在 5 → 4 → 2 核对。' ;;
            *) return 1 ;;
        esac
    }
}

# fs.nr_open 约束单进程可设置的硬上限。服务实际软硬限制要按 PID 读取。
tuning_fd_limits() {
    local svc name pid worker line soft hard
    local -a cells=()
    [[ $(tuning_root) == / ]] && command -v systemctl >/dev/null || return 0
    for svc in xray nginx AdGuardHome bark-server; do
        pid=$(systemctl show "$svc" -p MainPID --value 2>/dev/null) || continue
        [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
        case $svc in
            xray) name='Xray' ;;
            AdGuardHome) name='AdGuard Home' ;;
            bark-server) name='Bark' ;;
            nginx)
                name='Nginx 主进程'
                for worker in $(cat "/proc/$pid/task/$pid/children" 2>/dev/null || :); do
                    [[ $worker =~ ^[1-9][0-9]*$ ]] || continue
                    if IFS= read -r -d '' line 2>/dev/null <"/proc/$worker/cmdline" && [[ $line == 'nginx: worker process'* ]]; then
                        pid=$worker; name='Nginx 工作进程'; break
                    fi
                done ;;
        esac
        if read -r soft hard < <(awk '/^Max open files / {print $4,$5}' "/proc/$pid/limits" 2>/dev/null); then
            cells+=("$name" "$pid" "$soft" "$hard")
        fi
    done
    if ((${#cells[@]})); then
        printf '\n'
        ui_table 4 '服务进程（抽样）' 'PID' '软限制' '硬限制' "${cells[@]}"
    fi
}

# 只读。实时值和落盘值符合目标（含更高的现有上限）时返回 0。
tuning_meets() {
    local k=$1 current=$2 goal=$3
    case $k in
        net.ipv4.tcp_rmem|net.ipv4.tcp_wmem)
            [[ $current =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] && (( ${current##* } >= goal )) ;;
        net.ipv4.tcp_fastopen)
            [[ $current =~ ^[0-9]+$ ]] && (( (current & 3) == 3 )) ;;
        net.ipv4.tcp_congestion_control|net.core.default_qdisc) [[ $current == "$goal" ]] ;;
        *) [[ $current =~ ^[0-9]+$ ]] && (( current >= goal )) ;;
    esac
}
tuning_audit() {
    local root conf mem cores cap depth file key expected actual saved rc=0 group
    local -a base_cells=() tcp_cells=()
    root=$(tuning_root)
    conf=${root}etc/sysctl.d
    if ! read -r mem cores < <(tuning_capacity "$root"); then log "无法判断可用资源"; return 1; fi
    read -r cap depth < <(tuning_profile "$mem" "$cores") || return 1
    if [[ ${1:-} != quiet ]]; then
        ui_row '可用配额' "$mem MiB / $cores 核"
        ui_row '参考值' "队列 $depth" "TCP 缓冲上限 $cap MiB"
    fi
    while read -r key _ expected; do
        case $key in
            net.ipv4.tcp_rmem|net.ipv4.tcp_wmem) file=$conf/99-zz-xray-buffer.conf; group=tcp ;;
            *) file=$conf/99-xray.conf; group=base ;;
        esac
        actual=$(tuning_read "$key") || actual=''
        saved=$(tuning_setting "$key" "$file") || saved=''
        if [[ -z $saved ]]; then
            saved=$(tuning_setting "$key" "$root"etc/sysctl.conf "$conf"/*.conf) || saved=''
        fi
        if { tuning_meets "$key" "$actual" "$expected" && tuning_meets "$key" "$saved" "$expected"; } ||
           [[ -z $saved && $actual =~ ^[0-9]+$ && $expected =~ ^[0-9]+$ && $actual -gt $expected &&
              $key != net.ipv4.tcp_fastopen ]]; then
            [[ ${1:-} == details ]] || continue
        else
            rc=1
        fi
        if [[ $key == fs.* && -z $saved ]]; then saved='系统值'; fi
        if [[ $group == tcp ]]; then
            tcp_cells+=("$key" "${actual:-不支持}" "${saved:-未设置}" "$expected")
        else
            base_cells+=("$key" "${actual:-不支持}" "${saved:-未设置}" "$expected")
        fi
    done < <(tuning_render "$depth"; printf 'net.ipv4.tcp_rmem = %s\nnet.ipv4.tcp_wmem = %s\n' "$((cap*1048576))" "$((cap*1048576))")
    if [[ ${1:-} == quiet ]]; then return "$rc"; fi
    # TCP 收发参数各含三个值，两组各自按内容计算列宽。
    if ((${#base_cells[@]})); then
        ui_table 4 '内核参数' '当前' '持久化' '参考' "${base_cells[@]}"
        if [[ ${1:-} == details ]]; then
            printf '  fs.nr_open 为单进程可设上限，fs.file-max 为全机上限。\n'
            printf '  两项参考值均为下限。系统值表示未在 /etc 的 sysctl 配置中指定。\n'
            tuning_fd_limits
            printf '\n'
        fi
    fi
    if ((${#tcp_cells[@]})); then
        ui_row 'TCP 缓冲值' '最小、默认、最大（字节），仅建议最大值'
        ui_table 4 'TCP 缓冲' '当前' '持久化' '建议' "${tcp_cells[@]}"
    fi
    if ((rc==0)); then log "网络参数符合本机参考值"
    elif [[ ${1:-} == details ]]; then ui_warn '有参数与本机参考值不同，请核对当前值与持久化设置。'; fi
    return "$rc"
}
