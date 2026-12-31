#!/usr/bin/env bash
# 使用真实文件锁。模拟包管理器、防护后端和下载文件，禁止操作外部服务。
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d /tmp/solo-links.XXXXXXXX)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL solo-links line $LINENO" >&2' ERR
python3 -B build.py -o "$box/panel" >/dev/null
# shellcheck source=/dev/null
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/run/lock|$box/lock|g;s|/root/log|$box/log|g" "$box/panel")
WORK=$box/work STATE_DIR=$box/state UI_NOTICE=$box/notice
mkdir "$WORK" "$STATE_DIR" "$box/lock" "$box/log"
touch "$STATE_DIR/security.json"
(
    guard_snapshot() { echo 'snapshot'; }
    guard_revision() { echo unchanged; }
    guard_before() { echo backup >>"$box/actions"; }
    guard_dispatch() {
        if [[ $1 == preview ]]; then echo change; else echo "$*" >>"$box/actions"; fi
    }
    cli_work() { :; }
    ui_warn() { echo "$*" >>"$box/warnings"; }
    lock=$box/lock/xray-manager.lock
    exec 7>"$lock"
    flock 7
    if (lock_manager) 2>"$box/rejected"; then exit 1; fi
    grep -q '正在执行' "$box/rejected"
    rc=0; (lock_manager 0) 2>/dev/null || rc=$?
    [[ $rc == 75 ]]
    for item in off unban unban-all; do
        rm -f "$UI_NOTICE"
        (guard_commit unchanged "$item")
        [[ -f $UI_NOTICE ]]
        (guard_cli "$item") 2>>"$box/warnings"
        [[ $(grep -c "^$item$" "$box/actions") == 2 ]]
    done
    [[ $(wc -l <"$box/actions") == 6 && $(wc -l <"$box/warnings") == 6 ]]
    if (guard_commit unchanged enable) 2>/dev/null; then exit 1; fi
    echo 'PASS exclusive write rejected, emergency UI and CLI available without waiting for backup'
    (sleep 0.4; flock -u 7) &
    child=$!
    (lock_manager read)
    wait "$child"
    (guard_commit unchanged off)
    [[ $(tail -2 "$box/actions") == $'backup\noff' ]]
    flock 7
    if (lock_manager read) 2>"$box/rejected"; then exit 1; fi
    grep -q '等待 3 秒' "$box/rejected"
    echo 'PASS short read waits for writer, times out cleanly and normal safety backup still works'
)
(
    cb_before() { :; }
    os_environment() { os_id=debian; }
    os_job_step() { if [[ $1 == 升级软件包 ]]; then touch "$box/after"; fi; }
    os_kernel_check() { if [[ $scenario == many ]]; then os_kernel_target=6.12-test;return 2;fi; }
    dpkg-query() {
        printf 'base\t2:1.0+deb13u1\tinstalled\nignored\t1.0\tconfig-files\n'
        [[ -f $box/after ]] || { printf 'sudo\t1.9.16p2-3+deb13u8\tinstalled\n'; return; }
        case $scenario in
            today) printf 'sudo\t1.9.16p2-3+deb13u9\tinstalled\n' ;;
            stable) printf 'sudo\t1.9.16p2-3+deb13u8\tinstalled\n' ;;
            bad) printf 'evil %%\t3\tinstalled\n' ;;
            many) printf '%s\t2.0\tinstalled\n' aa bb cc dd ee ff:amd64 ;;
        esac
    }
    DAILY_OS=true DAILY_AGH=false os_log=$box/log/system.log batch_origin=手动
    for scenario in today stable bad many; do
        rm -f "$box/after"
        batch_components=() batch_kinds=() batch_values=() details='' batch_start=$SECONDS failed=0 completed=0 os_pending=0
        batch_system
        [[ $failed == 0 && $completed == 1 ]]
        body=$(batch_summary push "$details")
        case $scenario in
            today) grep -Fxq 'sudo　1.9.16p2-3+deb13u8 → 1.9.16p2-3+deb13u9' <<<"$body" ;;
            stable) [[ $body == *'无变化　系统'* && $body != *'→'* ]] ;;
            bad) [[ $body == *'版本清单不可用'* && $body != *evil* ]] ;;
            many)
                [[ $body == *'另有 2 项'* && $body != *'ff:amd64'* && $body == *'待加载内核 6.12-test'* && $os_pending == 1 ]]
                [[ $(grep -c '→' <<<"$body") == 5 ]]
                grep -Fxq 'ff:amd64　新增 → 2.0' "$os_log"
                grep -Fxq 'sudo　1.9.16p2-3+deb13u8 → 已移除' "$os_log" ;;
        esac
        echo "PASS package log and notification $scenario"
    done
)
(
    curl() { while [[ $1 != -o ]]; do shift;done;cp "$box/bin" "$2"; }
    for flag in 132 124 3 wrong ok; do
        case $flag in
            132) want=非法指令 ;;
            124) want=超时 ;;
            3) want=退出码 ;;
            wrong) want=版本不匹配 ;;
            ok) want='' ;;
        esac
        echo '#!/bin/sh' >"$box/bin"
        case $flag in
            ok) echo 'echo bark-server version v2.4.1' >>"$box/bin" ;;
            wrong) echo 'echo bark-server version v2.3.0' >>"$box/bin" ;;
            *) echo "exit $flag" >>"$box/bin" ;;
        esac
        hash=$(sha256sum "$box/bin"|cut -d' ' -f1)
        row=$(printf 'v2.4.1\t%s\thttps://github.com/finb/bark-server/releases/download/v2.4.1/bark-server_linux_amd64' "$hash")
        if bark_fetch "$WORK/bark.$flag" "$row" 2>"$box/result"; then [[ $flag == ok && $BARK_FETCH_TAG == v2.4.1 ]]
        else [[ -n $want ]] && grep -q "$want" "$box/result" || exit 1;fi
    done
    echo 'PASS Bark startup errors, CPU trap, timeout and mismatched version reported separately'
)
