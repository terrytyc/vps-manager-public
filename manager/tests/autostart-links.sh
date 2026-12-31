#!/usr/bin/env bash
# systemd 临时启用的退出码也是 0。离线核对展示、修复和修复后的二次确认。
set -Eeuo pipefail
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL autostart-links line $LINENO" >&2' ERR
source core/runtime.sh
source core/settings.sh
source system/units.sh
source system/firewall.sh
source operations/publication.sh
source components/bark.sh
source <(sed '/^@@file /d' components/adguardhome.sh)
source ui/site.sh
source ui/dns.sh
source ui/overview.sh
WORK=$box STATE_DIR=$box/state BARK_BIN=$box/bark BARK_UNIT=$box/bark.unit BARK_DATA=$box/bark-data
AGH_BIN=$box/agh AGH_CONF=$box/agh.yaml AGH_UNIT=$box/agh.unit AGH_WORK=$box/data
touch "$AGH_BIN" "$AGH_CONF" "$AGH_UNIT"; chmod 700 "$AGH_BIN"
systemctl() {
    case $1 in
        is-enabled)
            local result=${startup-enabled-runtime}
            if [[ -f $box/${!#}.enabled ]]; then result=enabled; fi
            if [[ $2 != --quiet ]]; then echo "$result"; fi
            [[ $result != disabled && ${failed:-0} == 0 ]] ;;
        enable)
            echo "$2" >>"$box/changes"
            if [[ ${stuck:-0} == 0 ]]; then touch "$box/$2.enabled"; fi ;;
        is-active)
            if [[ ${!#} == AdGuardHome ]]; then
                if [[ $2 != --quiet ]]; then echo inactive; fi
                return 3
            fi
            if [[ $2 != --quiet ]]; then echo active; fi ;;
        show) [[ $* == 'show -p NeedDaemonReload --value AdGuardHome' ]]; echo no ;;
        *) echo "$*" >>"$box/unexpected"; return 1 ;;
    esac
}
ui_row() { echo "$*"; }
ui_color() { echo "$2"; }
ui_warn() { echo "$*"; }
log() { :; }
nginx() { echo 'nginx version: nginx/1.28.0'; }
service_paused() { return 1; }
service_pause_record() { :; }
cb_before() { :; }
bark_managed() { :; }
bark_exists() { :; }
bark_guard_install() { :; }
bark_listener() { :; }
bark_version() { echo v1.0.0; }
bark_health() { :; }
bark_ensure_user() { :; }
bark_data_layout() { :; }
agh_config_safe() { :; }
agh_admin_data() { :; }
agh_show_version() { :; }
agh_guard_unit() { :; }
agh_render_unit() { :; }
agh_ensure_user() { :; }
agh_cert_users() { :; }
agh_cert_access_ready() { return 1; }
agh_fix_permissions() { :; }
agh_update_layout() { :; }
agh_check_as_user() { :; }
stat() { [[ $* == "-c %u:%h:%a $AGH_BIN" ]] && echo '0:1:755'; }

for mode in enabled-runtime disabled static alias ''; do
    if startup=$mode service_autostart_enabled nginx; then exit 1; fi
done
if failed=1 startup=enabled service_autostart_enabled nginx; then exit 1; fi
if stuck=1 service_enable_autostart nginx; then exit 1; fi
# 防火墙仍须为活动服务及本次引导临时启用的服务保留放行。
startup=disabled ufw_service_wanted nginx
ufw_service_wanted AdGuardHome
[[ $(website_nginx_action nginx-1) == *开机启动*未启用* ]]
[[ $(agh_admin_show 1) == *开机启动*未启用* ]]
[[ $(bark_status) == *开机启动*关闭* ]]
if bark_layout_check >/dev/null; then exit 1; fi
: >"$box/changes"
enable_proxy_services
enable_proxy_services
bark_repair
agh_install repair
[[ $(<"$box/changes") == $'nginx\nxray\nbark-server\nAdGuardHome' && ! -e $box/unexpected ]]
[[ $(website_nginx_action nginx-1) == *开机启动*已启用* ]]
[[ $(agh_admin_show 1) == *未运行*开机启动*已启用* ]]
[[ $(bark_status) == *开机启动*开启* ]]
bark_layout_check
echo 'PASS 自启修复与菜单、组件检查一致，临时启用不算持久自启，AGH 仍保持停止'
