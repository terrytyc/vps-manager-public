#!/usr/bin/env bash
# 用本版生成真实归档。现有主机的受管轮转配置只在恢复暂存区按当前模板生成。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL rotation-links line $LINENO" >&2' ERR
source <(sed -e '/^@@file templates\/render_job_rotation.conf$/ {r templates/render_job_rotation.conf' -e 'd;}' \
    -e '/^@@file templates\/render_job_rotation_weekly.conf$/ {r templates/render_job_rotation_weekly.conf' -e 'd;}' system/rotation.sh)
source tests/storage.sh
live=$box/live WORK=$box rel=/etc/logrotate.d/xray_manager_jobs
cb_root() { echo "$live"; }
log() { echo "$*" >&2; }
mkdir -p "$live${rel%/*}"
info='{"time":"none","ufw":[]}'
render_job_rotation >"$box/current"
grep -qx '    size 4M' "$box/current"
grep -qx '    rotate 8' "$box/current"
if grep -Eq 'weekly|maxsize|daily' "$box/current"; then exit 1; fi
sed -e 's/^    size 4M$/    weekly/' -e '/^    rotate 8$/a\    maxsize 4M' "$box/current" >"$box/weekly"
sed '2c\/root/log/cron_xray.log /root/log/acme.log /root/log/cron_os_update.log {' "$box/weekly" >"$box/legacy"
[[ $(job_rotation_version "$live$rel") == missing ]]
ln -s "$box/current" "$live$rel"
if job_rotation_version "$live$rel"; then exit 1; fi
rm "$live$rel"
if job_rotation_version "$live"; then exit 1; fi
for version in current weekly legacy; do
    install -m 0644 "$box/$version" "$live$rel"
    [[ $(job_rotation_version "$live$rel") == "$version" ]]
    id=$(cb_engine save manual "$version" "$info" system)
    tmp=$(mktemp -d "$box/check.XXXXXXXX")
    tar -xOzf "$live/root/bak/components/$id/system.tar.gz" "${rel#/}" | cmp - "$live$rel"
    cb_engine preview "$id" "$tmp" "$info" system
    cmp -s "$tmp/root$rel" "$box/current"
    cb_engine recheck "$id" "$tmp" "$info" system
    # 复用预览时转换过的副本，不能把改动后的暂存文件带入发布。
    echo changed >>"$tmp/root$rel"
    if cb_engine recheck "$id" "$tmp" "$info" system 2>"$box/error"; then exit 1; fi
    grep -q '暂存文件' "$box/error"
    cmp -s "$live$rel" "$box/$version"
    cb_engine verify "$id"
done
sed -i 's/rotate 8/rotate 3/' "$live$rel"
[[ $(job_rotation_version "$live$rel") == custom ]]
(
    source operations/reinstall.sh
    ROTATE=${live}${rel%/*}/xray
    die() { log "$*"; exit 1; }
    # 当前规则与自定义规则均应在准备系统轮转配置前返回。
    mktemp() { exit 90; }
    job_rotation ensure 2>"$box/out"
    grep -q '保留自定义' "$box/out"
    if job_rotation 2>"$box/out"; then exit 1; fi
    grep -q '同名或混合' "$box/out"
    ROTATE=$box/rotation/xray
    mkdir "$box/rotation"
    cp "$box/current" "$box/rotation/xray_manager_jobs"
    render_job_rotation() { echo "$1" >>"$box/rendered"; cat "$box/$1"; }
    job_rotation ensure
    [[ $(<"$box/rendered") == current ]]
)
id=$(cb_engine save manual custom "$info" system 2>"$box/error")
grep -q '不能自动恢复' "$box/error"
tmp=$(mktemp -d "$box/custom.XXXXXXXX")
if cb_engine preview "$id" "$tmp" "$info" system 2>"$box/error"; then exit 1; fi
grep -q '轮转规则包含自定义内容' "$box/error"
echo 'PASS 维护日志按 4 MiB 轮转，备份保留主机现场，恢复时使用当前模板，拒绝覆盖自定义规则'

policy=$(cb_policy)
cb_engine policy-write "$(jq -c '.keep=1' <<<"$policy")" "$policy"
store=$live/root/bak/components
mkdir -p "$live/etc/xray/manager"
echo '{}' >"$live/etc/xray/manager/security.json"
mv "$live$rel" "$box/custom"
without=$(cb_engine save manual empty "$info" system)
install -m 0644 "$box/weekly" "$live$rel"
good=$(cb_engine save edit '' "$info" system)
for version in marked plain; do
    if [[ $version == marked ]]; then cp "$box/custom" "$live$rel"
    else sed '1d' "$box/custom" >"$live$rel"; fi
    cp "$live$rel" "$box/before"
    bad=$(cb_engine save edit '' "$info" system 2>"$box/error")
    grep -q '不能自动恢复' "$box/error"
    [[ -f $store/$good/system.tar.gz && -f $store/$bad/system.tar.gz ]]
    if cb_available "$bad" restore >"$box/out" 2>"$box/error"; then exit 1; fi
    for point in "$good" "$without"; do
        tmp=$(mktemp -d "$box/check.XXXXXXXX")
        if cb_engine preview "$point" "$tmp" "$info" system 2>"$box/error"; then exit 1; fi
        grep -q '本机维护日志轮转规则包含自定义内容' "$box/error"
        cmp "$live$rel" "$box/before"
    done
done
echo 'PASS 保护有无标记的自定义轮转规则，异常自动包不挤掉可恢复的系统备份'

(
    source operations/restore.sh
    install -m 0644 "$box/current" "$live$rel"
    STATE_DIR=/etc/xray/manager XRAY=/xray SITE=/site
    cb_resume() { :; }
    cb_sysinfo() { printf '%s' '{"time":"none","ufw":["80/tcp/4"]}'; }
    ui_title() { :; }
    ui_restore_point() { :; }
    ui_row() { echo "$1"; exit 0; }
    cb_ui_names() { echo system; }
    die() { log "$*"; exit 1; }
    # 仅模拟测试用户读取待恢复记录时的属主，预览、归档及状态检查运行实际代码。
    stat() {
        if [[ $* == "-c %a:%u $pending" ]]; then echo 600:0
        else command stat "$@"; fi
    }
    pending=$store/.restore-$good.json
    plan=$(mktemp -d "$box/plan.XXXXXXXX")
    cb_engine preview "$good" "$plan" "$(cb_sysinfo)" system
    jq '{source,prior:.version,selected,changed:"system",op:"apply"}' "$plan/plan.json" >"$box/prior"
    for phase in preparing services daily; do
        jq --arg phase "$phase" '.phase=$phase' "$box/prior" >"$pending"
        cb_restore "$good" system >"$box/output" 2>&1
        if [[ $phase == preparing ]]; then grep -q '重新生成恢复计划' "$box/output"
        else grep -q '继续上次恢复' "$box/output"; fi
        cmp "$live$rel" "$box/current"
    done
    for change in '.source="other"' '.selected=["agh"]' '.phase="unexpected"'; do
        jq ".phase=\"daily\" | $change" "$box/prior" >"$pending"
        if cb_restore "$good" system >"$box/output" 2>&1; then exit 1; fi
        grep -q '按上次勾选范围重试' "$box/output"
    done
    jq '.phase="daily"' "$box/prior" >"$pending"
    cp "$box/legacy" "$live$rel"
    if cb_restore "$good" system >"$box/output" 2>&1; then exit 1; fi
    grep -q '文件再次变更' "$box/output"
    cp "$box/current" "$live$rel"
    echo '{"changed":true}' >"$live/etc/xray/manager/security.json"
    if cb_restore "$good" system >"$box/output" 2>&1; then exit 1; fi
    grep -q '文件再次变更' "$box/output"
)
echo 'PASS 同版本恢复中断按原阶段重试，拒绝来源、勾选范围、阶段和本机文件异常'
