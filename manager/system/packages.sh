require_apt_system() {
    local os
    os=$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' /etc/os-release)
    case "$os" in
        debian|ubuntu) need apt-get ;;
        *) die "自动安装适配 Debian 13，其他系统请先手工准备依赖" ;;
    esac
}

# 新机在读取初装文件、探测本机地址和检查 HTTPS 目标之前需要这些工具。
# 仅供交互菜单和 --deploy 使用。服务、计划任务及各模式专属依赖仍由正式安装处理。
INITIAL_APT_DIR=''
first_run_dependencies() {
    [[ ! -e $STATE_DIR/settings.json && ! -L $STATE_DIR/settings.json ]] || return 0
    if [[ ! -t 0 || ! -t 1 ]]; then
        [[ $1 == deploy && -f $INITIAL_FILE && ! -L $INITIAL_FILE && -s $INITIAL_FILE ]] || return 0
    fi
    local cmd
    local -a pkgs=()
    for cmd in python3 jq curl openssl; do
        command -v "$cmd" >/dev/null || pkgs+=("$cmd")
    done
    command -v flock >/dev/null || pkgs+=(util-linux)
    if ! command -v ip >/dev/null || ! command -v ss >/dev/null; then pkgs+=(iproute2); fi
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || pkgs+=(ca-certificates)
    ((${#pkgs[@]})) || return 0
    require_apt_system
    log "首次运行，补齐管理工具：${pkgs[*]}"
    apt_refresh </dev/null || die '无法刷新软件包索引，请检查网络与软件源后重试。'
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run_checked '安装管理工具' \
        apt-get install -y --no-remove --no-install-recommends "${pkgs[@]}" </dev/null ||
        die '管理工具安装失败，请检查软件源后重试。'
    for cmd in python3 jq curl openssl flock ip ss; do need "$cmd"; done
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || die '系统 CA 证书包不可用，请检查 ca-certificates。'
    INITIAL_APT_DIR=$WORK
}
dependencies() {
    local -a pkgs=(jq curl ca-certificates tar unzip openssl cron util-linux iproute2 logrotate qrencode python3 python3-yaml)
    if ! is_light; then pkgs+=(nginx); fi
    if ! is_light || [[ ${LIGHT_AGH:-0} == 1 ]]; then pkgs+=(apache2-utils acl); fi
    require_apt_system
    export DEBIAN_FRONTEND=noninteractive
    # 菜单操作各有独立工作目录。启动时刷新的索引只转交给首次安装，不影响后续维护。
    if [[ -n $INITIAL_APT_DIR && -f $INITIAL_APT_DIR/apt-ready && ! -e $WORK/apt-ready ]]; then
        mv -fT "$INITIAL_APT_DIR/apt-ready" "$WORK/apt-ready"
    fi
    apt_refresh
    log "安装基础工具"
    NEEDRESTART_MODE=l run_checked "安装基础工具" apt-get install -y "${pkgs[@]}"
}
bootstrap() {
    local cmd miss=0
    if ! is_light && ! command -v nginx >/dev/null; then miss=1; fi
    for cmd in curl tar unzip jq openssl crontab flock ss logrotate qrencode python3; do
        if ! command -v "$cmd" >/dev/null; then miss=1; break; fi
    done
    if ! python3 -c 'import yaml' >/dev/null 2>&1; then miss=1; fi
    if ((miss)); then dependencies; fi
    if [[ -z ${handover:-} ]]; then STAGE='' install_candidate_check; fi
    install -d -m 755 "$BASE" "$SHARE"
    if ! is_light; then install -d -m 755 /etc/nginx/conf.d; fi
    install -d -m 700 "$STATE_DIR"
    maintain bootstrap
}
ensure_service_account() {
    if ! getent group xray >/dev/null; then groupadd --system xray; fi
    if ! id -u xray >/dev/null 2>&1; then useradd -r -g xray -s /usr/sbin/nologin -d /nonexistent xray; fi
    install -d -o xray -g xray -m 750 "$LOGDIR"
    local f
    for f in "$LOGDIR/access.log" "$LOGDIR/error.log"; do
        touch "$f"; chown xray:xray "$f"; chmod 640 "$f"
    done
}
