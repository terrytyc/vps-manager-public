#!/usr/bin/env bash
# 构建产物中的真实缓存模块，绝不读取已部署实例。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL overview-cache line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/etc/xray/manager|$box/state|g;s|/run/lock/xray-manager.lock|$box/lock|g;s|/var/tmp/|$box/|g" "$1")
STATE_DIR=$box/state WORK=$box/work
mkdir -m 700 "$WORK"
cache=$STATE_DIR/overview.json
declare -A OVERVIEW=()
fixture_fields() {
    OVERVIEW=(
        [xray_state]=active [xray_version]=26.1 [nginx_state]=failed [nginx_version]=1.2.3
        [agh_state]=paused [agh_version]=v0.1 [bark_state]=absent [bark_version]=''
        [ufw_state]=unknown [acme_state]=active [acme_version]=1.2 [domain]=panel.example
        [listeners]='2/6 待检查' [geo]=20260101 [daily]=03:15 [expiry]=1930000000
        [backups]='12 个 · 4.2 MiB'
    )
}
overview_collect() { fixture_fields; }
overview_refresh
[[ ! -e $STATE_DIR ]]
mkdir -m 700 "$STATE_DIR"
overview_refresh
[[ $(stat -c %a:%u:%h "$cache") == 600:"$EUID":1 ]]
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 0 && ${#OVERVIEW[@]} == 17 && ${OVERVIEW[nginx_state]} == failed ]]
[[ ${OVERVIEW[backups]} == '12 个 · 4.2 MiB' && -z ${OVERVIEW[bark_version]} ]]
cp "$cache" "$box/good"
for expr in '.updated-=86401' '.boot="previous"' 'del(.generation)'; do
    jq "$expr" "$box/good" >"$cache"
    overview_load "$STATE_DIR"
    [[ $OVERVIEW_STALE == 1 ]]
done
overview_refresh
old_start=$(overview_begin "$STATE_DIR")
overview_invalidate
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 1 ]]
# 旧的后台采集不能清掉新写入的失效标记，也不能覆盖较新的刷新。
if OVERVIEW_STARTED=$old_start overview_store; then exit 1; fi
overview_refresh
if OVERVIEW_STARTED=$old_start overview_store; then exit 1; fi
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 0 ]]
echo 'PASS 快照权限、17 个字段、过期、重启、写前标旧及并发发布'

# 其他事务持写锁时不能开始或发布。已有管理锁的调用者不释放或降级自己的锁。
old_start=$(overview_begin "$STATE_DIR")
exec 7>"$box/lock"
flock -n 7
if overview_begin "$STATE_DIR"; then exit 1; else [[ $? == 75 ]]; fi
if OVERVIEW_STARTED=$old_start overview_store; then exit 1; else [[ $? == 75 ]]; fi
if overview_refresh; then exit 1; else [[ $? == 75 ]]; fi
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 1 && ${OVERVIEW[backups]} == '12 个 · 4.2 MiB' ]]
exec 7>&-
exec 9>"$box/lock"
flock -n 9
if overview_begin "$STATE_DIR"; then exit 1; else [[ $? == 75 ]]; fi
if flock -sn "$box/lock" true; then exit 1; fi
exec 9>&-
overview_refresh
echo 'PASS 后台不覆盖持锁事务，前台刷新不释放或降级管理锁'

reject() { if overview_load "$STATE_DIR"; then exit 1; fi; }
for expr in '.schema=2' '.generation=-1' 'del(.values.geo)' '.values.extra="bad"' '.values.geo="\u001b[31m"' \
        '.values.expiry="other"' '.values.domain="a\nb"' '.values.xray_state="bad"'; do
    jq "$expr" "$box/good" >"$cache"
    reject
done
printf '{' >"$cache"
reject
overview_refresh
chmod 644 "$cache"
reject
overview_refresh
mv "$cache" "$box/origin"
ln -s "$box/origin" "$cache"
reject
overview_refresh
[[ ! -L $cache && -f $cache ]]
ln "$cache" "$box/link"
reject
overview_refresh
overview_load "$STATE_DIR"
cp "$cache" "$box/last"
OVERVIEW[domain]=$'abc\txyz'
if OVERVIEW_STARTED=$(overview_begin "$STATE_DIR") overview_store; then exit 1; fi
cmp "$cache" "$box/last"
touch "$STATE_DIR/uninstalled.json"
reject
overview_refresh
cmp "$cache" "$box/last"
echo 'PASS 内容校验、异常权限与链接、损坏重建、失败保留旧快照及完整卸载'

rm "$STATE_DIR/uninstalled.json" "$cache"
OVERVIEW_REQUEST=$WORK/.overview-refresh OVERVIEW_SESSION=$WORK
OVERVIEW_STALE=1 OVERVIEW_HINT='' OVERVIEW_UPDATED=''
wait_marker() {
    local i
    for ((i=0;i<300;i++)); do
        if [[ -e $box/$1 ]]; then return 0; fi
        sleep .02
    done
    return 1
}
finish_probe() {
    local i
    for ((i=0;i<300;i++)); do
        if ! overview_busy; then overview_prepare ready; return; fi
        sleep .02
    done
    return 1
}
overview_collect() {
    fixture_fields
    OVERVIEW[backups]=$(<"$box/points")
    if [[ -n $gate ]]; then
        touch "$box/$gate.started"
        wait_marker "$gate.done" || return 1
        if [[ $gate == error ]]; then return 1; fi
    fi
}

# 文件还未生成时，旧采集不能跨过写入。有效结果按采集开始顺序决定，
# 即使先开始的任务在较新的任务采集期间率先落盘，也不能挡住新结果。
echo '1 个 · 1 MiB' >"$box/points"
gate=''
start1=$(overview_begin "$STATE_DIR")
overview_collect
overview_invalidate
if OVERVIEW_STARTED=$start1 overview_store; then exit 1; else [[ $? == 76 ]]; fi
reject
start1=$(overview_begin "$STATE_DIR")
start2=$(overview_begin "$STATE_DIR")
OVERVIEW_STARTED=$start1 overview_store
OVERVIEW[backups]='2 个 · 2 MiB'
OVERVIEW_STARTED=$start2 overview_store
overview_load "$STATE_DIR"
[[ ${OVERVIEW[backups]} == '2 个 · 2 MiB' ]]
echo 'PASS 首次采集前写入也能标旧，两份并发结果按采集代次提交'

# 通过实际 ui_run 和写锁重现冷启动时创建备份，随后让旧查询完成。
rm "$cache"
gate=cold
overview_prepare ''
wait_marker cold.started
gate=''
cb_capture() { echo '2 个 · 2 MiB' >"$box/points"; echo sample; }
ui_run cb_create '' system 2>/dev/null
touch "$box/cold.done"
finish_probe
[[ -z $OVERVIEW_PID && $OVERVIEW_HINT == 更新于* && ${OVERVIEW[backups]} == '2 个 · 2 MiB' ]]
for gate in superseded error; do
    overview_prepare refresh
    wait_marker "$gate.started"
    echo '3 个 · 3 MiB' >"$box/points"
    gate='' overview_refresh
    touch "$box/$gate.done"
    finish_probe
    [[ -z $OVERVIEW_PID && $OVERVIEW_HINT == 更新于* && ${OVERVIEW[backups]} == '3 个 · 3 MiB' ]]
done
echo 'PASS 冷启动与备份并发，以及较新巡检成功后旧任务被淘汰或失败均显示新结果'

# 持续冲突时只标旧早于本次采集的快照，不能误伤已发布的新结果。
gate=''
start1=$(overview_begin "$STATE_DIR")
overview_refresh
start2=$(overview_begin "$STATE_DIR")
exec 7>"$box/lock"
flock -n 7
if OVERVIEW_POLICY=finish OVERVIEW_STARTED=$start1 overview_store; then exit 1; else [[ $? == 75 ]]; fi
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 0 ]]
if OVERVIEW_POLICY=finish OVERVIEW_STARTED=$start2 overview_store; then exit 1; else [[ $? == 75 ]]; fi
exec 7>&-
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 1 && ${OVERVIEW[backups]} == '3 个 · 3 MiB' ]]

# 巡检释放管理锁开始采集后，让预览短暂持锁，巡检仍需提交新清单。
cli_root() { :; }
patrol_run() { PATROL_REPORT=ok; }
preview_config() { lock_manager read; touch "$box/preview.started"; wait_marker patrol.done; sleep .45; }
echo '4 个 · 4 MiB' >"$box/points"
gate=patrol
(main --health) </dev/null >"$box/health" & health=$!
wait_marker patrol.started
(main --preview) </dev/null >"$box/preview" & preview=$!
wait_marker preview.started
touch "$box/patrol.done"
wait "$health"
wait "$preview"
overview_load "$STATE_DIR"
[[ $OVERVIEW_STALE == 0 && ${OVERVIEW[backups]} == '4 个 · 4 MiB' ]]
echo 'PASS 巡检与预览短时冲突仍发布新清单，持续冲突只标旧较早的结果'

for failure in damaged missing; do
    if [[ $failure == damaged ]]; then printf '{' >"$cache"; else rm "$cache"; fi
    gate=error
    overview_prepare refresh
    [[ $OVERVIEW_HINT == 旧记录* && ${OVERVIEW[backups]} == '4 个 · 4 MiB' ]]
    finish_probe
    [[ $OVERVIEW_HINT == 刷新失败*上次记录 && ${OVERVIEW[backups]} == '4 个 · 4 MiB' ]]
done
gate=''
overview_prepare refresh
finish_probe
[[ $OVERVIEW_STALE == 0 && $OVERVIEW_HINT == 更新于* ]]
echo 'PASS 磁盘快照损坏或丢失且刷新失败时保留上次有效显示，重试后恢复'

# 完整卸载后还可以管理备份。子菜单不能把主菜单的缓存落到自己的 WORK。
rm "$cache"
touch "$STATE_DIR/uninstalled.json"
echo '3 个 · 3 MiB' >"$box/points"
gate=''
overview_prepare ''
[[ -z $OVERVIEW_UPDATED && ${#OVERVIEW[@]} == 0 ]]
finish_probe
[[ -f $WORK/overview.json && ${OVERVIEW[backups]} == '3 个 · 3 MiB' ]]
yesno() { return 0; }
cb_engine() {
    case $1 in
        details) : ;;
        delete-state) echo none ;;
        delete) echo 暂无 >"$box/points" ;;
        *) return 1 ;;
    esac
}
nested_delete() { ui_run cb_delete sample; }
ui_run nested_delete 2>/dev/null
overview_prepare 6
[[ -n $OVERVIEW_PID && $OVERVIEW_STALE == 1 ]]
finish_probe
[[ ${OVERVIEW[backups]} == 暂无 && $OVERVIEW_STALE == 0 && ! -e $cache ]]
echo 'PASS 完整卸载后在嵌套菜单删除恢复点，刷新会话快照且不重建正式缓存'
