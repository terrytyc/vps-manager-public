#!/bin/bash
# Disposable VM only. Use documentation IPs, synthetic local logs and no push delivery.
set -Eeuo pipefail
[[ $(hostname) == vpsmgrlab && $(id -u) == 0 && -e /root/first-id ]] || exit 2
cd /root
umask 077
lab_domain=$(jq -er '.DOMAIN | strings | select(length>0)' /etc/xray/manager/settings.json) || exit 2
guard() { ./config_xray.sh --guard "$@"; }
bad() { if guard "$@" >/dev/null 2>&1; then echo "unexpected accepted guard $1" >&2; exit 1; fi; }
banned() { guard status --json | jq -e --arg ip "$1" '.bans | has($ip)' >/dev/null; }
denytest() { if banned "$1"; then echo 'unexpected ban'; exit 1; fi; }
start=$(date +%s)
logfile=/var/log/guard-fixture.jsonl
: > "$logfile"
guard check
guard set notify ban off
guard set notify login on
guard status --json | jq -e .config.notify.login >/dev/null
guard set notify login off
guard set custom path "$logfile"
guard set custom enabled on
guard set custom window 2m
guard set custom limit 3
guard set custom duration 30s
guard allow add 192.0.2.0/24
guard allow add "$lab_domain"
guard enable
trap 'guard off >/dev/null || :' ERR
guard check
bad ban 127.0.0.1 forever
guard allow add 10.0.2.15
bad ban 10.0.2.15 forever
# Preview a documentation-only SSH source. Never try to ban the lab connection.
SSH_CONNECTION='198.51.100.8 50918 192.0.2.5 22' guard preview ban 198.51.100.8 5m | grep -qx change
denytest 198.51.100.8
bad ban 192.0.2.2 1h
bad allow add 0.0.0.0/0
bad allow add ::/0
echo 'PASS guard protects explicit IPs, loopback and allowlist without exempting SSH sources'
guard ban 2001:db8::4 forever
guard ban 203.0.113.1 4s
banned 2001:db8::4
banned 203.0.113.1
systemctl restart vps-guard
sleep 5
guard check
denytest 203.0.113.1
banned 2001:db8::4
guard allow add 2001:db8::/64
denytest 2001:db8::4
echo 'PASS permanent, restart, expiry and allowlist reconciliation'
emit() { printf '{"ip":"198.51.100.27","result":"%s"}\n' "$1" >> "$logfile"; }
sleep 2
guard ban 203.0.113.6 10m
guard ban 2001:db8:1::6 forever
emit failure; emit failure; emit success; emit failure; emit failure
sleep 3
denytest 198.51.100.27
# 真正占用管理锁，普通操作须被拒绝，紧急解封必须仍可用。
(
    exec 7>/run/lock/xray-manager.lock
    flock -n 7
    if timeout 12 ./config_xray.sh --guard observe >qa-busy-reject.log 2>&1; then exit 1; fi
    grep -q '管理任务正在执行' qa-busy-reject.log
    timeout 12 ./config_xray.sh --guard unban-all >qa-busy-release.log 2>&1
    grep -q '继续执行紧急停用或解封' qa-busy-release.log
)
echo 'PASS blocked normal write, emergency release available with the manager lock held'
guard status --json | jq -e '
    (.bans | length==0) and
    ([.events[] | select(.action=="unban") | .ip] | contains(["203.0.113.6","2001:db8:1::6"]))' >/dev/null
guard check
jq -e '.failures["custom/198.51.100.27"]|length==2' /var/lib/vps-guard/state.json >/dev/null
echo 'PASS bulk release records both addresses and preserves unrelated counters'
emit failure
sleep 3
banned 198.51.100.27
guard check
ufw reload >/dev/null
guard check
guard unban 198.51.100.27
denytest 198.51.100.27
echo 'PASS success clears counter, custom log monitor, UFW reload and manual unban'
guard observe
[[ $(nft list tables) != *vps_guard* ]]
guard uninstall
[[ ! -f /etc/systemd/system/vps-guard.service ]]
guard observe
guard check
echo "PASS disabled, uninstalled, reinstalled $(( $(date +%s) - start )) seconds"
