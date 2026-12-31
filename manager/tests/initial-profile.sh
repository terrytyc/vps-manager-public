#!/usr/bin/env bash
# 构建产物的真实向导。只操作临时草稿，不下载、不连接服务、不显示输入内容。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL initial profile line $LINENO" >&2' ERR
source <(sed '/^SELF=/d; /^main "\$@"$/d' "$1")
INITIAL_FILE=$box/initial.json WORK=$box STATE_DIR=$box/state CERT_DIR=$box/cert CONF=$box/config
AGH_CONF=$box/agh SITE=$box/site BARK_SITE=$box/bark XRAY=$box/xray
mkdir "$STATE_DIR"
has_saved=0 config_policy=未选择
defaults
if (load_config) 2>/dev/null; then exit 1; fi
# 真实 OpenSSL 从模拟的 Xray 随机输出中校验公钥。测试材料只在本次测试生成。
openssl genpkey -algorithm X25519 -outform DER -out "$box/key"
b64url() { tail -c 32 | base64 | tr -d '=\n' | tr '/+' '_-'; }
priv=$(b64url <"$box/key")
pub=$(openssl pkey -inform DER -in "$box/key" -pubout -outform DER | b64url)
cat >"$XRAY" <<'MOCK'
#!/bin/bash
[[ $# == 1 && $1 == x25519 ]] || exit 91
echo call >>"${0%/*}/calls"
printf 'PrivateKey: '
tail -c 32 "${0%/*}/key" | base64 | tr -d '=\n' | tr '/+' '_-'
MOCK
chmod 700 "$XRAY"
install_profile <<<$'2\nfresh.example' >"$box/out"
[[ $INITIAL_READY == 1 && $DOMAIN == fresh.example && ${#SID} == 16 && ${#ID} == 36 && $PRIV == r ]]
id1=$ID sid1=$SID
ports="$P_VIS $P_REAL $P_TLS" paths="$REAL_PATH $TLS_PATH"
[[ $P_VIS != "$P_REAL" && $P_REAL != "$P_TLS" && $P_VIS != "$P_TLS" ]]
for p in $ports; do ((p>=20000 && p<32000)); done
[[ $REAL_PATH =~ ^/[a-f0-9]{12}$ && $TLS_PATH =~ ^/[a-f0-9]{12}/$ ]]
load_config
validate_settings
load_config
validate_settings
[[ $ID == "$id1" && $SID == "$sid1" && $PRIV == "$priv" && $PUB == "$pub" && $(<"$box/calls") == call ]]
[[ "$P_VIS $P_REAL $P_TLS" == "$ports" && "$REAL_PATH $TLS_PATH" == "$paths" ]]
initial_notify
notify_read
[[ $bn_enabled == false && -z $bn_token && $bn_use_default == false ]]
rm "$STATE_DIR/notify.json"
install_profile <<<$'2\nfresh.example' >"$box/out"
[[ $ID != "$id1" && $SID != "$sid1" && $PRIV == r && "$REAL_PATH $TLS_PATH" != "$paths" ]]
(
    ss() {
        [[ $* == '-H -lntu' ]] || { echo unexpected >>"$box/calls"; return 1; }
        echo once >>"$box/sampling"
        printf 'tcp LISTEN 0 5 0.0.0.0:20000 0.0.0.0:*\n'
    }
    defaults full 20200 0
    [[ $P_VIS == 20200 && $P_REAL == 0 && $P_TLS != 20200 && $P_TLS != 20000 && $(<"$box/sampling") == once ]]
    [[ $INITIAL_PORTS == " $P_TLS " ]]
)
echo 'PASS 随机身份每次独立，重复预检、依赖准备及提交复用同一份参数，未提供令牌不推送'

printf '{"domain":"file.example","id":"fixture","short_id":"ab","private_key":"%s","vision_port":0,"tls_port":45000,"reality_path":"/one","tls_path":"/two/","domain_strategy":"UseIPv4","bark_token":"FixtureDevice"}\n' "$priv" >"$box/custom file"
install_profile <<<"$(printf '1\n%s' "$box/custom file")" >"$box/out"
[[ $DOMAIN == file.example && $ID == fixture && $SID == ab && $PRIV == "$priv" && $P_VIS == 0 &&
   $P_TLS == 45000 && $REAL_PATH == /one && $TLS_PATH == /two/ && $DOMAIN_STRATEGY == UseIPv4 ]]
validate_settings
[[ $PUB == "$pub" && $(<"$box/calls") == call ]]
initial_notify
notify_read
[[ $bn_enabled == true && $bn_token == FixtureDevice && $(stat -c %a "$STATE_DIR/notify.json") == 600 ]]
[[ $(<"$box/out") != *"$priv"* && $(<"$box/out") != *FixtureDevice* ]]
save_state "$box/saved"
(
    jq() { echo once >>"$box/jq-count"; command jq "$@"; }
    read_state "$box/saved"
    [[ $(<"$box/jq-count") == once && $DOMAIN == file.example && $P_VIS == 0 && $P_TLS == 45000 ]]
)
for bad in '.ID="x\ny"' '.ID="a\u0000b"' '.P_VIS=0' 'del(.PRIV)' '.LAST_P_VIS="70000"' '.dns=[]' '.,.'; do
    jq "$bad" "$box/saved" >"$box/invalid"
    if (read_state "$box/invalid") >"$box/error" 2>&1; then exit 1; fi
    [[ $(<"$box/error") != *"$priv"* ]]
done
echo 'PASS 指定路径的配置文件可覆盖端口、路径和出站策略，公钥自动派生，敏感值不回显'

reject() {
    if (initial_read "$INITIAL_FILE") >"$box/errors" 2>&1; then exit 1; fi
    [[ $(<"$box/errors") != *FixtureDevice* ]]
}
for input in '{}' '{"domain":"bad"}' '{"domain":"x.example","id":"x\ny"}' \
    '{"domain":"x.example","short_id":"abc"}' '{"domain":"x.example","vision_port":true}' \
    '{"domain":"x.example","vision_port":7412,"reality_port":7412}' '{"domain":"x.example","bark_token":"!"}' \
    '{"domain":"x.example","domain_strategy":"unknown"}' '{"domain":"x.example","unknown":"FixtureDevice"}' \
    '{"domain":"x.example","domain":"y.example"}' '{"domain":"x.example","private_key":"invalid"}'; do
    echo "$input" >"$INITIAL_FILE"
    reject
done
cp "$box/custom file" "$INITIAL_FILE"
chmod 400 "$INITIAL_FILE"
(initial_read "$INITIAL_FILE" && [[ $DOMAIN == file.example ]])
chmod 644 "$INITIAL_FILE"; reject
chmod 600 "$INITIAL_FILE"
ln "$INITIAL_FILE" "$box/hard"; reject
rm "$INITIAL_FILE"
ln -s "$box/hard" "$INITIAL_FILE"; reject
rm "$INITIAL_FILE"
mkfifo "$INITIAL_FILE"; reject
rm "$INITIAL_FILE"
echo '{"domain":"x.example","vision_port":443}' >"$INITIAL_FILE"
install_profile <<<$'1\n\n0' >"$box/out" 2>&1
[[ $DOMAIN == file.example && $PRIV == "$priv" && $P_VIS == 0 && $INSTALL_BARK_TOKEN == FixtureDevice ]]
echo 'PASS 文件、参数或权限异常时拒绝使用，返回后仍保留原草稿'

rm "$STATE_DIR/notify.json"
password=$(openssl rand -hex 12)
printf -v manual '3\nmanual.example\ncustom\n1234\n%s\nn\n6801\n5801\nmanual\nsecure\n%s\n%s\nManualDevice' "$priv" "$password" "$password"
install_profile <<<"$manual" >"$box/out" 2>&1
[[ $DOMAIN == manual.example && $ID == custom && $SID == 1234 && $PRIV == "$priv" &&
   $P_VIS == 0 && $P_REAL == 6801 && $TLS_PATH == /secure/ && $INSTALL_AGH_PASSWORD == "$password" &&
   $INSTALL_BARK_TOKEN == ManualDevice && $(<"$box/out") != *"$password"* && $(<"$box/out") != *"$priv"* ]]
echo '{"enabled":false,"token":"RetainedDevice"}' >"$STATE_DIR/notify.json"
initial_notify
notify_read
[[ $bn_enabled == false && $bn_token == RetainedDevice ]]
cp "$box/saved" "$STATE_DIR/settings.json"
load_config
[[ $DOMAIN == file.example && $P_TLS == 45000 && $PRIV == "$priv" ]]
echo 'PASS 手工录入、口令确认、停用端口，已有受管参数和通知优先'

# 模拟确认之前取消，正式提交以无副作用替身验证一次。选择期间没有管理锁。
rm "$STATE_DIR/settings.json" "$STATE_DIR/notify.json"
stack_plan_exists() { return 1; }
install_candidate_check() { :; }
begin_edit() { :; }
lock_edit() { echo lock >>"$box/events"; }
stack_apply() {
    load_config
    [[ $DOMAIN == wizard.example && $ID == "$snap" && $PRIV == r ]]
    echo commit >>"$box/events"
}
ui_action_confirm() { snap=$ID; yesno "$@"; }
stack_wizard <<<$'0' >"$box/out"
stack_wizard <<<$'1\n2\nwizard.example\nn' >"$box/out"
[[ ! -e $box/events && ! -e $STATE_DIR/settings.json ]]
stack_wizard <<<$'1\n2\nwizard.example\ny' >"$box/out"
[[ $(<"$box/events") == $'lock\ncommit' ]]
defaults
printf '{"domain":"cli.example"}\n' >"$INITIAL_FILE"
load_config
[[ $DOMAIN == cli.example && $PRIV == r && ${#SID} == 16 ]]
echo 'PASS 整机向导取消不拿锁不落盘，确认后使用预览草稿，无人值守读取固定文件'

defaults light
custom="$box/light custom.json"
printf '%s\n' '{"mode":"light","server_ip":"192.0.2.30","reality_target":"default.example"}' >"$INITIAL_FILE"
printf '%s\n' '{"mode":"light","server_ip":"192.0.2.34","reality_target":"custom.example","reality_targets":["alt.example"]}' >"$custom"
install_profile <<<"$(printf '1\n%s' "$custom")" >"$box/out"
[[ $DOMAIN == custom.example ]]
light_editor <<<$'2\n2\n9' >"$box/out"
[[ $DOMAIN == alt.example && $(<"$box/out") != *default.example* ]]
# Failed source replacement must restore the original list as well as the chosen host.
printf '%s\n' '{"mode":"light","server_ip":"invalid","reality_target":"invalid.example"}' >"$box/bad.json"
install_profile <<<"$(printf '1\n%s\n\n0' "$box/bad.json")" >"$box/out" 2>&1
light_editor <<<$'2\n1\n9' >"$box/out"
[[ $DOMAIN == custom.example ]]
echo 'PASS 轻量向导重新编辑目标沿用所选初装文件，读取失败后保留草稿候选'

defaults light
initial_read "$INITIAL_FILE" light
require_v2() { :; }
light_target_check() { echo check >>"$box/endpoint-events"; }
apply_changes() { echo apply >>"$box/endpoint-events"; }
light_edit_endpoint target <<<0 >"$box/out" 2>&1
light_edit_endpoint target <<<1 >"$box/out" 2>&1
light_edit_endpoint ip <<<'' >"$box/out" 2>&1
light_edit_endpoint ip <<<invalid >"$box/out" 2>&1
[[ $DOMAIN == default.example && $SERVER_IP == 192.0.2.30 && ! -e $box/endpoint-events ]]
light_edit_endpoint target <<<$'2\nnew.example' >"$box/out"
[[ $DOMAIN == new.example && $(<"$box/endpoint-events") == $'check\napply' ]]
light_edit_endpoint ip <<<192.0.2.35 >"$box/out"
[[ $SERVER_IP == 192.0.2.35 && $(<"$box/endpoint-events") == $'check\napply\ncheck\napply' ]]
echo 'PASS 取消、无效及未改动的目标或 IP 跳过网络检查和提交，变更仍先校验后应用'
