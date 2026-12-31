#!/bin/bash
# Local VM only, private link with a second network namespace and no default route.
set -Eeuo pipefail
[[ $(id -u) = 0 && $(hostname) = vpsmgrlab && -s /root/first-id ]] || exit 2
cd /root
umask 077
guard(){ ./config_xray.sh --guard "$@"; }
probe(){ ip netns exec guardqa ping -n -c1 -W1 "$1" >/dev/null; }
reject(){
    local rc=0
    probe "$1" || rc=$?
    [[ $rc == 1 ]] || { echo "probe $1 unexpected code $rc"; return 1; }
}
guard status --json |jq -e '.config.mode=="observe" and (.bans|length)==0 and (.config.notify.login|not)' >/dev/null
ip netns add guardqa
cleanup(){
    ip netns del guardqa
    guard off >/dev/null
    guard unban-all >/dev/null
    printf 'y\n' | ./config_xray.sh --restore "$(cat first-id)" system >/root/guard-wire-restore.log 2>&1
    guard check
}
trap cleanup EXIT
ip link add vpsqa0 type veth peer name vpsqa1 netns guardqa
ip addr add 192.0.2.1/30 dev vpsqa0
ip -6 addr add 2001:db8:128::1/64 dev vpsqa0 nodad
ip link set vpsqa0 up
ip -n guardqa link set lo up
ip -n guardqa addr add 192.0.2.2/30 dev vpsqa1
ip -n guardqa -6 addr add 2001:db8:128::2/64 dev vpsqa1 nodad
ip -n guardqa link set vpsqa1 up
guard set notify ban off
guard enable
probe 192.0.2.1
probe 2001:db8:128::1
echo 'PASS initial IPv4 and IPv6 reachability'
guard ban 192.0.2.2 9s
guard ban 2001:db8:128::2 forever
reject 192.0.2.1
reject 2001:db8:128::1
echo 'PASS both IPv4 and IPv6 packets dropped on lab link'
guard allow add 2001:db8:128::2
probe 2001:db8:128::1
sleep 9
probe 192.0.2.1
echo 'PASS IPv6 reconnected via whitelist, IPv4 via timeout'
guard check
