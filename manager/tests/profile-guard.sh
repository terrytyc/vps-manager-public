#!/usr/bin/env bash
# 只读验证发行包和策略，提交路径用临时主机替身，不接触服务、网络或真实登录记录。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'python3 -ISB -c "import shutil,sys;shutil.rmtree(sys.argv[1])" "$box"' EXIT
trap 'echo "FAIL profile guard line $LINENO" >&2' ERR
panel=$(realpath "$1")
cd "$(dirname "$0")/.."
# shellcheck source=/dev/null
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/etc/systemd/system/|$box/unit/|g" "$panel")
STATE_DIR=$box/policy
mkdir "$STATE_DIR"
policy=$STATE_DIR/security.json
INITIAL_SECURITY=''
profile_security_validate
[[ $(profile_security_label) == 仅观察 ]]
absent=$(profile_security_json)
jq -e '.installed==false and .mode=="off"' <<<"$absent" >/dev/null
for partial in '{}' '{"allow":["home.example"]}' '{"rules":{"ssh":{"limit":4}}}' '{"notify":{"dedup":false}}'; do
    INITIAL_SECURITY=$partial
    [[ $(profile_security_label) == 仅观察 ]]
done
INITIAL_SECURITY='{"installed":false}'
[[ $(profile_security_label) == 未安装 ]]
for invalid in null '[]' '{"mode":"invalid.example"}' '{"mode":"off","mode":"enforce"}' \
    '{"mode":"enforce","installed":false}' '{"mode":"observe","permanent":{}}' \
    '{"mode":"observe","rules":{"ssh":{"limit":false}}}' '{"mode":"off","rules":{"ssh":{"limit":0}}}' \
    '{"mode":"off","rules":{"custom":{"path":"/tmp/invalid.example"}}}' \
    '{"mode":"off","rules":{"custom":{"bad":"invalid.example"}}}' \
    '{"mode":"observe","rules":{"unknown":{}}}' '{"mode":"observe","notify":{"login":"on"}}' \
    '{"mode":"off","notify":{"interval":0}}' '{"mode":"off","allow":["0.0.0.0/0"]}' \
    '{"mode":"off","allow":["::ffff:0:0/96"]}' '{"mode":"off","allow":["a.example","a.example"]}'; do
    INITIAL_SECURITY=$invalid
    if profile_security_validate >"$box/check" 2>&1; then exit 1; fi
    [[ $(<"$box/check") != *invalid.example* ]]
done
echo 'PASS 未指定防护沿用旧行为，策略严格校验，拒绝无效字段、重复项与封禁导入'

# 保留发行包的标签校验和导出，仅提交时注入模拟的系统调用与本地文件路径。
cat >"$box/setup.py" <<'PY'
import contextlib, json, sys
from pathlib import Path
from unittest.mock import Mock
sys.path.insert(0, str(Path.cwd()))
import engine, security
from security import host
folder = Path(sys.argv[1])
host.CONFIG, host.STATE, host.UNIT = (folder / name for name in ("security.json", "runtime", "unit"))
host.safe_file = lambda path, **kw: path.exists()
host.lock = contextlib.nullcontext
host.save = lambda path, cfg: path.write_text(json.dumps(cfg))
security.os.environ["SSH_CONNECTION"] = "203.0.113.8 2222 198.51.100.5 22"
host.resolve = lambda name: {"private.example": []}[name]
security.os.geteuid = lambda: 0
security.subprocess.run = Mock(side_effect=AssertionError("unexpected external call"))
security.install_deps = Mock()
security.manage_unit = lambda cfg: host.UNIT.write_text(host.UNIT_TEXT)
security.log_file = Mock(side_effect=FileNotFoundError)
security.shutil.which = lambda name: None
if sys.argv[2:] == ["check"]:
    mode = host.load_state().get("mode", "off")
    host.enabled = host.service_active = lambda: mode != "off"
    host.engine_revision = lambda: None
    host.nft_table = lambda: mode == "enforce"
    host.table_rows = lambda: []
    host.matches = lambda rows, active, now: not active
    sys.exit(engine.main(["guard", "check"]))
sys.exit(engine.main(["guard-profile", *sys.argv[2:]]))
PY
eval "$(declare -f vps_engine | sed '1s/^vps_engine /packaged_engine /')"
vps_engine() {
    if [[ $1 == guard-profile && ( $2 == setup || $2 == preflight ) ]]; then python3 -ISB "$box/setup.py" "$STATE_DIR" "${@:2}"
    else packaged_engine "$@"; fi
}
stack_pin_script() { : >"$box/pin"; }
guard_restore() { : >"$box/retained"; }
guard_call() {
    if [[ $1 == check ]]; then python3 -ISB "$box/setup.py" "$STATE_DIR" check
    else [[ $1 == observe ]]; fi
}
(
    MODE=light INITIAL_READY=1 INITIAL_SECURITY='{"rules":{"nginx":{"enabled":true}}}'
    # 只看草稿时不依赖目标主机。真正应用前仅完整模式可等安装 Nginx 后再查默认日志。
    profile_security_validate
    if initial_security_summary >"$box/screen" 2>&1; then exit 1; fi
    MODE=full profile_security_preflight
    INITIAL_SECURITY='{"rules":{"custom":{"enabled":true}}}'
    profile_security_validate
    if MODE=full profile_security_preflight >"$box/screen" 2>&1; then exit 1; fi
    INITIAL_SECURITY='{"mode":"off","rules":{"nginx":{"enabled":true}}}'
    profile_security_preflight
    [[ ! -e $policy && ! -e $STATE_DIR/unit ]]
)
echo 'PASS 草稿与关闭状态不依赖日志，仅安装 Nginx 时允许预检缺少默认日志'
INITIAL_READY=0
INITIAL_SECURITY='{"mode":"enforce","rules":{"ssh":{"limit":3,"duration":0}},"allow":["private.example","192.0.2.0/24"],"notify":{"login":true,"interval":30}}'
guard_setup >"$box/screen" 2>&1
[[ ! -e $policy ]]
INITIAL_READY=1
profile_security_validate
[[ $(profile_security_label) == 主动拦截 ]]
guard_setup >"$box/screen" 2>&1
[[ -e $box/pin && -e $STATE_DIR/unit && $(<"$box/screen") != *private.example* ]]
grep -q '白名单域名解析异常' "$box/screen"
jq -e '.installed and .mode=="enforce" and .rules.ssh.limit==3 and .rules.ssh.duration==0 and
       .rules.ssh.enabled and .notify.login and .notify.interval==30 and .notify.dedup and
       .allow==["private.example","192.0.2.0/24"] and .permanent=={}' "$policy" >/dev/null
jq -e '.mode=="enforce" and .last_us>0 and .temporary=={}' "$STATE_DIR/runtime" >/dev/null
echo 'PASS 初装显式应用防护，保留时间边界，仅保留指定白名单且不回显'

jq '.permanent["192.0.2.9"]={"at":1700000000,"until":0,"source":"manual"}' "$policy" >"$box/bans"
cp "$box/bans" "$policy"
exported=$(profile_security_json)
jq -e --slurpfile previous "$policy" '.==($previous[0]|del(.version,.permanent))' <<<"$exported" >/dev/null
INITIAL_SECURITY=$exported
profile_security_validate
INITIAL_SECURITY='{"mode":"off"}'
guard_setup
[[ -e $box/retained ]]
cmp "$policy" "$box/bans"
if vps_engine guard-profile setup <<<"$INITIAL_SECURITY" >"$box/log" 2>&1; then exit 1; fi
cmp "$policy" "$box/bans"
chmod 0644 "$policy"
if profile_security_json >"$box/log" 2>&1; then exit 1; fi
rm "$policy"
ln -s "$box/bans" "$policy"
if profile_security_json >"$box/log" 2>&1; then exit 1; fi
rm "$policy" "$STATE_DIR/unit"
if guard_setup >"$box/log" 2>&1; then exit 1; fi
[[ ! -e $policy ]]
rm "$STATE_DIR/runtime"
guard_setup >"$box/log" 2>&1
[[ $(profile_security_label) == 关闭 && -e $STATE_DIR/unit ]]
jq -e '.installed and .mode=="off"' "$policy" >/dev/null
(
    # 手动暂停后即使保留了卸载清单，也不能覆盖当前防护。
    echo '{}' >"$STATE_DIR/uninstalled.json"
    INITIAL_SECURITY=$exported
    [[ $(initial_security_mode) == 保留现有策略 ]]
    guard_setup
    jq -e '.installed and .mode=="off"' "$policy" >/dev/null
    rm "$STATE_DIR/uninstalled.json"
)
rm "$policy" "$STATE_DIR/unit" "$STATE_DIR/runtime" "$box/pin"
INITIAL_SECURITY=$absent
guard_setup >"$box/log" 2>&1
[[ $(profile_security_label) == 未安装 && ! -e $STATE_DIR/unit && ! -e $STATE_DIR/runtime && ! -e $box/pin ]]
jq -e '.installed==false and .mode=="off"' "$policy" >/dev/null
rm "$box/retained"
touch "$STATE_DIR/settings.json"
INITIAL_READY=0 INITIAL_SECURITY=''
guard_setup
[[ -e $box/retained ]]
echo 'PASS 导出排除历史封禁，保留现有策略，拒绝异常文件和孤立状态，区分关闭与未安装'

INITIAL_READY=1 MODE=light INITIAL_SECURITY='{"rules":{"nginx":{"enabled":true}}}'
profile_security_preflight
[[ $(initial_security_mode) == 保留现有策略 ]]
INITIAL_SECURITY=$exported
guard_setup
jq -e '.installed==false' "$policy" >/dev/null
if vps_engine guard-profile setup <<<"$INITIAL_SECURITY" >"$box/log" 2>&1; then exit 1; fi
# 整机卸载后，正式提交时 settings.json 已经重新生成，旧防护仍是卸载状态。
echo '{}' >"$STATE_DIR/uninstalled.json"
[[ $(initial_security_mode) == 主动拦截 ]]
profile_security_preflight
guard_setup >"$box/log" 2>&1
jq -e '.installed and .mode=="enforce" and .rules.ssh.limit==3 and .permanent=={} and
       .allow==["private.example","192.0.2.0/24"]' "$policy" >/dev/null
jq -e '.temporary=={}' "$STATE_DIR/runtime" >/dev/null
[[ -e $STATE_DIR/unit && -e $box/pin ]]
echo 'PASS 单独卸载保留原选择，完整卸载后重装应用导入策略及指定白名单'
