dependencies() {
    local -a pkgs=(jq curl ca-certificates tar unzip openssl cron util-linux iproute2 logrotate qrencode python3 python3-yaml)
    if ! is_light; then pkgs+=(nginx); fi
    if ! is_light || [[ ${LIGHT_AGH:-0} == 1 ]]; then pkgs+=(apache2-utils acl); fi
    local os
    os=$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' /etc/os-release)
    case "$os" in
        debian|ubuntu)
            export DEBIAN_FRONTEND=noninteractive
            apt_refresh
            log "安装基础工具"
            NEEDRESTART_MODE=l run_checked "安装基础工具" apt-get install -y "${pkgs[@]}" ;;
        *) die "自动安装适配 Debian 13，其他系统请先手工准备依赖" ;;
    esac
}
bootstrap() {
    local cmd miss=0
    if ! is_light && ! command -v nginx >/dev/null; then miss=1; fi
    for cmd in curl tar unzip jq openssl crontab flock ss logrotate qrencode python3; do
        if ! command -v "$cmd" >/dev/null; then miss=1; break; fi
    done
    if ! python3 -c 'import yaml' >/dev/null 2>&1; then miss=1; fi
    if ((miss)); then dependencies; fi
    STAGE='' install_candidate_check prepared 1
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
