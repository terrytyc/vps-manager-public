#!/usr/bin/env bash
# 用完整离线构建物模拟两个版本，只把执行测试的入口重定向到临时目录。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL script-update line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/run/lock|$box/lock|g;s|/var/tmp|$box/tmp|g;s|/root/|$box/root/|g;s|/etc/|$box/etc/|g" "$1")
SELF=$box/root/config_xray.sh
OVERVIEW_SESSION=$box/session
mkdir -p "$box"/{lock,tmp,root,release,session} "$STATE_DIR"
install -m 700 "$1" "$SELF"
echo '{}' >"$STATE_DIR/settings.json"
# 只在完整文件的 SHA-256 一致时跳过更新。
python3 -IB - "$1" "$box" <<'PY'
from pathlib import Path
import hashlib, re, sys
current = Path(sys.argv[1]).read_bytes()
box = Path(sys.argv[2])
(box/'release/config_xray.sh').write_bytes(current)
updated = re.sub(rb'(?m)^SCRIPT_VERSION=.*$', b'# updated release\nSCRIPT_VERSION=VERSION_PLACEHOLDER', current)
digest = hashlib.sha256(updated).hexdigest()[:12].encode()
(box/'new').write_bytes(updated.replace(b'VERSION_PLACEHOLDER', b'v3-' + digest))
PY
checksum() { (cd "$box/release" && sha256sum config_xray.sh >config_xray.sh.sha256); }
checksum
curl() { touch "$box/unexpected"; exit 91; }
systemctl() { touch "$box/unexpected"; exit 91; }
script_update_fetch() {
    case $1 in
        config_xray.sh|config_xray.sh.sha256) cp "$box/release/$1" "$2" ;;
        *) touch "$box/unexpected"; exit 91 ;;
    esac
}
yesno() {
    touch "$box/asked"
    case $decision in
        cancel) return 1 ;;
        replace) echo '# concurrent revision' >>"$SELF" ;;
        changed) echo '# changed after confirmation' >>"$WORK/release.sh" ;;
    esac
    return 0
}
# 不用 if 调用事务，保留入口脚本的 errexit 语义。
run_update() {
    local mode=$1 expected=$2 decision=${3:-none} rc WORK
    WORK=$(mktemp -d "$box/session/work.XXXXXXXX")
    rm -f "$box/asked"
    trap - ERR
    set +e
    (
        set -Eeuo pipefail
        if [[ $mode == nested ]]; then
            ui_run system_ui <<<$'8\n0'
            touch "$box/continued"
        else script_update "$mode"; fi
    ) </dev/null >"$box/output" 2>&1
    rc=$?
    set -e
    trap 'echo "FAIL script-update line $LINENO" >&2' ERR
    [[ ! -e $box/unexpected && $(<"$STATE_DIR/settings.json") == '{}' ]]
    if [[ $expected == ok ]]; then [[ $rc == 0 ]]; else ((rc!=0)); fi
    if [[ $decision == none ]]; then [[ ! -e $box/asked ]]; fi
    if [[ $decision != none && $decision != accept ]]; then [[ -e $box/asked ]]; fi
}
unchanged() {
    cmp "$1" "$SELF"
    [[ ! -f $OVERVIEW_SESSION/.script-updated ]]
    [[ -z $(find "$box/root/bak" -type f -print -quit 2>/dev/null || :) ]]
}
run_update apply ok
unchanged "$1"
# 同一个版本标识下，本地文件发生变化也应提示更新。
echo '# local change' >>"$SELF"
run_update apply ok cancel
grep -q '版本号相同，但文件内容不同' "$box/output"
if grep -q '更新完成' "$box/output"; then exit 1; fi
grep -Fxq '# local change' "$SELF"
cp "$1" "$SELF"
cp "$box/new" "$box/release/config_xray.sh"
checksum
run_update check ok
unchanged "$1"
run_update apply ok cancel
unchanged "$1"
echo 'PASS 同版不更新，仅检查和取消更新均保留原件、不创建备份'

printf 'invalid\n' >"$box/release/config_xray.sh.sha256"
run_update apply fail accept
unchanged "$1"
checksum
echo '# changed after checksum' >>"$box/release/config_xray.sh"
run_update apply fail accept
unchanged "$1"
sed '$iif then' "$box/new" >"$box/release/config_xray.sh"
checksum
run_update apply fail accept
unchanged "$1"
rm "$box/release/config_xray.sh"
run_update apply fail accept
unchanged "$1"
echo 'PASS 校验文件异常、内容不匹配、语法错误和下载失败均不替换脚本'

cp "$box/new" "$box/release/config_xray.sh"
checksum
exec 8>"$box/lock/xray-manager.lock"
flock -n 8
run_update apply fail accept
exec 8>&-
unchanged "$1"
run_update apply fail replace
{ cat "$1"; echo '# concurrent revision'; } >"$box/concurrent"
unchanged "$box/concurrent"
install -m 700 "$1" "$SELF"
run_update apply fail changed
unchanged "$1"
echo 'PASS 其他任务持锁或确认期间正式脚本、下载文件发生变化时停止更新'

touch "$box/root/bak"
run_update apply fail accept
[[ -f $box/root/bak ]]
rm "$box/root/bak"
unchanged "$1"
echo 'PASS 备份目录不可用时不替换脚本'

unit=$box/etc/systemd/system/vps-guard.service
mkdir -p "${unit%/*}"
touch "$unit"
echo '{"installed":false}' >"$STATE_DIR/security.json"
run_update apply fail accept
grep -q '防护单元与安装状态不一致' "$box/output"
unchanged "$1"
rm "$unit" "$STATE_DIR/security.json"
echo 'PASS 防护单元与策略冲突时保留原脚本'

run_update nested ok accept
[[ -f $box/asked && -f $OVERVIEW_SESSION/.script-updated && ! -e $box/continued ]]
cmp "$box/new" "$SELF"
mapfile -t backups < <(find "$box/root/bak" -type f)
[[ ${#backups[@]} == 1 && $(stat -c %a "$SELF") == 700 && $(stat -c %a "${backups[0]}") == 700 ]]
cmp "$1" "${backups[0]}"
echo 'PASS 系统维护 8 更新后保留可执行旧版和设置，多层菜单退出旧进程'

# 防护仅记调用顺序。新版同步成功但自检失败时，要从正式路径调用恢复后的旧版。
rm "$OVERVIEW_SESSION/.script-updated"
echo '{"installed":true}' >"$STATE_DIR/security.json"
cat >"$box/guard" <<'GUARD'
if [[ ${1:-} == --guard ]]; then
    echo "VERSION-$2" >>"${0%/*}/guard-runs"
    [[ VERSION-$2 != new-check || -f ${0%/*}/healthy ]]
    exit $?
fi
GUARD
for version in old new; do
    input=$1
    if [[ $version == new ]]; then input=$box/new; fi
    sed "s/VERSION/$version/g" "$box/guard" >"$box/mock"
    sed "2r $box/mock" "$input" >"$box/guard-$version"
done
install -m 700 "$box/guard-old" "$SELF"
cp "$box/guard-new" "$box/release/config_xray.sh"
checksum
run_update apply fail accept
cmp "$box/guard-old" "$SELF"
[[ $(tail -4 "$box/root/guard-runs" | paste -sd,) == new-sync,new-check,old-sync,old-check ]]
echo 'PASS 启用防护后新版自检失败，自动恢复原脚本并重新同步和检查旧版防护'
touch "$box/root/healthy"
: >"$box/root/guard-runs"
run_update apply ok accept
cmp "$box/guard-new" "$SELF"
[[ $(tail -2 "$box/root/guard-runs" | paste -sd,) == new-sync,new-check ]]
echo 'PASS 防护恢复正常后可重试更新，从正式路径同步和核验新版防护'
