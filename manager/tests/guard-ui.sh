#!/usr/bin/env bash
# 只调用 UI 和轻量替身。没有访问网络、实际防火墙、systemd 或推送。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
for f in core/runtime.sh core/lock.sh core/settings.sh ui/terminal.sh ui/navigation.sh operations/guard_hooks.sh ui/security.sh; do
    # shellcheck source=/dev/null
    source "$f"
done
# shellcheck disable=SC2034  # 供上面加载的受测函数读取。
WORK=$box UI_COLOR_ON=0 UI_COLS=80 UI_ROWS=25 STATE_DIR=$box BARK_SERVICE=bark-server
python3 -B -I - <<'PY' >"$box/status"
from runpy import run_path
import json
cfg=run_path("security/rules.py")["defaults"]()
cfg.update(mode="enforce", installed=True, allow=["router.example.net", "198.51.100.0/24",
                                                "cached.example.net", "expired.example.net", "192.0.2.1"])
cfg["permanent"]["2001:db8::1"] = dict(at=100, until=0, source="manual")
print(json.dumps(dict(config=cfg, running=True, installed=True, table=True, bans=cfg["permanent"],
                      events=[],
                      resolved={"router.example.net": ["192.0.2.2", "2001:db8::2", "192.0.2.3"],
                                "cached.example.net": ["192.0.2.4"]},
                      unresolved=["cached.example.net", "expired.example.net"])))
PY
service_paused() { [[ ${simulated_bark:-} == paused ]]; }
bark_exists() { [[ ${simulated_bark:-} != absent ]]; }
bark_backend_required() { [[ ${need_bark:-0} == 1 ]]; }
bark_managed() { return 0; }
bark_running() { [[ ${simulated_bark:-} != down ]]; }
notify_read() { bn_token=localtestonly; }
notify_valid() { [[ $1 == localtestonly ]]; }
lock_manager() { echo locked >>"$box/out"; }
cb_before() { printf 'backup %s\n' "$*" >>"$box/out"; }
guard_call() {
    case "$*" in
        'status --json') cat "$box/status" ;;
        'preview set ssh window 600'|'preview set notify interval 1800') echo same ;;
        'preview '*) echo preview >>"$box/previews"; echo change ;;
        status) echo 事件 ;;
        check) echo 通过 ;;
        *) printf 'commit %s\n' "$*" >>"$box/out" ;;
    esac
}
guard_present() { [[ -f $STATE_DIR/security.json ]]; }
walk() {
    : >"$box/out"
    : >"$box/previews"
    guard_ui >"$box/screen" 2>&1 <<<"$1"
    if grep -Eq '无效选项|操作未完成|unbound variable|error:|command not found' "$box/screen"; then
        tail -n 35 "$box/screen"; exit 1
    fi
    [[ $(cat "$box/out") == "$2" ]] || { cat "$box/out"; echo "expected $2"; exit 1; }
}
action=$'locked\nbackup edit system\ncommit'
walk $'1\n2\n1\n0\n2\n0\n3\n0\n4\n0\n0\n3\n0\n4\n0\n5\n\n6\n0\n7\n0\n8\n0' ''
for label in 事件 SSH 'AdGuard Home' Nginx 自定义 '白名单' '登录成功通知  关闭 → 开启' '封禁通知  开启 → 关闭' '通过'; do
    grep -Fq "$label" "$box/screen" || { echo "missing $label"; exit 1; }
done
echo 'PASS guard menus display login switch and all rules'
walk $'7\n1\nn\n2\nn\n0\n2\n1\n2\n600\n3\n\n0\n0\n0' ''
echo 'PASS guard cancellation and equivalent values create no writes'
walk $'7\n1\ny\n0\n0' "$action set notify login on"
[[ $(<"$box/previews") == preview ]]
walk $'7\n2\ny\n0\n0' "$action set notify ban off"
walk $'7\n3\nn\n4\n\n4\n1800\n0\n0' ''
grep -Fq '同一 IP 登录通知去重  开启 → 关闭' "$box/screen"
grep -Fq '去重时间  30m' "$box/screen"
grep -Fq '从首次登录通知开始计时' "$box/screen"
walk $'7\n3\ny\n4\n5m\ny\n0\n0' "$action set notify dedup off"$'\n'"$action set notify interval 5m"
grep -Fq '去重时间  30m → 5m' "$box/screen"
jq '.config.notify.dedup=false | .config.notify.interval=1' "$box/status" >"$box/disabled"
mv "$box/disabled" "$box/status"
walk $'7\n3\ny\n4\n30d\ny\n0\n0' "$action set notify dedup on"$'\n'"$action set notify interval 30d"
grep -Fq '同一 IP 登录通知去重  关闭 → 开启' "$box/screen"
grep -Fq '去重时间  1s → 30d' "$box/screen"
echo 'PASS guard individual notification switches and per-IP dedup window'
walk $'2\n1\n1\ny\n2\n5m\ny\n3\n6\ny\n4\n永久\ny\n5\ny\n0\n0\n0' \
    "$action set ssh enabled off"$'\n'"$action set ssh window 5m"$'\n'"$action set ssh limit 6"$'\n'"$action set ssh duration forever"$'\n'"$action set ssh consecutive off"
walk $'2\n3\n6\n/var/log/nginx/auth.log\ny\n7\n/panel/login\ny\n0\n4\n6\n/var/log/service.log\ny\n0\n0\n0' \
    "$action set nginx path /var/log/nginx/auth.log"$'\n'"$action set nginx uri /panel/login"$'\n'"$action set custom path /var/log/service.log"
echo 'PASS guard service limits, times, reset mode and custom paths'
walk $'4\n1\nhome.example.net\ny\n2\n1\ny\n0\n0' \
    "$action allow add home.example.net"$'\n'"$action allow remove router.example.net"
SSH_CONNECTION='203.0.113.88 12345 192.0.2.9 22' walk $'4\n2\n3\ny\n0\n6\n2\nn\n0\n0' \
    "$action allow remove cached.example.net"
grep -Eq '5 +手动 +192\.0\.2\.1' "$box/screen"
grep -Eq '2 +手动 +198\.51\.100\.0/24' "$box/screen"
grep -Eq '1 +DDNS +router\.example\.net' "$box/screen"
grep -Fq '生效地址  192.0.2.2、2001:db8::2 等 3 个' "$box/screen"
grep -Fq '解析失败，缓存生效  192.0.2.4' "$box/screen"
grep -Eq 'expired\.example\.net +待解析，暂无生效地址' "$box/screen"
grep -Fq '每 5 分钟，失败后每分钟重试' "$box/screen"
grep -Fq '上次成功后缓存 30 分钟' "$box/screen"
grep -Fq 'IP 和网段需手动更新' "$box/screen"
grep -Fq 'SSH 来源和本机地址均不自动加白，请先添加' "$box/screen"
if grep -Eq '203\.0\.113\.88|本机保护|动态保护|临时保护|192\.0\.2\.[39]' "$box/screen"; then exit 1; fi
echo 'PASS 白名单仅显示手动 IP、网段和 DDNS，只有域名动态刷新'
walk $'3\n1\n1\ny\n2\ny\n0\n0' "$action unban 2001:db8::1"$'\n'"$action unban-all"
walk $'5\n203.0.113.4\n\ny\n5\n203.0.113.5\n永久\ny\n0' $'locked\ncommit ban 203.0.113.4 24h\n'"$action ban 203.0.113.5 forever"
walk $'5\n2001:0DB8:0000:0000:0000:0000:0000:0001\n1h\ny\n0' "$action ban 2001:db8::1 1h"
walk $'5\n::ffff:203.0.113.4\n1h\ny\n0' $'locked\ncommit ban 203.0.113.4 1h'
walk $'5\n2001:db8::1%eth0\n0' ''
echo 'PASS guard address selection, manual temporary vs permanent backup scope'
walk $'6\n1\ny\n2\ny\n3\ny\n4\ny\n0\n0' \
    "$action observe"$'\n'"$action enable"$'\n'"$action off"$'\n'"$action uninstall"
echo 'PASS guard mode options'
for simulated_bark in absent paused down; do
    walk $'7\n0\n0' ''
    grep -Eq '安全通知暂停投递|安全通知无法投递' "$box/screen"
    grep -q '封禁通知  开启' "$box/screen"
done
unset simulated_bark
simulated_bark=absent need_bark=1 walk $'7\n0\n0' ''
grep -q 'Bark 后端缺失，安全通知无法投递' "$box/screen"
walk $'4\n1\n2001:db8::/64\nn\n0\n0' ''
grep -q '不会恢复旧封禁' "$box/screen"
echo 'PASS Bark delivery warning and irreversible allowlist change shown before confirmation'

: >"$box/out"
guard_health
guard_setup >/dev/null 2>&1
# 整机卸载留下清单。未选初装策略时重新安装仅观察。
echo '{}' >"$STATE_DIR/uninstalled.json"
echo '{"installed":false}' >"$STATE_DIR/security.json"
guard_setup >/dev/null 2>&1
guard_restore >/dev/null 2>&1
echo '{"installed":true,"mode":"off"}' >"$STATE_DIR/security.json"
guard_setup >/dev/null 2>&1
stack_pin_script() { [[ $1 == preview ]]; }
guard_validate "$STATE_DIR/security.json"
guard_uninstall
[[ $(cat "$box/out") == $'commit observe\ncommit observe\ncommit sync\ncommit sync\ncommit validate '"$STATE_DIR/security.json"$'\ncommit uninstall' ]]
echo 'PASS guard hooks default to observe, sync existing and keep settings'
notify_read() { bn_token=localtestonly; }
notify_default_skipped() { [[ ${skip:-} == default ]]; }
service_paused() { [[ ${skip:-} == paused ]]; }
bark_managed() { return 0; }
bark_running() { return 0; }
notify_push() { [[ $bn_token == localtestonly ]]; printf '%s\n%s\n' "$1" "$2" >>"$box/received"; }
guard_notify <<<'{"title":"安全通知","body":"登录成功\n北京"}'
for skip in default paused; do
    rc=0
    guard_notify <<<'{"title":"安全通知","body":"未投递"}' || rc=$?
    [[ $rc == 75 ]]
done
unset skip
for invalid in '{}' '{"title":"bad\nmsg","body":"OK"}' '{"title":"t","body":"bad\u0000"}' '{"title":"t","body":""}' 'null'; do
    if guard_notify <<<"$invalid"; then echo "accepted invalid $invalid"; exit 1; fi
done
[[ $(cat "$box/received") == $'安全通知\n登录成功\n北京' ]]
echo 'PASS guard local-only Bark dispatch and malformed event rejection'
