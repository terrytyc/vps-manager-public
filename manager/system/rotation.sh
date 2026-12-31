render_job_rotation() {
    # 旧模板只用于逐字识别历史规则，发布和恢复均使用当前规则。
    case ${1:-current} in
        weekly)
            cat <<'EOF'
@@file templates/render_job_rotation_weekly.conf
EOF
            return ;;
        legacy)
            render_job_rotation weekly | sed '2c\/root/log/cron_xray.log /root/log/acme.log /root/log/cron_os_update.log {'
            return ;;
        current) ;;
        *) return 1 ;;
    esac
    cat <<'EOF'
@@file templates/render_job_rotation.conf
EOF
}
job_rotation_version() {
    local version
    [[ ! -L $1 ]] || return 1
    if [[ ! -e $1 ]]; then echo missing; return 0; fi
    [[ -f $1 ]] || return 1
    for version in current weekly legacy; do
        if render_job_rotation "$version" | cmp -s - "$1"; then echo "$version"; return 0; fi
    done
    echo custom
}

# Debian 13 每日触发一次。只读当前文件元数据，刚越过阈值的文件允许等到下一轮。
job_rotation_status() {
    local rule=${ROTATE%/*}/xray_manager_jobs
    if [[ ! -f $rule || -L $rule ]] || ! cmp -s "$rule" <(render_job_rotation); then
        echo '维护日志轮转缺失或与标准规则不一致，请核对后修复。'; return 1
    fi
    job_rotation_runtime
}
job_rotation_runtime() {
    local file name meta bytes modified last now triggered queued=0 total=0 when='尚无触发记录'
    if ! systemctl is-active --quiet logrotate.timer || ! service_autostart_enabled logrotate.timer; then
        echo 'logrotate.timer 未运行或未设置持久自启。'; return 1
    fi
    if [[ $(systemctl show -p Result --value logrotate.service) != success ]]; then
        echo '上次日志轮转失败或无法读取结果。'; return 1
    fi
    triggered=$(LC_ALL=C TZ=UTC systemctl show -p LastTriggerUSec --value logrotate.timer) ||
        { echo '无法读取日志轮转时间。'; return 1; }
    now=$(date +%s) || return 1
    last=0
    if [[ $triggered && $triggered != n/a ]]; then
        last=$(LC_ALL=C TZ=UTC date -d "$triggered" +%s 2>/dev/null) ||
            { echo '无法解析上次日志轮转时间。'; return 1; }
        if ((now-last>172800)); then echo '日志轮转定时器已超过 48 小时未触发。'; return 1; fi
        when=$(TZ=Asia/Shanghai date -d "@$last" '+上次触发 %F %R（北京时间）') || return 1
    fi
    for name in maintenance.log update.log system.log acme.log; do
        file=$LOG_LINK_DIR/$name
        [[ -e $file || -L $file ]] || continue
        if [[ ! -f $file || -L $file ]] || ! meta=$(stat -c '%s %Y' "$file"); then
            echo "$name 路径异常或无法读取大小。"; return 1
        fi
        read -r bytes modified <<<"$meta"
        total=$((total+bytes))
        if ((bytes>=4194304)); then
            # 触发和实际执行可能相隔数秒。执行中及刚写入的新数据只计为待轮转。
            if ((modified<last && now-last>60)) && ! systemctl is-active --quiet logrotate.service; then
                echo "$name 上次轮转前已达到 4 MiB，仍未轮转。"; return 1
            fi
            queued=$((queued+1))
        fi
    done
    printf '维护日志共 %d KiB，待轮转 %d 个，%s\n' "$(((total+1023)/1024))" "$queued" "$when"
}
