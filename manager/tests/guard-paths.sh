#!/bin/bash
# Disposable guest only. Simulate an application log, never attempt a login.
set -Eeuo pipefail
[[ $(id -u) = 0 && $(hostname) = vpsmgrlab && -s /root/first-id ]] || exit 2
umask 077
cd /root
guard() { ./config_xray.sh --guard "$@"; }
fixture=/var/log/vps-fixture-nginx.log
host=guard-allow.lab.test
allow=192.0.2.45
example=198.51.100.45
test ! -e "$fixture"
! grep -Fq "$host" /etc/hosts || exit 3
guard status --json | jq -e '.config.mode=="observe" and (.config.allow|length==0) and (.config.notify.login|not)' >/dev/null
cp /etc/hosts /root/guest-hosts.orig
cleanup() {
    guard off >/dev/null
    cat /root/guest-hosts.orig >/etc/hosts
    printf 'y\n' | ./config_xray.sh --restore "$(cat first-id)" system >/root/guard-path-restore.log 2>&1
    guard check
    guard status --json | jq -e '.config.mode=="observe" and (.config.allow|length==0)' >/dev/null
    rm -f -- "$fixture" "$fixture.1"
}
trap cleanup EXIT
printf '%s %s\n' "$allow" "$host" >>/etc/hosts
: >"$fixture"
guard set notify ban off
guard set nginx path "$fixture"
guard set nginx enabled on
guard allow add "$host"
guard enable
sleep 2
guard status --json | jq -e '.unresolved==[] and (.config.rules.nginx | .limit==5 and .window==600 and .duration==86400 and .consecutive)' >/dev/null
if guard preview ban "$allow" 24h >/dev/null 2>&1; then echo 'DDNS protection failed'; exit 1; fi
event(){ printf '%s - - [%s] "POST %s HTTP/2.0" %d 148 "-" "-"\n' "$1" "$(LC_ALL=C date '+%d/%b/%Y:%H:%M:%S %z')" "$2" "$3" >>"$fixture"; }
for _ in {1..5}; do event "$allow" /login 401; event "$example" /other 401; event "$example" /login 429; done
for _ in {1..4}; do event "$example" /login 401; done
event "$example" /login 200
for _ in {1..4}; do event "$example" /login 401; done
sleep 2
guard status --json |jq -e '(.bans|length)==0' >/dev/null
echo 'PASS DDNS whitelist, unrelated URL, HTTP 429, success reset and four failures'
mv "$fixture" "$fixture.1"
event "$example" /login 401
sleep 3
guard status --json | jq -e --arg ip "$example" '(.bans|length)==1 and (.bans[$ip] | .source=="nginx" and .until-.at==86400)' >/dev/null
nft list set inet vps_guard banned4 |grep -F "$example"
guard unban "$example"
guard check
echo 'PASS log rotation, fifth failure, actual 24h nftables entry and manual unblock'
