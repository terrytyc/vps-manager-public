#!/usr/bin/env bash
# Destructive. Only run inside the disposable Debian 13 lab with its loopback CA.
set -Eeuo pipefail
umask 077
cd /root
file=/root/config_xray.sh
state=/etc/xray/manager
cert=/etc/nginx/cert
[[ $(hostname) == vpsmgrlab && $EUID == 0 && -s first-id && -s /usr/local/share/ca-certificates/pebble-test.crt ]] || exit 2
grep -Fq -- '--server https://127.0.0.1:14000/dir ' "$file" || exit 2
lab_domain=$(jq -er '.DOMAIN | strings | select(length>0)' "$state/settings.json") || exit 2
[[ $(getent hosts "$lab_domain" | awk 'NR==1 {print $1}') == 127.0.0.1 ]] || exit 2
step=init
trap 'echo "FAIL $step line $LINENO" >&2' ERR
panel() { local label=$1; shift; printf '%s\n' "$@" | timeout 520 bash "$file" >"qa-$label.log" 2>&1; }
baseline() {
    {
        sha256sum "$state"/{daily,settings,security}.json "$cert"/fullchain.crt /usr/local/bin/xray
        stat -c '%d %i' /usr/local/bin/xray
        systemctl show -p MainPID nginx xray AdGuardHome bark-server vps-guard
        crontab -l
        find /root/bak/components -name manifest.json | sort
    } | sha256sum
}
must_fail() {
    local rc=0
    "$file" "--$1" >"qa-$1.log" 2>&1 || rc=$?
    [[ $rc != 0 ]]
    grep -q 'Xray 证书回调待重试.*4 → 4 → 2' "qa-$1.log"
}
case "$1" in
    interrupted)
        step=interrupted
        path=$(jq -er .TLS_PATH "$state/settings.json")
        drop=/run/systemd/system/nginx.service.d/98-lab-fail-reload.conf
        [[ ! -e $drop && ! -e $state/config.pending-apply && $path != /lab-check/ ]]
        mkdir -p /run/systemd/system/nginx.service.d
        printf '[Service]\nExecReload=\nExecReload=/bin/false\n' >"$drop"
        trap 'rm -f -- "$drop"; systemctl daemon-reload' EXIT
        systemctl daemon-reload
        pid=$(systemctl show -p MainPID --value xray)
        panel interrupted 2 3 3 3 /lab-check/ y 0 0 0 0
        grep -Eq '^v1 0 keep reload (none|existing)$' "$state/config.pending-apply"
        changed=$(systemctl show -p MainPID --value xray)
        [[ $pid != "$changed" && $changed -gt 0 ]]
        for item in health check audit; do
            rc=0
            "$file" "--$item" >"qa-pending-$item.log" 2>&1 || rc=$?
            [[ $rc != 0 ]]
            grep -Eq '配置.*(未完成|待应用|待补|补应用)|1 → 6' "qa-pending-$item.log"
        done
        rm -f -- "$drop"
        systemctl daemon-reload
        trap - EXIT
        panel retry 1 6 y 0 0
        [[ ! -e $state/config.pending-apply && $changed == "$(systemctl show -p MainPID --value xray)" ]]
        "$file" --health >qa-retry-health.log 2>&1
        panel undo 2 3 3 3 "$path" y 0 0 0 0
        [[ $(jq -er .TLS_PATH "$state/settings.json") == "$path" && ! -e $state/config.pending-apply ]]
        "$file" --health >qa-undo-health.log 2>&1
        echo 'PASS Nginx reload failure, visible in three checks, repair without another Xray restart'
        ;;
    callbacks)
        step=callbacks
        before=$(baseline)
        marker=$cert/.acme/xray.pending
        test ! -e "$marker"
        sha256sum "$cert/fullchain.crt" | cut -d' ' -f1 >"$marker"
        for check in check check-acme health; do must_fail "$check"; done
        panel pending 5 2 6 y 0 0 0
        grep -q 'Xray 证书回调待重试.*4 → 4 → 2' qa-pending.log
        [[ -s $marker && $before == "$(baseline)" ]]
        panel retry 4 4 2 y 0 0 0
        test ! -e "$marker"
        panel noop 5 2 6 y 0 0 0
        grep -q '暂未到续期时间' qa-noop.log
        "$file" --check-acme >qa-cert.log 2>&1
        echo 'PASS pending callback, explicit retry, manual renewal when not due'
        ;;
    ports)
        step=ports
        jq -e '(.P_VIS|tonumber)==7413' "$state/settings.json" >/dev/null
        before=$(baseline)
        python3 -I -m http.server 7778 --bind 127.0.0.1 --directory /etc/nginx/www >qa-listener.log 2>&1 &
        listener=$!
        trap 'kill "$listener" 2>/dev/null || :' EXIT
        sleep 1
        kill -0 "$listener"
        panel conflict 1 1 2 3 7778 '' '' s 6 1 0 9 0 0 0 0
        grep -q '7778 被其他服务占用' qa-conflict.log
        if grep -q 'REINSTALL' qa-conflict.log; then exit 1; fi
        [[ $before == "$(baseline)" ]]
        kill "$listener"; wait "$listener" || :
        trap - EXIT
        echo 'PASS occupied port rejected before confirmation with no writes'
        step=combined
        panel combined 1 1 2 3 7778 '' '' s 6 1 2 0 9 REINSTALL 0 0 0
        grep -q '所选变更已完成' qa-combined.log
        jq -e '(.P_VIS|tonumber)==7778' "$state/settings.json" >/dev/null
        [[ ! -e $state/xray.pending-update ]]
        ss -H -lntp 'sport = :7778' |grep '"xray"' >/dev/null
        "$file" --health >qa-new-port.log 2>&1
        panel revert 2 3 1 1 7413 y 0 0 0 0
        jq -e '(.P_VIS|tonumber)==7413' "$state/settings.json" >/dev/null
        "$file" --health >qa-reverted.log 2>&1
        echo 'PASS simultaneous Xray and Nginx overwrite and port change, revert in node menu'
        ;;
    partial)
        step=partial
        panel remove 1 3 1 1 4 13 REMOVE 0 0 0
        grep -q '选定组件已移除' qa-remove.log
        [[ -s $state/xray.removed && -s $state/settings.json && ! -e /usr/local/bin/xray ]]
        for check in check health jobs audit; do "$file" "--$check" >"qa-partial-$check.log" 2>&1; done
        panel retained 2 0 0
        grep -q 'Xray 已卸载' qa-retained.log
        if grep -Eq '客户端参数、链接与二维码|重启 Xray|vless://' qa-retained.log; then exit 1; fi
        echo 'PASS intentional removal, remaining services, tasks, and disabled exports'
        ;;
    lifecycle)
        step=uninstall
        [[ -s $state/xray.removed && ! -e /usr/local/bin/xray ]]
        db=/var/lib/bark-server/bark.db
        inode=$(stat -c %d:%i "$db")
        panel uninstall 1 3 3 REMOVE-ALL 0 0 0
        grep -q '选定组件已移除' qa-uninstall.log
        [[ ! -e $state/xray.removed && -s $state/uninstalled.json ]]
        for item in /usr/local/bin/{xray,AdGuardHome,bark-server} /usr/sbin/nginx /root/.acme.sh/acme.sh /etc/systemd/system/vps-guard.service; do
            [[ ! -e $item ]]
        done
        [[ -s $db && $(stat -c %d:%i "$db") == "$inode" ]]
        echo 'PASS full removal after partial removal, Bark DB retained'
        step=redeploy
        timeout 560 "$file" --deploy </dev/null >qa-deploy.log 2>&1
        grep -q '整机应用部署完成' qa-deploy.log
        [[ ! -e $state/uninstalled.json && ! -e $state/xray.removed ]]
        [[ -s $db && $(stat -c %d:%i "$db") == "$inode" ]]
        last=$(find /root/bak/components -name manifest.json | sort | tail -1)
        jq -e '.metadata | .kind=="install" and .parts.system.partial=="retained" and .parts.bark.partial=="data"' "$last" >/dev/null
        "$file" --verify-backup "$(basename "${last%/*}")" >qa-residual.log 2>&1
        "$file" --health >qa-dep-health.log 2>&1
        "$file" --audit >qa-dep-audit.log 2>&1
        echo 'PASS redeploy after full removal, retained system metadata, audit and patrol'
        ;;
    full-restore)
        step=verify
        first=$(cat first-id)
        "$file" --verify-backup "$first" >qa-first.log 2>&1
        jq -e '.metadata | .kind=="manual" and (.parts|length)==6 and all(.parts[]; .partial==null)' "/root/bak/components/$first/manifest.json" >/dev/null
        db=/var/lib/bark-server/bark.db
        inode=$(stat -c %d:%i "$db")
        step=remove
        panel full-remove 1 3 3 REMOVE-ALL 0 0 0
        grep -q '选定组件已移除' qa-full-remove.log
        [[ -s $state/uninstalled.json && ! -e /usr/local/bin/xray && ! -e /usr/local/bin/bark-server ]]
        step=restore
        printf 'y\n' | timeout 600 "$file" --restore "$first" >qa-full-restore.log 2>&1
        grep -q '组件恢复完成' qa-full-restore.log
        [[ -s $db && $(stat -c %d:%i "$db") == "$inode" && ! -e $state/uninstalled.json ]]
        ! compgen -G '/root/bak/components/.restore-*.json' >/dev/null || exit 1
        step=verify-restored
        "$file" --health >qa-full-health.log 2>&1
        "$file" --audit >qa-full-audit.log 2>&1
        "$file" --guard check
        echo 'PASS 6-component restore after uninstall with current Bark registry preserved'
        ;;
    *) exit 2 ;;
esac
