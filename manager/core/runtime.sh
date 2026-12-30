log() { printf '%s\n' "$*" >&2; }
die() { log "错误：$*"; exit 1; }
# 成功时只保留不同的警告。失败返回原退出码，原命令的详细输出可用 --verbose。
run_checked() {
    local title=$1 capture_log rc=0 line
    shift
    capture_log=$(mktemp "${WORK:-/var/tmp}/check.XXXXXXXX") || return 1
    "$@" >"$capture_log" 2>&1 || rc=$?
    if ((rc)); then
        log "$title 失败（$rc）"
        if ((${VERBOSE:-0})); then cat "$capture_log" >&2; else tail -10 "$capture_log" >&2; fi
    elif ((${VERBOSE:-0})); then cat "$capture_log" >&2
    else
        while IFS= read -r line; do
            if [[ ${QUIET_REALITY:-0} == 1 && $line == '提示 REALITY 使用独立的非 443 端口'* ]]; then continue; fi
            if [[ -d ${WORK:-} ]]; then
                if grep -Fxq -- "$line" "$WORK/shown.warnings" 2>/dev/null; then continue; fi
                printf '%s\n' "$line" >> "$WORK/shown.warnings"
            fi
            log "$line"
        done < <(awk '/^warning: logrotate in debug mode does nothing/ {next}
        /\[Warning\]|nginx: \[warn\]|^warning:|^error:|^W: / {
             sub(/^.*\[Warning\] /,"")
             if(/REALITY: Listening on non-443/) $0="REALITY 使用独立的非 443 端口，存在更高的封锁风险。"
             if(!seen[$0]++) print "提示 " $0
        }' "$capture_log")
    fi
    rm -f -- "$capture_log"
    return "$rc"
}
# 同一次操作内共享已成功刷新的索引，失败不留下成功标记。
apt_refresh() {
    [[ ! -e $WORK/apt-ready ]] || return 0
    log '刷新软件包索引'
    DEBIAN_FRONTEND=noninteractive run_checked '刷新软件包索引' apt-get update || return $?
    : > "$WORK/apt-ready"
}
xray_check() {
    XRAY_LOCATION_ASSET="${3:-$SHARE}" run_checked 'Xray 配置校验' "$1" run -test -confdir "$2"
}
nginx_check() { run_checked 'Nginx 配置校验' nginx -t "$@"; }
ask() {
    local name=$1 label=$2 value='' def=${!1-}
    if [[ ${3-} == secret ]]; then
        read -r -s -p "$(ui_prompt "$label" 回车保留当前值)" value || die "输入已结束"
        log ""
    else
        read -r -p "$(ui_prompt "$label" "$def")" value || die "输入已结束"
    fi
    printf -v "$name" '%s' "${value:-$def}"
}
yesno() {
    local ans='' def=${2:-n} choices=y/N REPLY
    if [[ $def == [yY] ]]; then choices=Y/n; fi
    while :; do
        if [[ -t 0 ]]; then
            ui_prompt "$1" "$choices"
            ui_key || die "输入已结束"
            case $REPLY in esc) ans=n ;; ''|[yYnN]) ans=$REPLY ;; *) printf '\n'; continue ;; esac
            printf '%s\n' "$ans"
        else read -r -p "$(ui_prompt "$1" "$choices")" ans || die "输入已结束"; fi
        case ${ans:-$def} in y|Y) return 0;; n|N) return 1;; esac
    done
}
need() { command -v "$1" >/dev/null || die "缺少 $1，请先安装依赖"; }
validate_domain() {
    local LC_ALL=C
    [[ ${#DOMAIN} -le 253 && $DOMAIN =~ ^([[:alnum:]]([[:alnum:]-]{0,61}[[:alnum:]])?\.)+[a-zA-Z]{2,63}$ ]] ||
        die '请输入有效域名，非 ASCII 标签请先转换为 Punycode。'
}
# 变量白名单。参数文件只作为数据读取，绝不 source。
