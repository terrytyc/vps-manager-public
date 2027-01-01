#!/usr/bin/env bash
# 使用实际归档引擎和临时 crontab。修复计划前的备份应保留现场，不挤掉可恢复的副本。
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
source core/settings.sh
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL restore-plan line $LINENO" >&2' ERR
source <(sed -e '/^@@file templates\/render_job_rotation.conf$/ {r templates/render_job_rotation.conf' -e 'd;}' \
    -e '/^@@file templates\/render_job_rotation_weekly.conf$/ {r templates/render_job_rotation_weekly.conf' -e 'd;}' system/rotation.sh)
source tests/storage.sh
source <(sed -e '/^@@file tools\/daily_plan.py$/ {r tools/daily_plan.py' -e 'd;}' \
    -e "s|/etc/cron|$box/cron|g;s|/root/config_xray.sh|$box/panel|g" system/scheduler.sh)
source system/units.sh
WORK=$box STATE_DIR=/etc/xray/manager DAILY_JOB=$box/none live=$box/live
store=$live/root/bak/components
flags=$live$STATE_DIR/daily.json
mkdir -p "$live$STATE_DIR" "$live/var/lib/bark-server" "$live/etc/systemd/system"
echo device >"$live/var/lib/bark-server/bark.db"
echo unit >"$live/etc/systemd/system/bark-server.service"
cb_root() { echo "$live"; }
log() { echo "$*" >&2; }
die() { log "$*"; exit 1; }
ufw() { echo 'Status: inactive'; }
crontab() { cat "$box/tab"; }
save() { STATE_DIR=$live$STATE_DIR cb_capture edit '' "$@" 2>"$box/log"; }

policy=$(cb_policy)
next=$(jq -c '.keep=1' <<<"$policy")
for expected in '' "$next" "$(jq -c '.edit=1' <<<"$policy")"; do
    if cb_engine policy-write "$next" "$expected" 2>"$box/log"; then exit 1; fi
    [[ $(cb_policy) == "$policy" ]]
done
if cb_engine policy-write "$next" 2>"$box/log"; then exit 1; fi
[[ $(cb_policy) == "$policy" ]]
cb_engine policy-write "$next" "$policy"
echo 'PASS 策略写入拒绝缺失、空值、格式错误或已变化的旧策略'
(
    # 发布最后一项时模拟磁盘写入失败。已有目录、文件、新增和删除都要回到预览前。
    live=$box/cutover
    db=$live/var/lib/bark-server/bark.db unit=$live/etc/systemd/system/bark-server.service
    notify=$live$STATE_DIR/notify.json flags=$live$STATE_DIR/daily.json
    store=$live/root/bak/components
    mkdir -p "${db%/*}" "${unit%/*}" "$live$STATE_DIR" "$box/plan"
    echo archive >"$db"; echo archive >"$unit"
    daily_none; daily_json >"$flags"
    cb_engine policy-write "$next" "$policy"
    info='{"time":"off","ufw":[]}'
    point=$(cb_engine save manual '' "$info" bark system)
    echo current >"$db"; echo current >"$unit"; echo current >"$notify"
    rm "$flags" "$store/policy.json"
    cb_xray_removed() { return 1; }
    args=("$point" "$box/plan" '{"time":"none","ufw":[]}' bark system)
    cb_engine preview "${args[@]}" >/dev/null
    inject_fault() (
        local fault=$1 rc
        shift
        vps_engine() {
            python3 -IB - "${@:2}" "$fault" <<'PY'
import os, runpy, signal, sys
from pathlib import Path
root = Path(sys.argv[1])
scenario = sys.argv.pop()
trigger = "etc/xray/manager/notify.json" if scenario == "rollback" else "root/bak/components/policy.json"
def fault(event, args):
    if event == "os.rename" and args[1] == str(root / trigger):
        assert (root / "var/lib/bark-server/bark.db").read_text().strip() == "archive"
        unit = root / "etc/systemd/system/bark-server.service"
        if scenario == "changed": unit.write_text("external")
        if scenario == "linked": os.link(unit, root / "external")
        print("fault-injected", file=sys.stderr, flush=True)
        if scenario in ("kill", "rollback"): os.kill(os.getpid(), signal.SIGKILL)
        raise OSError("synthetic write failure")
sys.addaudithook(fault)
runpy.run_path("tools/cb_storage.py", run_name="__main__")
PY
        }
        if cb_engine "$@" 2>"$box/fault"; then exit 1; else rc=$?; fi
        if [[ $fault == kill || $fault == rollback ]]; then [[ $rc == 137 ]]; fi
        grep -q fault-injected "$box/fault"
    )
    for fault in failure changed linked; do (
        inject_fault "$fault" apply "${args[@]}"
        [[ $(<"$db") == current && $(<"$notify") == current && ! -e $flags && ! -e $store/policy.json ]]
        if [[ $fault != failure ]]; then
            grep -Fq "未能回退 $unit" "$box/fault"
            original=("${unit%/*}"/.component-*/new)
            if [[ $fault == linked ]]; then [[ $unit -ef $live/external ]]; rm "$live/external"
            else [[ $(<"$unit") == external ]]; fi
            [[ $(<"${original[0]}") == current ]]
            mv "${original[0]}" "$unit"
            rmdir "${original[0]%/*}"
        fi
        [[ $(<"$unit") == current && -z $(find "$live" -name '.component-*' -print -quit) ]]
    ); done
    cb_engine apply "${args[@]}"
    [[ $(<"$db") == archive && $(<"$unit") == archive && ! -e $notify && -s $flags && $(cb_policy) == "$next" ]]
    echo 'PASS 多项恢复发布失败后回退原文件和目录，保留原计划可重试'

    # 只强杀临时主机的归档子进程。其余文件已交换，策略尚未落盘，不能靠异常处理回退。
    source operations/restore.sh
    source operations/restore_apply.sh
    BARK_SERVICE=bark-server
    lock_manager() { echo locked >>"$box/events"; }
    systemctl() {
        case $* in
            'is-active --quiet bark-server') [[ -e $box/running ]] ;;
            'start bark-server') touch "$box/running"; echo started >>"$box/events" ;;
            *) exit 92 ;;
        esac
    }
    for spec in "$point" "mix:bark=$point,system=$point"; do (
        pending=$store/.restore-$point.json mix_spec='' abandon=abandon-single
        if [[ $spec == mix:* ]]; then pending=$store/.restore-mix.json; mix_spec=$spec; abandon=abandon-mix; fi
        echo current >"$db"; echo current >"$unit"; echo current >"$notify"
        rm "$flags" "$store/policy.json"
        tmp=$(mktemp -d "$box/interrupted.XXXXXXXX")
        args=("$spec" "$tmp" '{"time":"none","ufw":[]}' bark system)
        cb_engine preview "${args[@]}" >/dev/null
        origin=$(jq -er .source "$tmp/plan.json")
        cb_diff='bark system' operation=apply retained_db=''
        : >"$tmp/sys-values"
        declare -A CB_SVC=([bark-server]=pause [resume_bark-server]=1)
        rm -f "$box/running" "$box/events"
        cb_pending_save preparing
        inject_fault kill apply "${args[@]}"
        CB_SVC[stopped_bark-server]=1
        if cb_resume 2>"$box/log"; then exit 1; fi
        [[ ! -e $box/running ]]
        unset CB_SVC
        jq -e '.phase=="preparing" and .publishing' "$pending" >/dev/null
        [[ $(stat -c %a "$pending") == 600 ]]
        [[ $(<"$db") == archive && $(<"$unit") == archive && ! -e $notify && -s $flags && ! -e $store/policy.json ]]
        state=$(sha256sum <"$pending" | cut -d' ' -f1)
        if cb_engine "$abandon" "$spec" "$state" 2>"$box/log"; then exit 1; fi
        if cb_engine delete "$point" "$state" 2>"$box/log"; then exit 1; fi
        if cb_engine save manual '' "$info" bark system 2>"$box/log"; then exit 1; fi
        if [[ ! $mix_spec ]]; then
            [[ $(cb_available "$point" restore menu 2>/dev/null) == 'retry: bark system' ]]
            [[ $(cb_available "$point" restore 2>/dev/null) == 'bark system' ]]
        fi
        if cb_engine rollback "$spec" "$state" bark 2>"$box/log"; then exit 1; fi
        if cb_engine rollback "$spec" "$(printf '%064d' 0)" bark system 2>"$box/log"; then exit 1; fi
        # 跳转到相同内容的链接也必须拒绝。外部修改不能被原件覆盖。
        stage=("${unit%/*}"/.component-*)
        [[ ${#stage[@]} == 1 && $(stat -c %a "${stage[0]}") == 700 ]]
        mv "${stage[0]}" "$box/original"
        ln -s "$box/original" "${stage[0]}"
        if cb_engine rollback "$spec" "$state" bark system 2>"$box/log"; then exit 1; fi
        [[ -L ${stage[0]} && $(<"$unit") == archive && $(<"$box/original/new") == current ]]
        rm "${stage[0]}"; mv "$box/original" "${stage[0]}"
        echo external >"$unit"
        if cb_engine rollback "$spec" "$state" bark system 2>"$box/log"; then exit 1; fi
        [[ $(<"$unit") == external && $(<"${stage[0]}/new") == current ]]
        echo archive >"$unit"
        # 回退已经撤销新建的计划，尚未恢复旧通知文件，再次强杀后不应反向重放已撤销项。
        inject_fault rollback rollback "$spec" "$state" bark system
        [[ ! -e $flags && ! -e $notify && $(<"$unit") == archive && $(<"$db") == archive ]]
        # 走实际恢复入口。先取消，随后确认回退，并在重新预览时模拟重启后的规则变化。
        ui_title() { :; }; ui_restore_point() { :; }; ui_warn() { :; }; ui_feedback() { :; }
        ui_row() { :; }; cb_ui_names() { :; }; cb_ui_name() { :; }
        stat() {
            if [[ $* == "-c %a:%u $pending" ]]; then command stat -c '%a:0' "$pending"
            else command stat "$@"; fi
        }
        yesno() { return 1; }
        cb_restore "$spec" bark system >"$box/log" 2>&1
        [[ ! -e $box/events && ! -e $box/running && ! -e $notify ]]
        yesno() { return 0; }
        cb_sysinfo() { echo '{"time":"none","ufw":["1234/tcp/4"]}'; }
        cb_tcp_unset_plan() { return 1; }
        if cb_restore "$spec" bark system >"$box/log" 2>&1; then exit 1; fi
        grep -q '重新生成恢复计划' "$box/log"
        [[ $(<"$box/events") == $'locked\nstarted' && -f $box/running ]]
        jq -e '.phase=="preparing" and (has("publishing")|not)' "$pending" >/dev/null
        [[ $(<"$db") == current && $(<"$unit") == current && $(<"$notify") == current && ! -e $flags && ! -e $store/policy.json ]]
        args[1]=$(mktemp -d "$box/retry.XXXXXXXX")
        cb_engine preview "${args[@]}" >/dev/null
        cb_engine apply "${args[@]}"
        jq -e '.phase=="services" and (has("publishing")|not)' "$pending" >/dev/null
        [[ $(<"$db") == archive && $(<"$unit") == archive && ! -e $notify && -s $flags && $(cb_policy) == "$next" ]]
        [[ -z $(find "$live" -name '.component-*' -print -quit) ]]
        rm "$pending"
    ); done
    echo 'PASS 单点及组合恢复在发布和回退时两次遭 SIGKILL，拒绝链接及外部改动，回退后可重新发布'
)
daily_os_only
daily_json >"$flags"
daily_render 03:15 >"$box/tab"
info=$(STATE_DIR=$live$STATE_DIR cb_sysinfo system)
good=$(save system)
(
    source operations/restore.sh
    ACME=$box/acme XRAY=/xray UNIT=/xray.service SITE=/site
    AGH_BIN=/agh AGH_UNIT=/agh.service AGH_CONF=/agh.yaml
    BARK_BIN=/bark BARK_UNIT=/etc/systemd/system/bark-server.service BARK_DATA=/var/lib/bark-server
    ui_title() { :; }
    ui_restore_point() { :; }
    ui_row() { echo "$*"; }
    ui_warn() { echo "$*"; }
    ui_pause() { :; }
    ui_report() { :; }
    cb_ui_names() { echo system; }
    cb_resume() { :; }
    cb_tcp_unset_plan() { :; }
    cb_preflight() { declare -gA CB_SVC=(); declare -ga CB_SVC_PARAMS=(); }
    cb_before() { touch "$box/backup-started"; return 1; }
    yesno() { touch "$box/confirmed"; }
    lock_manager() {
        if [[ $fault == late ]]; then cat "$box/independent" >>"$box/tab"; fi
    }
    printf '5 1 * * * %s --cron --home %s\n' "$ACME" "$box" >"$box/independent"
    cp "$flags" "$box/original"
    systemctl() {
        case $* in
            'is-active --quiet cron'|'enable --now cron') [[ $fault != stopped ]] ;;
            'is-enabled cron') echo enabled ;;
            *) return 91 ;;
        esac
    }
    fault=ok
    (
        # 合成两份合法的 Bolt 元页。仅变更事务号和校验值，模拟回退后重启 Bark。
        live=$box/bark-retry BARK_SERVICE=bark-server
        db=$live$BARK_DATA/bark.db
        mkdir -p "${db%/*}" "$live${BARK_UNIT%/*}" "$box/raw-plan"
        echo unit >"$live$BARK_UNIT"; echo archive >"$db"
        point=$(cb_capture manual retry bark)
        progress=$live/root/bak/components/.restore-$point.json
        bolt() {
            python3 -IB - "$db" "$1" <<'PY'
import struct, sys
from pathlib import Path
data = bytearray(8192)
for i in range(2):
    p = 4096*i
    struct.pack_into('<QHHIIII', data, p, i, 4, 0, 0, 0xed0cdaed, 2, 4096)
    struct.pack_into('<Q', data, p+64, 3 if i else int(sys.argv[2]))
    checksum = 14695981039346656037
    for b in data[p+16:p+72]:
        checksum = ((checksum ^ b)*1099511628211) & ((1 << 64)-1)
    struct.pack_into('<Q', data, p+72, checksum)
Path(sys.argv[1]).write_bytes(data)
PY
        }
        stat() {
            if [[ $* == "-c %a:%u $progress" ]]; then command stat -c '%a:0' "$progress"
            else command stat "$@"; fi
        }
        cb_before() { :; }
        cb_quiesce() { return 1; }
        cb_xray_removed() { return 1; }
        yesno() { :; }
        interrupted() {
            if cb_restore "$point" bark >"$box/log" 2>&1; then exit 1; fi
            grep -q '暂停写入失败' "$box/log"
        }
        bolt 2
        args=("$point" "$box/raw-plan" "$(cb_sysinfo bark)" bark)
        cb_engine preview "${args[@]}" >/dev/null
        interrupted
        # 旧版记录仅存原始字节摘要。原件不变时仍可重试。
        jq --slurpfile old "$box/raw-plan/plan.json" '.prior=$old[0].version' "$progress" >"$box/old"
        mv "$box/old" "$progress"
        interrupted
        grep -q '重新生成恢复计划' "$box/log"
        bolt 4
        for op in recheck apply; do
            if cb_engine "$op" "${args[@]}" 2>"$box/log"; then exit 1; fi
            grep -q '请重新预览' "$box/log"
        done
        interrupted
        grep -q '重新生成恢复计划' "$box/log"
        echo actual-change >>"$db"
        if cb_restore "$point" bark >"$box/log" 2>&1; then exit 1; fi
        grep -q '文件再次变更' "$box/log"
        echo 'PASS 回退重试兼容旧记录和 Bark 空事务，发布前仍逐字节复核，真实变更拒绝重试'
    )
    cb_restore "$good" system >"$box/log" 2>&1
    grep -q '无需恢复' "$box/log"
    fault=stopped
    if cb_restore "$good" system >"$box/log" 2>&1; then exit 1; fi
    grep -q 'cron 未运行' "$box/log"
    fault=ok
    cat "$box/independent" >>"$box/tab"
    if cb_restore "$good" system >"$box/log" 2>&1; then exit 1; fi
    grep -q '未合并' "$box/log"
    [[ ! -e $box/confirmed && ! -e $box/backup-started ]]
    tail -n 1 "$box/tab" | cmp - "$box/independent"
    echo 'PASS 维护文件和时间相同仍核对实际任务，不把 cron 停止或独立续期冲突报告为一致'
    (
        # 没有 daily.json 的主机设置和仅含备份策略的包都显示 time=none，核对范围不同。
        live=$box/no-plan
        mkdir -p "$live$STATE_DIR"
        cb_sysinfo() { echo '{"time":"none","ufw":[]}'; }
        : >"$box/tab"
        echo '{"installed":true,"mode":"enforce"}' >"$live$STATE_DIR/security.json"
        point=$(cb_capture manual no-plan system)
        cb_restore "$point" system >"$box/log" 2>&1
        grep -q '无需恢复' "$box/log"
        cp "$box/independent" "$box/tab"
        if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '未合并' "$box/log"
        cmp "$box/independent" "$box/tab"
        # 系统中的其他文件有变化，仍要核对没有归档计划的场景。
        guard_validate() { :; }
        echo '{"installed":false,"mode":"off"}' >"$live$STATE_DIR/security.json"
        if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '未合并' "$box/log"
        [[ ! -e $box/confirmed && ! -e $box/backup-started ]]
        : >"$box/tab"
        fault=late
        if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '确认期间维护任务已变化' "$box/log"
        [[ -e $box/confirmed && ! -e $box/backup-started ]]
        cmp "$box/independent" "$box/tab"
        fault=ok
        (
            command() { if [[ $* == '-v crontab' ]]; then return 1; fi; builtin command "$@"; }
            crontab() { exit 91; }
            if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
            [[ -e $box/backup-started ]]
        )
        rm "$box/confirmed" "$box/backup-started"
        rm "$live$STATE_DIR/security.json"
        original=$(cb_policy)
        cb_engine policy-write "$(jq '.keep=3' <<<"$original")" "$original"
        point=$(cb_capture manual policy system)
        cb_restore "$point" system >"$box/log" 2>&1
        grep -q '无需恢复' "$box/log"
        cb_engine policy-write "$original" "$(cb_policy)"
        cb_before() { :; }
        cb_restore "$point" system >"$box/log" 2>&1
        grep -q '备份策略已恢复' "$box/log"
        [[ $(cb_policy | jq -r .keep) == 3 && ! -e $live$STATE_DIR/daily.json ]]
        cmp "$box/independent" "$box/tab"
        rm "$box/confirmed"
        echo 'PASS 无归档计划的主机设置仍检查独立任务，单独恢复备份策略不接管任务'
    )
    (
        # 归档系统设置和 Bark，只有注册库变化。计划不会重写，预览和确认后仍应验证。
        live=$box/combined store=$box/combined/root/bak/components
        mkdir -p "$live$STATE_DIR" "$live$BARK_DATA" "$live${BARK_UNIT%/*}"
        flags=$live$STATE_DIR/daily.json
        daily_os_only
        daily_json >"$flags"
        daily_render 03:15 >"$box/unified"
        cp "$box/unified" "$box/tab"
        echo unit >"$live$BARK_UNIT"
        echo archived >"$live$BARK_DATA/bark.db"
        point=$(cb_capture manual combined bark system)
        echo current >"$live$BARK_DATA/bark.db"
        lock_manager() {
            case $fault in
                late) cat "$box/independent" >>"$box/tab" ;;
                stop-late) fault=stopped ;;
                missing-late) rm "$live$AGH_BIN" ;;
            esac
        }
        for fault in acme stopped late stop-late ok; do
            rm -f "$box/confirmed" "$box/backup-started"
            cp "$box/unified" "$box/tab"
            if [[ $fault == acme ]]; then cat "$box/independent" >>"$box/tab"; fi
            # 健康对照组允许走到备份替身，替身会停止后续写入。
            if cb_restore "$point" bark system >"$box/log" 2>&1; then exit 1; fi
            case $fault in
                acme|stopped) [[ ! -e $box/confirmed ]]; grep -q '当前维护任务异常' "$box/log" ;;
                late|stop-late) [[ -e $box/confirmed ]]; grep -q '确认期间维护任务已变化' "$box/log" ;;
                ok) [[ -e $box/confirmed && -e $box/backup-started ]] ;;
            esac
            if [[ $fault != ok ]]; then [[ ! -e $box/backup-started ]]; fi
            [[ ! -e $store/.restore-$point.json && $(<"$live$BARK_DATA/bark.db") == current ]]
        done
        echo 'PASS 联合恢复只有应用变化时，预览和确认后仍拒绝独立任务及 cron 停止'
        rm "$box/confirmed" "$box/backup-started"
        daily_none
        DAILY_AGH=true
        daily_json >"$flags"
        daily_render 03:15 >"$box/tab"
        point=$(cb_capture manual dependency system)
        for scenario in same changed; do
            if [[ $scenario == changed ]]; then
                daily_os_only
                daily_json >"$flags"
                cp "$box/unified" "$box/tab"
            fi
            if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
            grep -q 'AdGuard Home 维护计划' "$box/log"
            [[ ! -e $box/confirmed && ! -e $box/backup-started ]]
        done
        touch "$live$AGH_UNIT" "$live$AGH_BIN"
        chmod 700 "$live$AGH_BIN"
        echo sample >"$live$AGH_CONF"
        fault=missing-late
        if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '确认期间维护依赖已变化' "$box/log"
        [[ -e $box/confirmed && ! -e $box/backup-started && ! -e $store/.restore-$point.json ]]
        cmp "$box/unified" "$box/tab"
        rm "$box/confirmed"
        echo 'PASS 完整模式拒绝恢复缺组件的计划，覆盖无差异、仅计划变化和确认时程序丢失'
    )
    (
        # 只恢复配置和单元时不会下载程序。整机补装能补齐所选程序，ACME 自带程序及记录。
        src=$box/candidate cb_host=$box/target ACME=/acme CERT_DIR=/cert
        mkdir -p "$src$STATE_DIR" "$src$BARK_DATA" "$src${BARK_UNIT%/*}" "$src$CERT_DIR/.acme" "$cb_host"
        touch "$src$UNIT" "$src$AGH_UNIT" "$src$BARK_UNIT" "$src$ACME"
        chmod 700 "$src$ACME"
        echo sample >"$src$AGH_CONF"
        echo device >"$src$BARK_DATA/bark.db"
        echo site.example >"$src$CERT_DIR/.acme/active"
        daily_none
        DAILY_AGH=true DAILY_XRAY=true DAILY_GEO=true DAILY_BARK=true DAILY_ACME=true
        daily_json | jq . >"$src$STATE_DIR/daily.json"
        cb_daily_validate "$src" 03:15 locked 1
        for bin in "$AGH_BIN" "$XRAY" "$BARK_BIN"; do
            if cb_daily_validate "$src" 03:15 locked 0 >"$box/log" 2>&1; then exit 1; fi
            touch "$cb_host$bin"
            chmod 700 "$cb_host$bin"
        done
        cb_daily_validate "$src" 03:15 locked 0
        # 计划重试不会再发布单元，不能仅凭归档中有单元通过依赖检查。
        if retry=daily cb_daily_validate "$src" 03:15 locked 0 >"$box/log" 2>&1; then exit 1; fi
        grep -q 'AdGuard Home 维护计划' "$box/log"
        rm "$src$CERT_DIR/.acme/active"
        if cb_daily_validate "$src" 03:15 locked 1 >"$box/log" 2>&1; then exit 1; fi
        grep -q 'ACME 续期计划' "$box/log"
        echo 'PASS 完整恢复区分整机补装和只恢复配置，续期必须有受管 ACME 记录'
    )
    daily_none
    DAILY_GEO=true
    daily_json >"$flags"
    mkdir -p "$box/blank"
    touch "$box/blank$UNIT" "$box/blank$XRAY"
    chmod 700 "$box/blank$XRAY"
    cb_host=$box/blank cb_daily_validate "$live" 04:10 preview >"$box/log"
    grep -q '当前维护项目.*未配置' "$box/log"
    grep -q '恢复后项目.*GeoIP/GeoSite' "$box/log"
    if grep -q '重启整机' "$box/log"; then exit 1; fi
    cp "$flags" "$box/untouched"
    for fault in legacy acme late; do
        daily_render 04:10 >"$box/tab"
        case $fault in
            legacy) : >"$box/tab"; echo "10 4 * * * root /bin/bash $box/panel --daily" >"$DAILY_JOB" ;;
            acme) cat "$box/independent" >>"$box/tab" ;;
        esac
        if cb_restore "$good" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '当前维护项目.*GeoIP/GeoSite' "$box/log"
        grep -q '恢复后项目.*系统软件包' "$box/log"
        grep -q '自动重启整机' "$box/log"
        if [[ $fault == late ]]; then
            [[ -f $box/confirmed ]]
            grep -q '确认期间维护任务已变化' "$box/log"
        else
            [[ ! -e $box/confirmed ]]
            grep -q '维护任务冲突' "$box/log"
        fi
        [[ ! -e $box/backup-started && ! -e $store/.restore-$good.json ]]
        cmp "$flags" "$box/untouched"
        if [[ $fault == legacy ]]; then rm "$DAILY_JOB"
        else tail -n 1 "$box/tab" | cmp - "$box/independent"; fi
    done
    cp "$box/original" "$flags"
    (
        # 复现旧版开关已发布、cron 未能启动、用户稍后按同一范围重试。
        live=$box/retry flags=$box/retry$STATE_DIR/daily.json store=$box/retry/root/bak/components
        BARK_SERVICE=bark-server fault=ok
        mkdir -p "$live$STATE_DIR"
        echo fixture >"$box/panel"
        crontab() {
            case $1 in -l) cat "$box/tab" ;; -) cat >"$box/tab" ;; *) return 92 ;; esac
        }
        cb_xray_removed() { return 1; }
        cb_before() { :; }
        cb_quiesce() { :; }
        cb_activate() { :; }
        cb_sysinfo() {
            local t=off
            if [[ -s $box/tab ]]; then t=$(xm_schedule_time) || return 1; fi
            printf '{"time":"%s","ufw":[]}\n' "$t"
        }
        stat() {
            if [[ $* == "-c %a:%u $store/.restore-"* ]]; then command stat -c '%a:0' "$3"
            else command stat "$@"; fi
        }
        daily_os_only
        daily_json | jq 'del(.bark)' >"$flags"
        cp "$flags" "$box/five"
        daily_render 03:15 >"$box/tab"
        point=$(save system)
        pending_file=$store/.restore-$point.json
        daily_none
        daily_json >"$flags"
        : >"$box/tab"
        fault=stopped
        if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '当前维护项目.*全部停用' "$box/log"
        grep -q '恢复后项目.*系统软件包' "$box/log"
        grep -q '自动重启整机' "$box/log"
        jq -e '.phase=="daily"' "$pending_file" >/dev/null
        cmp "$flags" "$box/five"
        cp "$box/tab" "$box/failed-tab"
        fault=ok
        daily_json >"$flags"
        if cb_restore "$point" system >"$box/log" 2>&1; then exit 1; fi
        grep -q '文件再次变更' "$box/log"
        cmp "$box/tab" "$box/failed-tab"
        [[ -f $pending_file ]]
        cp "$box/five" "$flags"
        cb_restore "$point" system >"$box/log" 2>&1
        grep -q '待重试.*每日维护计划' "$box/log"
        [[ ! -e $pending_file ]]
        cmp "$flags" "$box/five"
        cb_restore "$point" system >"$box/log" 2>&1
        grep -q '无需恢复' "$box/log"
        echo 'PASS 旧版计划恢复保留原文，预览提示重启，重试拒绝外部变更，完成后再次恢复无差异'
    )
)
echo 'PASS 系统恢复在写入前拒绝旧表、独立续期及确认期间新增的独立任务'
: >"$box/tab"
broken=$(save bark system)
[[ -f $store/$good/system.tar.gz && -f $store/$broken/system.tar.gz ]]
[[ $(save bark system) == same ]]
cb_engine verify "$broken" 2>"$box/log"
grep -q '维护计划时间与项目开关不一致' "$box/log"
cb_engine inventory-check >"$box/summary" 2>"$box/log"
grep -q '不能自动恢复' "$box/log"
sizes="1|$(stat -c %s "$store/$good/system.tar.gz") B|1|$(stat -c %s "$store/$broken/system.tar.gz") B"
[[ $(cut -d'|' -f11- "$box/summary") == "$sizes" ]]
[[ $(cb_engine space | cut -d'|' -f12-) == "$sizes" ]]
cb_engine details "$broken" >"$box/details"
grep -q '仅供核对，不能自动恢复' "$box/details"
if grep -q '已停用' "$box/details"; then exit 1; fi
[[ $(cb_available "$broken" restore 2>"$box/log") == bark ]]
rows=$(cb_engine choices)
[[ $(awk '$3!="skip"&&$1=="system"{print $2}' <<<"$rows") == "$good" ]]
grep -Fqx $'system\t'"$broken"$'\tskip\t维护计划时间与项目开关不一致' <<<"$rows"
for spec in "$broken" "mix:system=$broken"; do
    tmp=$(mktemp -d "$box/check.XXXXXXXX")
    if cb_engine preview "$spec" "$tmp" "$info" system 2>"$box/log"; then exit 1; fi
    grep -q '维护计划时间与项目开关不一致' "$box/log"
done
echo 'PASS 计划行缺失时仍可备份和校验，保留有效计划，单点与组合恢复只排除异常系统设置'

# cron 仍在但项目全关、文件损坏、权限不合规也不能替代有效计划。
daily_render 03:15 >"$box/tab"
daily_none
daily_json >"$flags"
disabled=$(save system)
echo '{' >"$flags"
invalid=$(save system)
daily_os_only
daily_json >"$flags"
chmod 644 "$flags"
mode=$(save system)
for id in "$disabled" "$invalid" "$mode" "$broken"; do
    [[ -f $store/$id/system.tar.gz ]]
done
[[ $(cb_engine choices | awk '$3!="skip"&&$1=="system"{print $2}') == "$good" ]]
cb_engine verify "$good"
# 合法的旧五项设置且全部关闭时，停用计划仍是可恢复的新副本。
chmod 600 "$flags"
: >"$box/tab"
daily_none
daily_json | jq -c 'del(.bark)' >"$flags"
off=$(save system)
[[ ! -d $store/$good && -f $store/$off/system.tar.gz && -f $store/$broken/system.tar.gz ]]
tmp=$(mktemp -d "$box/check.XXXXXXXX")
cb_engine preview "$off" "$tmp" "$info" system
cb_daily_validate "$tmp/root" "$(jq -r .time "$tmp/plan.json")"
echo 'PASS 拒绝损坏、权限错误和开关冲突的计划，兼容五项旧格式与主动关闭计划'

# 默认轮换额度下，连续生成七个不同的异常副本也不能挤掉原来的计划。
live=$box/defaults flags=$box/defaults$STATE_DIR/daily.json
mkdir -p "$live$STATE_DIR"
daily_os_only
daily_json >"$flags"
daily_render 03:15 >"$box/tab"
good=$(save system)
: >"$box/tab"
for n in {1..7}; do
    daily_json | jq --argjson n "$n" '.agh=($n%2==1) | .geo=($n%4>=2) | .bark=($n>=4)' >"$flags"
    [[ $(save system) != same ]]
done
points=("$live"/root/bak/components/*/system.tar.gz)
[[ ${#points[@]} == 8 && $(cb_engine choices | awk '$3!="skip"&&$1=="system"{print $2}') == "$good" ]]
[[ $(cb_engine inventory-check 2>"$box/log" | cut -d'|' -f11,13) == '1|7' ]]
echo 'PASS 默认保留 7 份时，唯一可恢复的计划不被连续生成的不一致副本淘汰'
