# 系统维护与主脚本共用管理锁；另持有原系统锁，避免与尚未切换的旧任务并发。
os_package_snapshot() {
    case $os_id in
        debian|ubuntu)
            LC_ALL=C dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' |
                awk -F '\t' '$3=="installed" {print $1 "\t" $2}' ;;
        *) LC_ALL=C rpm -qa --qf '%{NAME}.%{ARCH}\t%{VERSION}-%{RELEASE}\n' ;;
    esac
}
os_package_diff() {
    python3 -I - "$1" "$2" <<'PY_PACKAGES'
@@file tools/package_changes.py
PY_PACKAGES
}
os_environment() {
    local cmd
    local -a required=(flock tee grep sync date mkdir)
    os_id=$(awk -F= '$1=="ID" {gsub(/"/,"",$2); print $2; exit}' /etc/os-release) || return 1
    case $os_id in
        debian|ubuntu) required+=(apt-get) ;;
        almalinux|rocky|rhel) required+=(dnf) ;;
        centos) required+=(yum needs-restarting) ;;
        *) log "不支持的系统 $os_id"; return 1 ;;
    esac
    for cmd in "${required[@]}" "$os_reboot"; do
        command -v "$cmd" >/dev/null || { log "缺少命令 $cmd"; return 127; }
    done
    if [[ -e $os_log ]]; then [[ -f $os_log && ! -L $os_log && -w $os_log ]] || return 1; fi
    log "系统 $os_id，维护日志 $os_log"
    if [[ ! -x $AGH_BIN ]]; then log "未安装 AdGuard Home，跳过其更新"; fi
}
# 仅识别 Debian/Ubuntu 的普通 GRUB 默认项。不要把已安装的最大版本当成下次引导目标。
os_grub_default() {
    python3 -I - "$1" <<'PY'
@@file tools/os_grub_default.py
PY
}
# 内核目标和启动 ID 一起记录。同一次启动内尚未提交的请求可在下次维护重试。
os_boot_id() {
    local boot
    IFS= read -r boot </proc/sys/kernel/random/boot_id || return 1
    [[ $boot =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || return 1
    printf '%s\n' "$boot"
}
# 只读。输出一行供自检和维护预检使用。0 正常，2 需重启，1 无法安全自动重启。
os_kernel_check() {
    local distro running target file=$STATE_DIR/reboot.target record boot
    distro=$(awk -F= '$1=="ID" {gsub(/"/,"",$2);print $2;exit}' /etc/os-release) || return 1
    case $distro in debian|ubuntu) ;; *) return 0 ;; esac
    running=$(uname -r) || return 1
    if ! target=$(os_grub_default /); then
        printf '运行 %s，%s，暂不自动重启\n' "$running" "${target:-无法核验默认内核}"
        return 1
    fi
    printf '运行 %s，默认 %s' "$running" "$target"
    if [[ $running != "$target" ]]; then
        if ! dpkg --compare-versions "$target" gt "$running" ||
           [[ $(dpkg-query -W -f='${db:Status-Status}' "linux-image-$target" 2>/dev/null) != installed ]]; then
            printf '，引导目标未确认是已安装的更新内核，暂不自动重启\n'
            return 1
        fi
        if [[ -L $file || ( -e $file && ! -f $file ) ]]; then
            printf '，重启记录异常，暂停重试\n'
            return 1
        fi
        if [[ -f $file ]]; then
            record=$(<"$file") || return 1
            if [[ ! $record =~ ^([0-9][A-Za-z0-9.+_~-]{1,120})(\ ([a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12})\ (prepared|submitted))?$ ]]; then
                printf '，重启记录格式异常，暂停重试\n'; return 1
            fi
            if [[ ${BASH_REMATCH[1]} == "$target" ]]; then
                boot=$(os_boot_id) || return 1
                if [[ $record == "$target $boot submitted" ]]; then
                    printf '，重启请求已提交，尚未重新启动，暂停重试\n'; return 1
                elif [[ $record != "$target $boot prepared" ]]; then
                    # 包括仅含版本号的原记录，无法证明尚未提交时保留防循环保护。
                    printf '，相同目标内核尚未生效，暂停重试\n'; return 1
                fi
                printf '，上次重启请求未确认提交'
            fi
        fi
        # 调用端在子 shell 之外执行本函数时使用该值登记防循环标记。
        os_kernel_target=$target
        printf '，待重启加载新内核\n'
        return 2
    fi
    if [[ -f /var/run/reboot-required ]]; then printf '，系统已标记需要重启\n'; return 2; fi
    printf '，无需重启\n'
}
os_reboot_arm() {
    local target=${os_kernel_target:-} boot
    [[ -n $target ]] || return 0
    [[ $(os_grub_default /) == "$target" && -d $STATE_DIR && ! -L $STATE_DIR ]] || return 1
    boot=$(os_boot_id) || return 1
    printf '%s %s prepared\n' "$target" "$boot" >"$WORK/reboot.target" &&
        xm_install "$WORK/reboot.target" "$STATE_DIR/reboot.target" 0600
}
os_reboot_finish() {
    local file=$STATE_DIR/reboot.target
    [[ -n ${os_kernel_target:-} ]] || return 0
    [[ -f $file && ! -L $file ]] && cmp -s "$WORK/reboot.target" "$file" || return 1
    if [[ $1 == cancel ]]; then
        rm -f -- "$file"
    else
        sed 's/ prepared$/ submitted/' "$WORK/reboot.target" >"$WORK/reboot.sent" &&
            xm_install "$WORK/reboot.sent" "$file" 0600
    fi
}
os_submit_reboot() {
    local rc=0 os_reboot_rc=''
    os_job_step '提交系统重启请求' "$os_reboot" || rc=$?
    if ((rc)) && [[ $os_reboot_rc == 0 ]]; then
        log '系统重启已提交，写入维护日志失败'
        rc=0
    fi
    if ((rc)); then
        os_reboot_finish cancel || log '未清除重启准备记录，请检查内核状态'
        return "$rc"
    fi
    os_reboot_finish submitted || log '未确认重启记录，重启后请检查内核状态'
    return "$rc"
}
run_os_check() {
    local os_id os_reboot=/usr/sbin/reboot os_log=/root/log/system.log
    os_environment || return $?
    if [[ -x $AGH_BIN ]]; then agh_update_layout || return 1; fi
    local rc=0 msg
    case $os_id in
        debian|ubuntu) log '清理策略  仅清理 APT 下载缓存，保留旧内核和自动安装的依赖' ;;
    esac
    msg=$(os_kernel_check) || rc=$?
    if [[ -n $msg ]]; then log "$msg"; fi
    if ((rc!=0 && rc!=2)); then return 1; fi
    log '只读检查通过，未执行更新、清理、发送通知或重启。'
}

# 限于已知步骤名称和状态，绝不把包管理器输出、命令行或环境变量送到推送服务。
os_job_step() {
    local -a codes
    os_stage=$1
    shift
    log "[$(TZ=Asia/Shanghai date '+%F %T')] 开始 $os_stage"
    if "$@" 8>&- 9>&- 2>&1 | tee -a "$os_log" >/dev/null; then
        log "[$(TZ=Asia/Shanghai date '+%F %T')] 完成 $os_stage"
        return 0
    else
        codes=("${PIPESTATUS[@]}")
    fi
    log "[$(TZ=Asia/Shanghai date '+%F %T')] $os_stage 异常（命令 ${codes[0]}，日志 ${codes[1]}）"
    # tee 失败时区分系统调用本身的状态，避免重复提交已受理的重启。
    if [[ $os_stage == 提交系统重启请求 ]]; then os_reboot_rc=${codes[0]}; fi
    if ((codes[1])); then os_stage='记录维护日志'; return "${codes[1]}"; fi
    return "${codes[0]}"
}
os_rpm_probe() {
    local output rc
    os_stage='判断 RPM 系统是否需重启'
    if output=$(LC_ALL=C "$@" 8>&- 9>&- 2>&1); then rc=0; else rc=$?; fi
    printf '%s\n' "$output" >>"$os_log" || return 1
    case $rc in
        0) os_pending=0 ;;
        1)
            if LC_ALL=C grep -Eiq '^[[:space:]]*(a )?reboot (is )?required([[:space:]]+to fully utilize these updates)?[.!]?[[:space:]]*$' <<<"$output"; then
                os_pending=1
            else log '重启检查没有明确结论，保留运行状态'; return 1; fi ;;
        *) return "$rc" ;;
    esac
}
# 安装包在 root 私有目录校验，原子替换发生在程序所在目录，数据目录可单独挂载。
agh_update_layout() {
    local dir owner=$AGH_USER:$AGH_GROUP
    agh_user_valid || { log 'AdGuard Home 服务账号异常'; return 1; }
    agh_binary_valid "$AGH_BIN" && [[ $(realpath -e -- "$AGH_BIN") == "$AGH_BIN" &&
        $(stat -c '%u:%a' -- "${AGH_BIN%/*}") =~ ^0:[0-7][0145][0145]$ ]] ||
        { log 'AdGuard Home 程序或安装目录权限异常'; return 1; }
    agh_config_safe && [[ $(stat -c '%U:%G:%a' -- "$AGH_CONF") == "$owner:600" ]] ||
        { log 'AdGuard Home 配置文件或权限异常'; return 1; }
    for dir in "${AGH_CONF%/*}" "$AGH_WORK"; do
        [[ -d $dir && $dir != / && $(realpath -e -- "$dir") == "$dir" &&
           $(stat -c '%U:%G:%a' -- "$dir") == "$owner:700" ]] ||
            { log "AdGuard Home 目录或权限异常  $dir"; return 1; }
    done
    runuser -u "$AGH_USER" -- sh -c '
        [ -x "$1" ] && [ ! -w "$1" ] && [ ! -w "${1%/*}" ] &&
        [ -r "$2" ] && [ -w "$2" ] && [ -w "${2%/*}" ] && [ -x "$3" ] && [ -w "$3" ]
    ' sh "$AGH_BIN" "$AGH_CONF" "$AGH_WORK" || { log 'AdGuard Home 服务账号实际访问权限异常'; return 1; }
}
agh_update_state() {
    if systemctl is-active --quiet AdGuardHome; then printf active
    elif [[ $(systemctl show -p ActiveState --value AdGuardHome) == inactive ]]; then printf inactive
    else return 1; fi
}
# 更新由受管脚本下载和校验，服务账号无权修改 /usr/local/bin。
agh_update_checked() (
    local state=$1 revision installed dir
    revision=$(ri_agh_revision) || return 1
    [[ $revision == "$state "* ]] || die 'AdGuard Home 状态已变化，取消更新'
    installed=$(ri_agh_version "$AGH_BIN") || return 1
    dir=$(mktemp -d "$WORK/agh-update.XXXXXXXX") || return 1
    trap '[[ $dir == "$WORK"/agh-update.???????? ]] && rm -rf -- "$dir"' EXIT
    (AGH_BIN=$dir/AdGuardHome WORK=$dir agh_fetch "$installed") || return 1
    [[ -f $dir/AdGuardHome ]] || return 0
    agh_check_as_user "$dir/AdGuardHome" "$AGH_CONF" || return 1
    agh_publish_candidate "$dir/AdGuardHome" "$revision"
)
# 共用更新流程。调用端决定启用的项目、通知时机，以及是否提交整机重启。
os_update_agh() {
    local a0 a1 old='' new=''
    if [[ -n ${AGH_UNIT:-} ]] && ! (agh_guard_unit); then os_stage='核对 AdGuard Home 服务'; return 1; fi
    a0=$(notify_hash "$AGH_BIN") || a0=''
    if [[ -x $AGH_BIN && ! -L $AGH_BIN ]]; then old=$(ri_agh_version "$AGH_BIN" 2>/dev/null) || old=''; fi
    os_job_step '更新 AdGuard Home' agh_update_checked "$1" || return $?
    a1=$(notify_hash "$AGH_BIN") || a1=''
    if [[ $a1 == missing ]]; then os_stage='检查 AdGuard Home 程序'; return 1
    elif [[ -z $a0 || -z $a1 ]]; then os_agh_result='AGH 检查完成'
    elif [[ $a0 == "$a1" ]]; then agh_kind=unchanged; os_agh_result='AGH 无变化'
    else
        new=$(ri_agh_version "$AGH_BIN" 2>/dev/null) || new=''
        agh_kind=version
        agh_delta=$(xm_updated "$old" "$new")
        os_agh_result="AGH $agh_delta"
        agh_delta=${agh_delta#已更新 }
    fi
}
os_update_packages() {
    local p0=$WORK/packages.before p1=$WORK/packages.after diff=$WORK/packages.diff kernel_rc=0 count
    os_package_rows=''
    os_package_snapshot >"$p0" || p0=''
    case $os_id in
        debian|ubuntu)
            export DEBIAN_FRONTEND=noninteractive
            os_job_step '更新 APT 索引' apt-get -o APT::Update::Error-Mode=any update -y || return $?
            os_job_step '升级软件包' apt-get -y --no-auto-remove --no-remove -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold --with-new-pkgs upgrade || return $?
            os_job_step '清理 APT 缓存' apt-get clean || return $?
            os_stage='检查默认内核和引导文件'
            os_kernel_target=''
            os_kernel_check || kernel_rc=$?
            case $kernel_rc in
                0|2)
                    if [[ -z $os_kernel_target && -f $STATE_DIR/reboot.target && ! -L $STATE_DIR/reboot.target ]]; then
                        rm -f -- "$STATE_DIR/reboot.target" || return 1
                    fi
                    if ((kernel_rc==2)); then os_pending=1; fi ;;
                *) return 1 ;;
            esac ;;
        almalinux|rocky|rhel)
            os_job_step '升级软件包' dnf upgrade -y || return $?
            os_job_step '清理旧内核' dnf remove --oldinstallonly --setopt installonly_limit=2 -y || return $?
            os_rpm_probe dnf needs-restarting -r || return $? ;;
        centos)
            os_job_step '升级软件包' yum update -y || return $?
            if command -v package-cleanup >/dev/null; then
                os_job_step '清理旧内核' package-cleanup --oldkernels --count=2 -y || return $?
            fi
            os_rpm_probe needs-restarting -r || return $? ;;
    esac
    if ! os_package_snapshot >"$p1" || [[ -z $p0 ]] || ! os_package_diff "$p0" "$p1" >"$diff"; then
        os_kind=note; os_changes='软件包维护完成，版本清单不可用'
    elif [[ ! -s $diff ]]; then
        os_kind=unchanged; os_changes='软件包无变化'
    else
        count=$(wc -l <"$diff")
        log "软件包变更 $count 项"
        cat "$diff"
        os_package_rows=$(awk 'NR<=5 {print (length($0)>196 ? substr($0,1,195)"…" : $0)}' "$diff")
        if ((count>5)); then os_package_rows+=$'\n'"另有 $((count-5)) 项，详见系统日志"; fi
        os_kind=packages
        os_changes="软件包变更 $count 项，${os_package_rows//$'\n'/、}"
    fi
    if [[ -n ${os_kernel_target:-} ]]; then os_kind=note; os_changes+="，待加载内核 $os_kernel_target"; fi
}

# 补齐缺失配置，自动调优只上调队列，手选档位可升降，不覆盖手工设置。锁只在确认后持有。
tuning_root() { printf '/'; }
