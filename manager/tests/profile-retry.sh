#!/usr/bin/env bash
# 在临时目录中重入安装函数。进程间只保留已发布文件，所有服务和外部操作均为替身。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL profile-retry line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/etc/|$box/etc/|g;s|/root/|$box/root/|g;s|/var/lib/|$box/lib/|g;s|/var/log/|$box/log/|g" \
    -e "s|/usr/local/bin/xray|$box/xray|g;s|/run/lock|$box/lock|g" "$1")
WORK=$box/work
mkdir -p "$WORK" "$STATE_DIR" "$box/root"
settings=$STATE_DIR/settings.json
pending=$STATE_DIR/initial.pending.json
openssl genpkey -algorithm X25519 -outform DER -out "$box/key"
cat >"$XRAY" <<'MOCK'
#!/bin/bash
[[ $1 == x25519 ]] || exit 91
printf 'PrivateKey: '
tail -c 32 "${0%/*}/key" | base64 | tr -d '=\n' | tr '/+' '_-'
MOCK
chmod 700 "$XRAY"
check_domain_change() { :; }
install_candidate_check() { :; }
cb_before_setup() { :; }
stack_pin() { :; }
install_end_preview() { :; }
bootstrap() { :; }
ensure_service_account() { :; }
prepare_web() { :; }
stage_services() { :; }
stage_bark() { :; }
ensure_log_links() { :; }
job_rotation() { :; }
config_apply_finish() { :; }
cert_ready() { :; }
light_target_check() { :; }
daily_verify() { :; }
lock_edit() { :; }
lock_manager() { :; }
xray_check() { :; }
ui_report() { :; }
systemctl() { return 1; }
bark_exists() { [[ -e $box/bark ]]; }
bark_managed() { return 0; }
bark_repair() { :; }
stack_plan_exists() { [[ -e $STATE_DIR/daily.json ]]; }
stop_at() { if [[ ${failure:-} == "$1" ]]; then exit 43; fi; }
render_all() { validate_settings; save_state "$STAGE/settings.json"; }
commit_config() { cp "$STAGE/settings.json" "$settings"; }
issue_cert() { stop_at cert; }
agh_install() {
    stop_at app
    [[ $INITIAL_AGH_DNS == '{}' ]] || exit 90
}
bark_install() { touch "$box/bark"; }
firewall_sync() { echo "fw $*" >>"$box/results"; }
daily_ensure() {
    if ! stack_plan_exists; then
        [[ $INITIAL_MAINTENANCE == '{"items":[]}' ]] || exit 91
        echo off >"$STATE_DIR/daily.json"
    fi
    stop_at jobs
}
daily_init_disabled() { echo off >"$STATE_DIR/daily.json"; }
guard_setup() {
    jq -e '.mode=="off" and .installed==false' <<<"$INITIAL_SECURITY" >/dev/null || exit 92
    echo guard >>"$box/results"
}
tuning_prompt() { [[ $INITIAL_TUNING == '{}' ]] || exit 93; echo tune >>"$box/results"; }
health() { stop_at health; }
run_install() (
    defaults
    failure=$1
    stack_apply deploy
)
for failure in cert app jobs health; do
    rm -f "$settings" "$STATE_DIR"/{daily,stack,notify}.json "$box/bark"
    printf '%s\n' '{"domain":"retry.example","vision_port":0,"adguard_dns":{},"bark_token":"TestOnlyDevice","bark_enabled":false,"security":{"installed":false,"mode":"off"},"maintenance":{"items":[]},"tuning":{}}' >"$INITIAL_FILE"
    code=0
    run_install "$failure" >"$box/out" 2>&1 || code=$?
    [[ $code == 43 && -s $settings && $(stat -c %a "$pending") == 600 ]]
    jq -e '(.draft | has("private_key") | not) and .plan=="full"' "$pending" >/dev/null
    cp "$settings" "$box/before"
    printf '%s\n' '{"domain":"other.example"}' >"$INITIAL_FILE"
    if [[ $failure == cert ]]; then
        chmod 644 "$pending"
        if run_install retry >"$box/out" 2>&1; then exit 1; fi
        grep -q '进度文件异常' "$box/out"
        chmod 600 "$pending"
        jq '.P_VIS="8800"' "$box/before" >"$settings"
        if run_install retry >"$box/out" 2>&1; then exit 1; fi
        grep -q '进度与现有配置不符' "$box/out"
        cp "$box/before" "$settings"
    fi
    run_install retry >"$box/out" 2>&1
    [[ ! -e $pending && $(<"$STATE_DIR/daily.json") == off ]]
    cmp -s -- "$settings" "$box/before"
    jq -e '.token=="TestOnlyDevice" and .enabled==false' "$STATE_DIR/notify.json" >/dev/null
    [[ $(<"$box/out") != *TestOnlyDevice* ]]
done
echo 'PASS 签证书、附加应用、维护计划、巡检中断均能按原草稿续装，拒绝进度权限异常或配置变化'
rm -f "$settings" "$STATE_DIR"/{stack,daily,notify}.json
echo '{"mode":"light","server_ip":"192.0.2.3","reality_target":"test.example"}' >"$INITIAL_FILE"
(
    defaults
    light_fw=0 light_guard=0 light_tune=0 light_jobs=0
    code=0
    run_install health >"$box/out" 2>&1 || code=$?
    [[ $code == 43 && -e $pending ]]
    # 提交后的初装记录独立存在。不能把尚未续装的参数当作可编辑配置。
    [[ ! -e $STATE_DIR/config.pending-apply ]]
    cp "$settings" "$box/light-before"
    load_config
    DOMAIN_STRATEGY=UseIPv4
    declare -A OVERVIEW=([mode]=light)
    [[ $(overview_pending) == *初装未完成* ]]
    for operation in edit repair preview switch; do
        case $operation in
            edit) cmd=(apply_changes 0 0) ;;
            repair) cmd=(apply_changes 1 0) ;;
            preview) cmd=(preview_config) ;;
            switch) cmd=(mode_switch) ;;
        esac
        if ("${cmd[@]}") >"$box/out" 2>&1; then exit 1; fi
        grep -q '初装未完成' "$box/out"
        cmp "$box/light-before" "$settings"
        [[ -s $pending ]]
    done
)
rm "$INITIAL_FILE"
: >"$box/results"
run_install retry >"$box/out" 2>&1
[[ ! -e $pending && $(<"$box/results") == 'fw existing' && $(<"$STATE_DIR/daily.json") == off ]]
if initial_pending; then exit 1; fi
echo 'PASS 仅剩初装进度时概览提示续装，阻止参数变更、修复和切换，原计划仍能继续'
echo 'PASS 轻量续装不擅自启用维护、防护、调优和 UFW'
(
    rm -f "$settings"
    defaults light
    SERVER_IP=192.0.2.3 DOMAIN=test.example
    INITIAL_READY=1 INITIAL_MAINTENANCE='{"items":["agh"]}' INITIAL_AGH_DNS='{}' INITIAL_TUNING='{}'
    light_fw=0 light_guard=0 light_jobs=0 light_tune=0
    initial_random
    validate_settings
    STAGE=$WORK
    save_state "$WORK/settings.json"
    initial_checkpoint light
    jq -e '.draft | (has("maintenance") or has("adguard_dns") or has("tuning"))|not' "$pending" >/dev/null
    cp "$WORK/settings.json" "$settings"
    defaults
    load_config
    INITIAL_PORTS=" $P_REAL "
    initial_resume
    [[ $INITIAL_PORTS == " $P_REAL " && $INITIAL_READY == 1 && -z $INITIAL_MAINTENANCE && -z $INITIAL_AGH_DNS ]]
    initial_complete
)
echo 'PASS 轻量预览取消的维护项目和应用设置不会阻断续装'
(
    failure=none
    rm -f "$settings" "$STATE_DIR"/{daily,stack}.json
    defaults light
    SERVER_IP=192.0.2.3 DOMAIN=test.example
    INITIAL_READY=1
    DNS_JSON='{"servers":["tcp+local://127.0.0.1:53335"]}'
    light_fw=0 light_guard=0 light_jobs=0 light_tune=0
    initial_random
    validate_settings
    STAGE=$WORK
    save_state "$WORK/settings.json"
    initial_checkpoint light
    cp "$WORK/settings.json" "$settings"
    if run_install retry >"$box/out" 2>&1; then exit 1; fi
    grep -q '启用 adguard_home' "$box/out"
    install_read_components() { exit 91; }  # 轻量续装不读取完整组件清单。
    defaults
    stack_wizard <<<$'n\n' >"$box/out" 2>&1
    [[ -e $pending ]]
    defaults
    stack_wizard <<<$'y\ny\n' >"$box/out" 2>&1
    [[ ! -e $pending ]]
)
echo 'PASS 自备本机 DNS 需在轻量续装预览中重新确认，取消保留进度'
rm -f "$settings" "$STATE_DIR"/{stack,daily}.json
defaults
DOMAIN=self.example
initial_random
INITIAL_READY=1
validate_settings
STAGE=$WORK
save_state "$WORK/settings.json"
plan_want=(0 1 1 1 0 0) add=(0 1 1 1 0 0) with_fw=1 with_jobs=0 with_tuning=0 ownership=none
initial_checkpoint selected
cp "$WORK/settings.json" "$settings"
if run_install retry >"$box/out" 2>&1; then exit 1; fi
grep -q '自选安装' "$box/out"
install_read_components() { echo read >>"$box/scans"; available=(0 1 1 1 0 0); ownership=none; }
dns_agh_preflight() { :; }
yesno() { return 0; }
config_apply_pending() { return 1; }
defaults
stack_wizard >"$box/out" 2>&1
[[ ! -e $pending && $(<"$STATE_DIR/daily.json") == off && $(<"$box/scans") == read ]]
echo 'PASS 自选安装只能从原选择预览续装，拒绝被整机命令扩大安装范围'

rm -f "$settings" "$STATE_DIR"/{daily,stack,notify}.json
defaults
DOMAIN=self.example
initial_random
INITIAL_READY=1 INITIAL_AGH_DNS='{}'
validate_settings
STAGE=$WORK
save_state "$WORK/settings.json"
plan_want=(0 1 1 1 1 1) add=(0 1 1 1 1 1)
initial_checkpoint selected
cp "$WORK/settings.json" "$settings"
install_read_components() { available=(0 1 1 1 1 1); ownership=managed; }
agh_install() { [[ $INITIAL_AGH_DNS == '{}' ]] || exit 91; touch "$box/agh-repaired"; }
bark_repair() { touch "$box/bark-repaired"; }
defaults
stack_wizard >"$box/out" 2>&1
[[ ! -e $pending && -f $box/agh-repaired && -f $box/bark-repaired ]]
echo 'PASS 自选续装复核已下载的附加应用，不把程序存在当成配置和服务已就绪'
