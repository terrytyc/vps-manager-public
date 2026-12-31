#!/usr/bin/env bash
# 运行构建后的 CLI 和真实缓存，所有管理锁、状态与工作目录仅在临时目录中。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL overview-locks line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/run/lock|$box/lock|g;s|/var/tmp|$box/tmp|g;s|/root/|$box/root/|g;s|/etc/|$box/etc/|g" "$1")
[[ $STATE_DIR == "$box/etc/xray/manager" ]]
mkdir -p "$box/lock" "$box/tmp" "$STATE_DIR"
lock=$box/lock/xray-manager.lock
cache=$STATE_DIR/overview.json
cli_root() { :; }
speed_begin() { :; }
cpu_sample() { :; }
system_brief() { :; }
resource_line() { :; }
sleep() { :; }
overview_render() { :; }
overview_collect() {
    local svc
    OVERVIEW=([domain]=panel.example [listeners]=未部署 [geo]=无数据 [daily]=未启用 [expiry]='' [backups]=暂无 [ufw_state]=inactive)
    for svc in xray nginx agh bark acme; do
        OVERVIEW[${svc}_state]=active
        OVERVIEW[${svc}_version]=''
    done
}
guard_before() { :; }
guard_dispatch() { echo "$1" >>"$box/actions"; }
echo '{}' >"$STATE_DIR/security.json"
failed=0

# 父 shell 仅打开 FD9，状态查询写完快照后，独立调用者仍应能取得独占锁。
exec 9>"$lock"
flock -n "$lock" true
(main --status)
[[ -s $cache ]]
if ! flock -n "$lock" true; then
    echo 'FAIL --status 在调用方 FD9 上留下管理锁' >&2
    failed=1
fi
exec 9>&-

# 调用方原本持有共享锁时，查询不能升级或释放它。
exec 9>"$lock"
flock -sn 9
(main --status)
if ! flock -sn "$lock" true || flock -n "$lock" true; then
    echo 'FAIL --status 改变了调用方的共享锁' >&2
    failed=1
fi
exec 9>&-

# 空闲时应标旧，目录锁繁忙时仍须执行防护动作，且不覆盖原快照。
(main --guard off)
jq -e '.dirty == true' "$cache" >/dev/null
(main --status)
jq -e '.dirty != true' "$cache" >/dev/null
cp "$cache" "$box/before"
exec 7<"$STATE_DIR"
flock -n 7
(
    # 只拦截本次标旧中的重试休眠，实际执行构建产物的 Python 与 flock。
    # 记录业务层忽略的返回码，避免用 Python 启动耗时判断是否阻塞。
    python3() {
        local rc=0
        if [[ ${3:-} != invalidate ]]; then command python3 "$@"; return; fi
        command timeout 10s python3 "$1" -c '
import sys, time
time.sleep = lambda *args: sys.exit(78)
exec(sys.stdin.read())
' "${@:3}" || rc=$?
        echo "${7:-default}:$rc" >>"$box/attempts"
        return "$rc"
    }
    (main --guard off)
    # 菜单在预检后才标旧，也要走不等待目录锁的路径。
    guard_snapshot() { echo snapshot; }
    guard_revision() { echo revision; }
    guard_call() {
        if [[ $1 == preview ]]; then echo change; else guard_dispatch "$@"; fi
    }
    menu() { ui_run guard_commit revision unban-all; }
    (main) </dev/null
)
exec 7>&-
[[ $(paste -sd, "$box/actions") == off,off,unban-all ]]
cmp "$cache" "$box/before"
if [[ $(paste -sd, "$box/attempts") != urgent:75,urgent:75 ]]; then
    echo "FAIL 紧急防护应立即跳过忙碌的目录锁（策略与退出码 $(paste -sd, "$box/attempts")）" >&2
    failed=1
fi
if ((failed)); then exit 1; fi
echo 'PASS 状态查询不改变继承的 FD9，缓存目录锁繁忙时紧急防护直接执行'
