#!/usr/bin/env bash
# VPS Manager 3 | Debian 13 | 站点配置在安装时设置。
# /root/config_xray.sh --help   新机先补齐管理工具，交互安装服务前会请求确认。
set +x
set +a
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
SELF=$(readlink -f -- "$0")
SCRIPT_VERSION=@@{script_version}
XRAY=/usr/local/bin/xray
BASE=/etc/xray
CONF=$BASE/config
SHARE=/var/lib/xray
STATE_DIR=$BASE/manager
LOG_LINK_DIR=/root/log
LOGDIR=/var/log/xray
UNIT=/etc/systemd/system/xray.service
SITE=/etc/nginx/conf.d/xray_site.conf
BARK_SITE=/etc/nginx/conf.d/bark.conf
WEB_DIR=/etc/nginx/www
CERT_DIR=/etc/nginx/cert
ACME=/root/.acme.sh/acme.sh
AGH_BIN=/usr/local/bin/AdGuardHome
AGH_CONF=/etc/AdGuardHome/AdGuardHome.yaml
AGH_WORK=/var/lib/AdGuardHome
AGH_UNIT=/etc/systemd/system/AdGuardHome.service
AGH_USER=adguardhome
AGH_GROUP=adguardhome
NG_MAIN=/etc/nginx/nginx.conf
ROTATE=/etc/logrotate.d/xray_nginx
