#!/usr/bin/env bash
# 仅验证本地序列化、初装模板和向导依赖检查。所有配置均为临时合成数据。
set -Eeuo pipefail
set +x
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL profile-dns line $LINENO" >&2' ERR
source <(sed '/^SELF=/d; /^main "\$@"$/d' "$1")
WORK=$box STATE_DIR=$box/state AGH_WORK=$box/data
INITIAL_FILE=$box/profile AGH_CONF=$box/agh.yaml CONF=$box/conf
mkdir "$STATE_DIR" "$CONF" "$box/bin"
if profile_agh_read >"$box/out" 2>&1; then exit 1; fi
for bin in python3 cat wc; do ln -s "$(command -v "$bin")" "$box/bin/$bin"; done
# 固定已有标识，避免依赖最小系统之外的随机参数工具。
cat >"$INITIAL_FILE" <<'JSON'
{
  "domain": "panel.example", "id":"fixture", "short_id":"abcd",
  "adguard_dns": {
    "upstream_dns": ["https://dns.example:1029/dns-query?FixtureParam=a&b=2", "tls://dns.example"],
    "bootstrap_dns": ["192.0.2.2:5353", "[2001:db8::10]:53"],
    "fallback_dns": ["192.0.2.3", "2001:db8::5", "192.0.2.5"]
  },
  "xray_dns": {
    "servers": ["tcp+local://localhost:53335", {"address":"tcp+local://localhost:5353","enabled":false},
      {"address":"https+local://DNS.example.:1029/FixtureParam","domains":["domain:example.org"]},
      {"address":"2001:db8::10", "port":5353}],
    "disableCache":true, "disableFallbackIfMatch":true
  }
}
JSON
(
    PATH=$box/bin
    initial_read "$INITIAL_FILE"
    dns_agh_preflight planned
) >"$box/out" 2>&1
[[ $(<"$box/out") != *FixtureParam* ]]
initial_read "$INITIAL_FILE"
expected_xray=$(jq -c .xray_dns "$INITIAL_FILE")
expected_agh=$(jq -c .adguard_dns "$INITIAL_FILE")
[[ $DNS_JSON == "$expected_xray" && "$(profile_xray_dns_json)" == "$expected_xray" ]]
(
    jq() { [[ $* != *FixtureParam* ]] || exit 91; command jq "$@"; }
    dns_edit 2 <<<$'\nhttps+local://dns.example/OtherFixtureParam' >"$box/out" 2>&1
    [[ $DNS_JSON == *OtherFixtureParam* && $(<"$box/out") != *FixtureParam* ]]
)
render_dns | jq -e '.dns | .disableFallbackIfMatch and (.servers|length)==3 and
    .servers[1].skipFallback and .servers[2].port==5353' >/dev/null
save_state "$STATE_DIR/settings.json"
defaults
[[ -z $INITIAL_AGH_DNS && -z $INITIAL_XRAY_DNS && $DNS_JSON == "$(dns_default)" ]]
read_state "$STATE_DIR/settings.json"
[[ $(profile_xray_dns_json) == "$expected_xray" ]]
echo 'PASS 无 jq 预览自定义 DNS，旧编辑器的 localhost、尾点域名、停用项和分流可原样回读'

(
    initial_read "$INITIAL_FILE"
    config_policy=读取配置文件
    install_editor <<<$'1\ndns.example\ns' >"$box/out" 2>&1
    [[ $DOMAIN == dns.example ]]
    EDIT_REVISION='' has_saved=0
    programs=('' Xray Nginx ACME AGH Bark)
    available=(0 0 0 0 0 0) replace=(0 0 0 0 0 0) plan_want=(0 1 1 1 1 0)
    config_revision() { :; }
    check_domain_change() { exit 91; }
    ui_pause() { :; }
    install_apply_plan() { exit 91; }
    install_review >"$box/out" 2>&1
    [[ $finished == 0 && $(<"$box/out") == *'不能指向 AdGuard Home 自身'* && $(<"$box/out") != *FixtureParam* ]]
)
echo 'PASS 读文件后修改域名导致上游指向自身时，预览即阻止安装'

initial_read "$INITIAL_FILE"
digest=$(sha256sum <<<fixture)
printf -v digest '$2y$12$%.53s' "$digest"
INSTALL_AGH_HASH=$digest
agh_new_config >"$box/out" 2>&1
(
    python3() {
        [[ $* != *FixtureParam* && $* != *"$digest"* ]] || exit 91
        echo read >>"$box/agh-reads"
        command python3 "$@"
    }
    result=$(profile_agh_read)
    [[ $(<"$box/agh-reads") == read && $(jq -c .adguard_dns <<<"$result") == "$expected_agh" &&
       $(jq -r .agh_password_hash <<<"$result") == "$digest" ]]
)
[[ $(<"$box/out") != *FixtureParam* && $(<"$box/out") != *"$digest"* ]]
agh_admin_data status >"$box/out"
[[ $(<"$box/out") != *FixtureParam* ]]
cp "$AGH_CONF" "$box/original"
if agh_new_config >"$box/out" 2>&1; then exit 1; fi
cmp -s "$AGH_CONF" "$box/original"
for change in 's/name: root/name: other/' 's/password:.*/password: invalid/' \
              's/upstream_dns_file:.*/upstream_dns_file: custom/' 's/users:/users: [FixtureParam/'; do
    sed "$change" "$box/original" >"$AGH_CONF"
    if profile_agh_read >"$box/partial" 2>"$box/out"; then exit 1; fi
    [[ ! -s $box/partial && $(<"$box/out") != *FixtureParam* && $(<"$box/out") != *"$digest"* ]]
done
rm "$AGH_CONF"
echo 'PASS AdGuard Home 三组地址、单账号摘要可还原，已有文件不覆盖，非受管账号和外部上游拒绝导出'

# 原始 JSON 仍在同一路径。切换来源后不得复用先前读入的私有 DNS 地址。
(
    has_saved=0
    agh_require_htpasswd() { :; }
    agh_bcrypt() { cat >/dev/null; echo "$digest"; }
    for op in 2 3; do
        install_profile <<<"$op"$'\nfresh.example\n\n\n\n\n\n\n\n\n\n' >"$box/out" 2>&1
        [[ $INITIAL_READY == 1 && -z $INITIAL_AGH_DNS && $DNS_JSON == "$(dns_default)" ]]
        agh_new_config >"$box/out" 2>&1
        [[ $(<"$AGH_CONF") != *FixtureParam* ]]
        rm "$AGH_CONF"
    done
)
echo 'PASS 改选随机或手填，初装不会误用默认路径中尚存的 DNS 配置'

# 空分组与省略分组相同，不清除模板中的任何地址。
echo '{"domain":"panel.example","id":"fixture","short_id":"abcd","adguard_dns":{}}' >"$INITIAL_FILE"
initial_read "$INITIAL_FILE" full
agh_template >"$box/template"
profile_agh_render <"$box/template" | cmp -s - "$box/template"
echo 'PASS 空 adguard_dns 沿用完整模板'
audit_dns() {
    agh_template "$1" >"$box/candidate"
    python3 -IB "$(dirname "$0")/../tools/audit_install.py" "$box/candidate" "$box/template" "${PUBLIC_DNS[@]}"
}
for addr in "${PUBLIC_DNS[@]}"; do
    diff=$(audit_dns "$addr")
    [[ -z $diff ]]
done
[[ $(audit_dns 192.0.2.50) == dns ]]
echo 'PASS 随机备用 DNS 自检稳定，自选地址仍报告差异'

# 补装时只从初装文件读取必要字段。空备用列表明确清除默认值，未指定的列表保持模板。
defaults
DOMAIN=panel.example
printf '{"domain":"panel.example","agh_password_hash":"%s","adguard_dns":{"fallback_dns":[]}}\n' "$digest" >"$INITIAL_FILE"
agh_new_config >"$box/out" 2>&1
result=$(profile_agh_read)
jq -e '.adguard_dns | .fallback_dns==[] and (.upstream_dns|length)>0 and (.bootstrap_dns|length)>0' <<<"$result" >/dev/null
[[ $(jq -r .agh_password_hash <<<"$result") == "$digest" ]]
rm "$AGH_CONF"
echo '{"mode":"light","server_ip":"192.0.2.5","reality_target":"dest.example","adguard_home":true,
    "adguard_dns":{"fallback_dns":["192.0.2.13"]},"xray_dns":{"servers":["192.0.2.14"]}}' >"$INITIAL_FILE"
initial_read "$INITIAL_FILE" light
INSTALL_AGH_HASH=$digest
agh_new_config >"$box/out" 2>&1
light_agh_check
[[ $(profile_xray_dns_json) == '{"servers":["192.0.2.14"]}' ]]
profile_agh_read | jq -e '.adguard_dns.fallback_dns==["192.0.2.13"]' >/dev/null
echo 'PASS 补装可读取局部 DNS 配置并显式清空备用列表，轻量模式保留回环监听及自定义分流'

for bad in \
    '"adguard_dns":{"other":[]}' \
    '"adguard_dns":{"upstream_dns":[]}' \
    '"adguard_dns":{"bootstrap_dns":["https://dns.example"]}' \
    '"adguard_dns":{"bootstrap_dns":["127.0.0.1:53335"]}' \
    '"adguard_dns":{"upstream_dns":["https://panel.example:1029/dns-query"]}' \
    '"adguard_dns":{"fallback_dns":["https://FixtureParam@dns.example"]}' \
    '"adguard_dns":{"fallback_dns":["192.0.2.1","192.0.2.1"]}' \
    '"adguard_dns":{"fallback_dns":["192.0.2.1\nFixtureParam"]}' \
    '"adguard_dns":{"fallback_dns":[true]}' \
    '"xray_dns":{"servers":["192.0.2.1"],"disableCache":1}' \
    '"xray_dns":{"servers":[{"address":"192.0.2.1","skipFallback":true}]}' \
    '"xray_dns":{"servers":[{"address":"192.0.2.1","domains":["example.org"]}]}' \
    '"xray_dns":{"servers":[{"address":"192.0.2.1","enabled":false}]}' \
    '"xray_dns":{"servers":[{"address":"192.0.2.1","port":true}]}' \
    '"xray_dns":{"servers":[{"address":"192.0.2.1","port":65536}]}' \
    '"xray_dns":{"servers":["tcp+local://127.0.0.1:70000"]}' \
    '"xray_dns":{"servers":["https://FixtureParam@dns.example"]}' \
    '"xray_dns":{"servers":[{"address":"192.0.2.1","domains":"example.org"}]}' \
    '"xray_dns":{"servers":["192.0.2.1"],"unknown":true}' \
    '"xray_dns":{"servers":["192.0.2.1"],"servers":["192.0.2.2"]}'; do
    printf '{"domain":"panel.example",%s}\n' "$bad" >"$INITIAL_FILE"
    if (initial_read "$INITIAL_FILE") >"$box/out" 2>&1; then exit 1; fi
    [[ $(<"$box/out") != *FixtureParam* && $(<"$box/out") != *Traceback* ]]
done
echo 'PASS 初装拒绝 DNS 循环、无可用通用服务器、重复或非法字段，错误不包含配置内容'
