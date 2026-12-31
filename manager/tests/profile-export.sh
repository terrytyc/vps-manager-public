#!/usr/bin/env bash
# 单文件脚本端到端导出与回读。只替换系统路径、管理锁和 cron 时间来源。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL profile-export line $LINENO" >&2' ERR
# shellcheck source=/dev/null
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/etc/systemd/system/vps-guard.service|$box/guard.service|g" "$1")
WORK=$box/tmp STATE_DIR=$box/state INITIAL_FILE=$box/vps-install.json
AGH_BIN=$box/agh AGH_UNIT=$box/agh.service AGH_CONF=$box/agh.yaml
mkdir "$WORK" "$STATE_DIR" "$box/etc" "$box/etc/sysctl.d"
touch "$AGH_BIN" "$AGH_UNIT" "$STATE_DIR/AdGuardHome.stopped"
chmod 700 "$AGH_BIN"
systemctl() { exit 90; }
lock_manager() { [[ $* == read ]]; }
daily_checked_time() { [[ $1 == inspect ]]; if daily_enabled; then printf 21:27; else return 1; fi; }
tuning_root() { printf '%s/' "$box"; }
# 只生成临时密钥、密码摘要和通知令牌，不把测试值传入外部命令参数。
echo '{"domain":"original.example"}' >"$INITIAL_FILE"
defaults
DOMAIN=test.example
initial_random
PRIV=$(openssl genpkey -algorithm X25519 -outform DER | tail -c 32 | base64 | tr -d '=\n' | tr '/+' '_-')
P_VIS=0 P_REAL=0 P_TLS=0 LAST_P_VIS=7788 LAST_P_REAL=6677 LAST_P_TLS=5566 REAL_PATH=/custom
validate_settings
save_state "$STATE_DIR/settings.json"
token=$(openssl rand -hex 15)
printf '{"enabled":false,"token":"%s","use_default":false}\n' "$token" >"$STATE_DIR/notify.json"
hash='$2b$12$'$(openssl rand -hex 27 | head -c 53)
printf 'users:\n  - name: root\n    password: "%s"\n' "$hash" >"$AGH_CONF"
cat >>"$AGH_CONF" <<'YAML'
dns:
  upstream_dns: ["1.1.1.1"]
  bootstrap_dns: ["8.8.8.8"]
  fallback_dns: ["9.9.9.9", "1.0.0.1", "192.0.2.29"]
YAML
printf '%s\n' '{"mode":"enforce","rules":{"ssh":{"limit":4}},"allow":["192.0.2.10"],"notify":{"login":true}}' |
  (cd "$(dirname "$0")/.." && python3 -B -c '
import json,sys
from security.rules import profile_config
json.dump(profile_config(json.load(sys.stdin)),sys.stdout)') >"$STATE_DIR/security.json"
daily_none
DAILY_OS=true DAILY_GEO=true
daily_json >"$STATE_DIR/daily.json"
tuning_render 8192 >"$box/etc/sysctl.d/99-xray.conf"
out=$box/log
old_priv=$PRIV
safe_output() {
    [[ $(<"$out") != *"$old_priv"* && $(<"$out") != *"$hash"* && $(<"$out") != *"$token"* &&
       $(<"$out") != *192.0.2.29* && $(<"$out") != *192.0.2.10* ]]
}
profile_export_ui <<<n >"$out" 2>&1
[[ ! -e $box/.vps-install && ! -e $WORK/initial-agh.yaml ]]
cli_args_valid --export-profile
if cli_args_valid --export-profile "$box"; then exit 1; fi
profile_export_ui <<<y >"$out" 2>&1
safe_output
files=("$box"/vps-install.*.*.json)
file=${files[0]}
[[ ${#files[@]} == 1 && -f $file && ! -L $file && $(stat -c %a:%h "$file") == 600:1 &&
   $(<"$out") == *"$file"* && $(<"$INITIAL_FILE") == '{"domain":"original.example"}' ]]
jq -e '.bark_enabled==false and .adguard_dns.fallback_dns[2]=="192.0.2.29" and
  .security.mode=="enforce" and .security.notify.login and .security.rules.ssh.limit==4 and
  .security.allow==["192.0.2.10"] and (.security|has("permanent")|not) and
  .maintenance=={"items":["os","geo"],"time":"21:27"} and .tuning=={"queue_depth":8192}
  and .vision_port==0 and .reality_port==0 and .tls_port==0 and .reality_path=="/custom"
  and .last_vision_port==7788 and .last_reality_port==6677 and .last_tls_port==5566' "$file" >/dev/null
defaults
initial_read "$file" full
[[ $INSTALL_BARK_TOKEN == "$token" && $INSTALL_AGH_HASH == "$hash" && $PRIV == "$old_priv" && $P_VIS == 0 ]]
validate_settings
save_state "$box/saved"
jq -es '.[0]==.[1]' "$box/saved" "$STATE_DIR/settings.json" >/dev/null
(
    STATE_DIR=$box/new
    mkdir "$STATE_DIR"
    initial_notify
    notify_read
    [[ $bn_enabled == false && $bn_token == "$token" ]]
)
echo 'PASS 完整模式导出后重新导入，保留身份、停用入口、DNS、通知开关、防护、维护与调优'
(
    mkdir "$box/legacy"
    cp -r "$STATE_DIR" "$box/legacy/state"
    STATE_DIR=$box/legacy/state INITIAL_FILE=$box/legacy/vps-install.json
    echo '{"agh":true,"bark":true}' >"$STATE_DIR/stack.json"
    echo '{"enabled":true,"token":""}' >"$STATE_DIR/notify.json"
    profile_export >"$out" 2>&1
    safe_output
    legacy=("$box"/legacy/vps-install.*.*.json)
    jq -e '.bark_enabled==false and .bark_token==""' "${legacy[0]}" >/dev/null
    initial_read "${legacy[0]}" full
    [[ -z $INSTALL_BARK_TOKEN && $INSTALL_BARK_ENABLED == false && $INSTALL_AGH_HASH == "$hash" ]]
)
echo 'PASS 旧版通知启用但缺少默认设备时按关闭导出，不阻塞其余配置'
has_saved=0 config_policy=读取配置文件
echo '{"domain":"other.example","security":{"mode":"wrong"}}' >"$box/bad"
install_profile <<<"$(printf '1\n%s\n\n0' "$box/bad")" >"$out" 2>&1
[[ $INITIAL_READY == 1 && $INITIAL_SECURITY == *enforce* && $INITIAL_MAINTENANCE == *21:27* &&
   $INITIAL_TUNING == *8192* && $INITIAL_AGH_DNS == *192.0.2.29* && $INSTALL_BARK_ENABLED == false ]]
has_saved=1
install_profile <<<"$(printf '1\n%s' "$file")" >"$out" 2>&1
[[ $PRIV == "$old_priv" && -z $INITIAL_SECURITY$INITIAL_AGH_DNS$INITIAL_TUNING$INITIAL_MAINTENANCE &&
   -z $INSTALL_BARK_TOKEN$INSTALL_AGH_HASH && $INITIAL_READY == 1 ]]
has_saved=0
initial_read "$INITIAL_FILE" full
[[ -z $INITIAL_SECURITY$INITIAL_AGH_DNS$INITIAL_XRAY_DNS$INITIAL_TUNING$INITIAL_MAINTENANCE &&
   -z $INSTALL_BARK_TOKEN && $DNS_JSON == "$(dns_default)" ]]
for bad in '"tuning":null' '"security":[]' '"maintenance":false' '"adguard_dns":123' \
    '"last_vision_port":0' '"last_reality_port":true' '"last_tls_port":65536' '"tls_was_disabled":1' \
    '"security":{"mode":"off","mode":"observe"}' '"bark_enabled":true' '"xray_dns":{"servers":[]}' ; do
    printf '{"domain":"test.example",%s}\n' "$bad" >"$box/bad"
    if (initial_read "$box/bad") >"$out" 2>&1; then exit 1; fi
done
echo '{"mode":"light","server_ip":"192.0.2.1","reality_target":"target.example","tls_was_disabled":true}' >"$box/bad"
if (initial_read "$box/bad") >"$out" 2>&1; then exit 1; fi
echo 'PASS 可省略全部扩展字段，损坏的分组和重复键拒绝导入，取消切换保留草稿'
# 在不同阶段中止时，不应发布残缺文件，也不能覆盖原有导出。
reject_export() {
    if profile_export >"$out" 2>&1; then exit 1; fi
    safe_output
    files=("$box"/vps-install.*.*.json)
    [[ ${#files[@]} == 1 && ${files[0]} == "$file" && -z $(find "$box" -name '.vps-install.*' -print -quit) ]]
}
: >"$STATE_DIR/config.pending-apply"
reject_export
rm "$STATE_DIR/config.pending-apply"
: >"$STATE_DIR/initial.pending.json"
reject_export
rm "$STATE_DIR/initial.pending.json"
chmod 644 "$STATE_DIR/notify.json"
reject_export
chmod 600 "$STATE_DIR/notify.json"
mv "$AGH_CONF" "$box/saved.yaml"
ln -s "$box/saved.yaml" "$AGH_CONF"
reject_export
rm "$AGH_CONF"
printf 'users: []\n' >"$AGH_CONF"
reject_export
rm "$AGH_CONF"
echo '{"agh":true,"bark":true}' >"$STATE_DIR/stack.json"
reject_export
mv "$box/saved.yaml" "$AGH_CONF"
rm "$AGH_UNIT"
reject_export
rm "$AGH_BIN"
reject_export
rm "$STATE_DIR/stack.json"
( profile_tuning_json() { echo '{"unsupported":9}'; }; reject_export )
( profile_security_json() { return 1; }; reject_export )
( initial_read() { return 1; }; reject_export )
( chmod 777 "$box"; reject_export; chmod 700 "$box" )
echo 'PASS 配置待应用、账号异常、权限异常、链接、分组读取或复核失败时不发布残缺文件'
defaults light
SERVER_IP=192.0.2.1 DOMAIN=target.example PRIV=$old_priv
TLS_PATH=/previous-tls/ LAST_P_TLS=5566 TLS_WAS_DISABLED=1
echo '{"agh":false,"bark":false}' >"$STATE_DIR/stack.json"
[[ -s $AGH_CONF && ! -e $AGH_BIN && ! -e $AGH_UNIT ]]
initial_random
validate_settings
save_state "$STATE_DIR/settings.json"
daily_none
daily_json >"$STATE_DIR/daily.json"
rm "$STATE_DIR/security.json" "$box/etc/sysctl.d/99-xray.conf"
profile_export >"$out" 2>&1
safe_output
files=("$box"/vps-install.*.*.json)
[[ ${#files[@]} == 2 && -f $file ]]
for light in "${files[@]}"; do
    if [[ $light == "$file" ]]; then continue; fi
    jq -e '.mode=="light" and .adguard_home==false and .security.installed==false and
      .maintenance.items==[] and .tuning=={} and .tls_path=="/previous-tls/" and
      .last_tls_port==5566 and .tls_was_disabled==true and
      ([has("bark_token"),has("bark_enabled"),has("agh_password_hash"),has("adguard_dns"),
        has("tls_port"),has("domain")]|any|not)' "$light" >/dev/null
    initial_read "$light" light
    [[ $DOMAIN == target.example && $SERVER_IP == 192.0.2.1 && $LIGHT_AGH == 0 && $PRIV == "$old_priv" ]]
    validate_settings
    save_state "$box/light-saved"
    jq -es '.[0]==.[1]' "$box/light-saved" "$STATE_DIR/settings.json" >/dev/null
done
TLS_WAS_DISABLED=0
profile_collect >"$box/temporary-light"
initial_read "$box/temporary-light" light
[[ $TLS_PATH == /previous-tls/ && $LAST_P_TLS == 5566 && $TLS_WAS_DISABLED == 0 ]]
echo 'PASS 轻量模式忽略已卸载 AGH 的残留配置，保留 TLS 路径及停用来源，重复导出互不覆盖'
