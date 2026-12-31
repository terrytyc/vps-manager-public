#!/usr/bin/env bash
# 仅操作临时目录。口令工具和系统服务使用替身，不安装依赖或输出凭据。
set -Eeuo pipefail
set +x
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL initial-agh line $LINENO" >&2' ERR
panel=${1:-$box/panel}
if ((!$#)); then (cd "$(dirname "$0")/.." && python3 -B build.py -o "$panel" >/dev/null); fi
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/run/lock/xray-manager.lock|$box/manager.lock|g" "$panel")
WORK=$box STATE_DIR=$box/state INITIAL_FILE=$box/profile DOMAIN=panel.example
AGH_BIN=$box/bin/agh AGH_UNIT=$box/units/agh.service AGH_WORK=$box/data AGH_CONF=$box/config/agh.yaml
SITE=$box/site CERT_DIR=$box/cert XRAY=$box/xray UNIT=$box/xray.service
record=$STATE_DIR/agh-initial.txt
mkdir -p "$STATE_DIR" "${AGH_CONF%/*}" "${AGH_UNIT%/*}"
apt_refresh() { exit 91; }
run_checked() { exit 91; }
# 测试摘要只用于辨认传递的是哪份输入，安装环境由 htpasswd 生成真实 bcrypt。
test_digest() {
    local sum
    sum=$(sha256sum)
    printf '$2y$12$%.53s\n' "$sum"
}
htpasswd() {
    [[ $# == 3 && $1 == -niBC && $2 == 12 && $3 == admin ]] || return 1
    echo hash >>"$box/events"
    printf 'admin:'
    test_digest
}
create() {
    agh_new_config >"$box/output" 2>&1
    [[ $(stat -c '%a' "$AGH_CONF") == 600 && $(<"$AGH_CONF") == *"server_name: $DOMAIN"* ]]
}
expect_digest() {
    [[ $(<"$AGH_CONF") == *"password: $expected"* && $(<"$box/output") != *"$expected"* ]]
}
profile() { printf '{"domain":"panel.example","agh_password_hash":"%s"}\n' "$file_hash" >"$INITIAL_FILE"; }
file_hash=$(python3 -ISB -c 'import secrets; print(secrets.token_hex(16))' | test_digest)
profile
expected=$file_hash
create
expect_digest
[[ ! -e $record && ! -e $box/events ]]
(
    # 使用实际初装模板和语义等价的手工 YAML，不接触宿主机证书或服务。
    CERT_DIR=/etc/nginx/cert
    users=$'@agh\npanel.example\n@port=1029 panel.example'
    [[ $(agh_cert_users) == "$users" ]]
    original=$AGH_CONF
    AGH_CONF=$box/alternate.yaml
    sed -e '/^tls:/,/^[^ ]/s/enabled: true/enabled: True/' \
        -e 's/^  certificate_path:/  "certificate_path":/' "$original" >"$AGH_CONF"
    [[ $(agh_cert_users) == "$users" ]]
    light_installed() { return 1; }
    agh_guard_unit() { :; }
    agh_runtime_check() { :; }
    agh_cert_access_ready() { :; }
    cert_covers() { [[ $2 == panel.example ]]; }
    systemctl() { [[ $* == 'is-active --quiet AdGuardHome' ]]; }
    AGH_BIN=$box/fake-agh
    touch "$AGH_BIN"; chmod 700 "$AGH_BIN"
    agh_health() { :; }
    cert_live_check() { [[ $1 == "$users" ]] || exit 91; touch "$box/tls-checked"; return 1; }
    if patrol_agh; then exit 1; fi
    [[ -e $box/tls-checked ]]
    printf 'tls: {enabled: true, certificate_path: "%s/fullchain.crt", private_key_path: "%s/private.key", port_dns_over_tls: 853, port_dns_over_quic: 853}\n' \
        "$CERT_DIR" "$CERT_DIR" >"$AGH_CONF"
    [[ $(agh_cert_users) == $'@agh\n\n@port=853 \n@doq=853 ' ]]
    for config in 'tls: {enabled: false}' 'tls: {enabled: true, certificate_path: /custom.crt}' '{}'; do
        printf '%s\n' "$config" >"$AGH_CONF"
        result=$(agh_cert_users)
        [[ -z $result ]]
    done
    printf 'tls: {enabled: [invalid-yaml-fixture\n' >"$AGH_CONF"
    if agh_cert_users >"$box/message" 2>&1; then exit 1; fi
    [[ $(<"$box/message") != *invalid-yaml-fixture* ]]
    python3() { command python3 -S "$@"; }
    if agh_cert_users "$original" >"$box/message" 2>&1; then exit 1; fi
    grep -q python3-yaml "$box/message"
    agh_cert_users "$box/absent.yaml"
)
echo 'PASS 受管证书按 YAML 语义识别，实际 TLS 故障、解析失败或缺少解析器均不误报通过'
rm "$AGH_CONF"
echo invalid >"$INITIAL_FILE"
if agh_new_config >"$box/output" 2>&1; then exit 1; fi
[[ ! -e $AGH_CONF && ! -e $record && ! -e $box/events ]]
INITIAL_READY=1 INSTALL_AGH_HASH=$file_hash
create
expect_digest
[[ ! -e $record && ! -e $box/events ]]
rm "$AGH_CONF"
INSTALL_AGH_HASH=''
echo 'PASS 补装按需读取文件，错误时停止，已确认的摘要不再读取文件或调用口令工具'

INSTALL_AGH_PASSWORD=$(python3 -ISB -c 'import secrets; print(secrets.token_urlsafe(24))')
expected=$(printf '%s\n' "$INSTALL_AGH_PASSWORD" | test_digest)
create
expect_digest
[[ ! -e $record && $(<"$box/events") == hash && $(<"$box/output") != *"$INSTALL_AGH_PASSWORD"* &&
   $(<"$WORK/agh.yml") != *"$INSTALL_AGH_PASSWORD"* ]]
rm "$AGH_CONF"
INSTALL_AGH_PASSWORD=$(printf '字%.0s' {1..24})
agh_password_valid
INSTALL_AGH_PASSWORD+=x
if agh_new_config >"$box/output" 2>&1; then exit 1; fi
[[ ! -e $AGH_CONF && ! -e $record && $(<"$box/events") == hash ]]
INSTALL_AGH_PASSWORD=''
echo 'PASS 手填只向标准输入传递口令，按字节校验并且仅保存摘要'

if (xm_install() { return 1; }; agh_new_config) >"$box/output" 2>&1; then exit 1; fi
[[ ! -e $AGH_CONF && ! -e $record ]]
create
mapfile -t values <"$record"
[[ $(stat -c '%a:%u:%h' "$record") == "600:$EUID:1" && ${#values[@]} == 2 && ${values[0]} == root &&
   ${values[1]} =~ ^[a-zA-Z0-9_-]{32}$ && $(<"$box/output") != *"${values[1]}"* ]]
expected=$(printf '%s\n' "${values[1]}" | test_digest)
expect_digest
cp "$AGH_CONF" "$box/original"
cp "$record" "$box/original-record"
: >"$box/events"
(
    # 无程序的重装和保持停机的修复均保留账号，即使当前初装文件不可读。
    INITIAL_READY=0
    agh_guard_unit() { :; }
    agh_render_unit() { echo fixture; }
    agh_render_unit >"$AGH_UNIT"
    cb_before() { [[ $* == 'install agh' ]]; }
    agh_ensure_user() { :; }
    agh_fetch() { touch "$AGH_BIN"; chmod 755 "$AGH_BIN"; }
    stat() {
        if [[ ${!#} == "$AGH_BIN" ]]; then echo 0:1:755
        else command stat "$@"; fi
    }
    systemctl() {
        case $1 in is-active) return 3 ;; show) echo no ;; start) : ;; *) exit 91 ;; esac
    }
    agh_cert_users() { :; }
    agh_cert_access_ready() { return 1; }
    agh_fix_permissions() { :; }
    agh_update_layout() { :; }
    agh_check_as_user() { :; }
    service_enable_autostart() { :; }
    service_pause_record() { :; }
    agh_runtime_check() { :; }
    ( agh_wait_configured() { :; }; agh_install; agh_install repair )
    (
        # 补装入口可以只读取已发布的轻量参数，外层菜单的 MODE 和 DOMAIN 不可信。
        AGH_CONF=$box/config/local.yaml
        printf 'http: {address: "127.0.0.1:3000"}\ndns: {bind_hosts: ["127.0.0.1"], port: 53335}\ntls: {enabled: false}\n' >"$AGH_CONF"
        STATE_DIR=$box/installed
        mkdir "$STATE_DIR"
        echo '{"version":2,"MODE":"light","DOMAIN":"target.example"}' >"$STATE_DIR/settings.json"
        systemctl() {
            case $1 in is-active|restart|try-restart) : ;; show) echo no ;; *) exit 91 ;; esac
        }
        # 保留实际服务操作入口、YAML 与探针计划解析，只替代外部查询。
        python3() {
            if [[ ${FUNCNAME[1]:-} != agh_lookup ]]; then command python3 "$@"; return; fi
            [[ $# == 4 && $1 == - && $2 == '127.0.0.1 53335' ]] || exit 91
            local probe=$3
            if [[ -z $probe ]]; then IFS= read -r probe <&3 || exit 91; fi
            echo "$probe" >>"$box/install-probes"
            if [[ $probe == target.example ]]; then return 2; fi
            [[ $probe == example.com || $probe == manual.example || $probe == panel.example ]]
        }
        sleep() { exit 91; }
        check_probes() {
            : >"$box/install-probes"
            "$@"
            [[ $(<"$box/install-probes") == $'target.example\nexample.com' ]]
        }
        overview_note_action() { :; }
        firewall_sync() { :; }
        ui_report() { :; }
        ui_pause() { :; }
        yesno() { :; }
        check_probes agh_install
        check_probes agh_repair
        check_probes agh_action service-3
        check_probes agh_admin_show 3
        : >"$box/install-probes"
        agh_admin_show 2 <<<manual.example
        [[ $(<"$box/install-probes") == manual.example ]]
        ri_agh_state() { echo scan >>"$box/agh-scans"; echo active; }
        ri_agh_version() { echo 1.0.0; }
        need() { :; }
        run_checked() { shift; "$@"; }
        agh_publish_candidate() { [[ -x $1 && $2 == active ]]; }
        # 释放上一步的锁。重装必须来自向导确认后的持锁提交。
        exec 9>&-
        CONF=$box/conf ROTATE=$box/rotation BARK_SITE=$box/bark NG_MAIN=$box/nginx
        replace=(0 0 0 0 1 0)
        programs=('' Xray Nginx ACME AGH Bark)
        running=0 RI_TRACK_CONFIG=0
        begin_edit
        reinstall_preview
        lock_edit
        check_probes reinstall_apply
        [[ $(<"$box/agh-scans") == scan ]]
        # 恢复完整模式后不能继续套用轻量域名或备用探针。
        echo '{"version":2,"DOMAIN":"panel.example"}' >"$STATE_DIR/settings.json"
        printf 'dns:\n  bind_hosts:\n    - 127.0.0.1\n  port: 53335\n' >"$AGH_CONF"
        : >"$box/install-probes"
        agh_wait_configured
        [[ $(<"$box/install-probes") == panel.example ]]
    )
) >"$box/output" 2>&1
cmp -s "$AGH_CONF" "$box/original"
cmp -s "$record" "$box/original-record"
[[ ! -s $box/events ]]
echo 'PASS 随机初装仅生成一次 0600 凭据，发布失败清理，修复和重装保留原账号'
echo 'PASS 轻量补装、修复、重启、重装和健康检查支持行内 YAML 和备用探针，切回完整模式恢复单域名检查'

if python3 -I -c 'import yaml' 2>/dev/null; then
    cat >"$WORK/agh-edit.origin" <<'YAML'
dns:
  port: 53335
  upstream_dns:
    - 192.0.2.1
  upstream_mode: parallel
filters: []
YAML
    [[ $(agh_edit_view settings 1) == 192.0.2.1* ]]
    edit_fixture() { vps_engine agh_editor change "$@" "$WORK/agh-edit.origin" "$WORK/candidate" "$CERT_DIR" "$AGH_WORK"; }
    edit_fixture settings 1 <<<$'https://dns.example/dns-query\n' >/dev/null
    grep -qF 'https://dns.example/dns-query' "$WORK/candidate"
    if edit_fixture settings 1 <<<$'127.0.0.1:53335\n' >/dev/null 2>&1; then exit 1; fi
    edit_fixture filter add <<<$'https://filters.example/list\nDemo' >/dev/null
    grep -qF 'https://filters.example/list' "$WORK/candidate"
    echo 'PASS 单文件内置编辑器可查看及变更 DNS、拒绝回环上游并添加过滤订阅'
fi

new_input=$(python3 -ISB -c 'import secrets; print(secrets.token_urlsafe(24))')
(
    agh_edit_begin() { :; }
    agh_edit_view() { echo chosen; }
    agh_edit_apply() {
        local received
        [[ $* == "$edit_op" ]] || return 1
        IFS= read -r received
        [[ $received == "$edit_hash" ]] || return 1
        if python3 -I -c 'import yaml' 2>/dev/null; then
            printf '%s\n' "$received" | vps_engine agh_editor change "$@" \
                "$AGH_CONF" "$WORK/candidate" "$CERT_DIR" "$AGH_WORK" || return 1
            [[ -e $WORK/candidate.invalidate && $(<"$WORK/candidate") == *"$edit_hash"* ]] || return 1
            rm "$WORK/candidate" "$WORK/candidate.invalidate"
        fi
        echo apply >>"$box/events"
    }
    edit_op='account defaults:0' edit_hash=$file_hash
    rm "$INITIAL_FILE"
    agh_account_action 5
    [[ ! -s $box/events ]]
    profile
    agh_account_action 5
    [[ $(<"$box/events") == apply ]]
    edit_op='account password:0'
    edit_hash=$(printf '%s\n' "$new_input" | test_digest)
    printf '%s\n%s\n' "$new_input" "$new_input" | agh_account_action 3
    [[ $(<"$box/events") == $'apply\nhash\napply' ]]
) >"$box/output" 2>&1
[[ $(<"$box/output") != *"$file_hash"* && $(<"$box/output") != *"$new_input"* ]]
echo 'PASS 从初装文件恢复账号仅使用所选摘要，未提供时引导手工重置'

rm "$AGH_CONF" "$record" "$INITIAL_FILE"
INITIAL_READY=0
create
[[ -s $record && $(agh_admin_data domain) == panel.example ]]
(
    service_autostart_enabled() { return 1; }
    service_display_state() { echo inactive; }
    agh_show_version() { :; }
    python3() {
        if [[ ${3:-} == "$AGH_CONF" ]]; then printf x >>"$box/reads"; fi
        command python3 "$@"
    }
    agh_admin_show 1 >"$box/summary" 2>&1
    [[ $(<"$box/reads") == x && $(<"$box/summary") == *'DNS 监听'*'上游 DNS'*'管理面板'*'服务器本机'* ]]
    [[ $(<"$box/summary") != *'password:'* ]]
)
printf 'tls:\n  enabled: true\n  port_https: 1029\n  server_name: ""\n' >"$AGH_CONF"
[[ $(agh_admin_data domain) == example.com ]]
if agh_admin_data panel >"$box/output" 2>&1; then exit 1; fi
echo 'PASS 无初装文件补装时自动生成口令，缺失域名时仅解析测试使用示例域名'

cat >"$AGH_CONF" <<'YAML'
http: {address: "[::1]:3000"}
dns: {bind_hosts: ["::"], port: 5353, upstream_dns: ["https://dns.example/FixturePath"]}
tls: {enabled: True, server_name: dns.example, port_https: 1029}
YAML
[[ $(agh_admin_data endpoint) == '::1 5353' && $(agh_admin_data domain) == dns.example ]]
summary=$(agh_admin_data panel)
[[ $summary == *'[::]:5353'*'DoH dns.example'*'https://dns.example:1029/'*'http://[::1]:3000/'* ]]
[[ $summary != *FixturePath* ]]
for config in 'dns: {bind_hosts: [127.0.0.1], port: 53, serve_plain_dns: false}' \
              'dns: {bind_hosts: [192.0.2.1], port: 53}' 'dns: [FixtureInvalid'; do
    printf '%s\n' "$config" >"$AGH_CONF"
    if agh_admin_data endpoint >"$box/out" 2>&1; then exit 1; fi
    [[ $(<"$box/out") != *FixtureInvalid* && $(<"$box/out") != *Traceback* ]]
done
echo 'PASS 行内 YAML 的面板和 DNS 监听与实际配置一致，拒绝已停用、非本机和异常配置'

# 模拟每个查询超时的时间和最后一轮服务才就绪的情况。不执行真实等待或联网。
(
    light_agh_check() { :; }
    light_agh_tool() { printf 'only\tapp.example\texample.com\n'; }
    light_installed() { return 1; }
    agh_uptime_cs() { echo "$ticks"; }
    sleep() { ticks=$((ticks+100*$1)); }
    agh_health() {
        local left=$((agh_until-ticks))
        ((left>0)) || exit 91
        queries=$((queries+1))
        if [[ $scenario != fast ]]; then ticks=$((ticks+(left<300 ? left : 300))); fi
        echo "$queries $ticks" >"$box/timing"
        [[ $scenario == ready && $queries == 3 ]]
    }
    for scenario in full light fast ready; do
        ticks=0 queries=0 rc=0
        case $scenario in
            full) (agh_wait) >"$box/out" 2>&1 || rc=$? ;;
            *) (agh_wait sample) >"$box/out" 2>&1 || rc=$? ;;
        esac
        read -r queries ticks <"$box/timing"
        case $scenario in
            full) [[ $rc == 1 && $queries == 3 && $ticks == 1100 ]] ;;
            light) [[ $rc == 1 && $queries == 4 && $ticks == 1200 ]] ;;
            fast) [[ $rc == 1 && $queries == 20 && $ticks == 900 ]] ;;
            ready) [[ $rc == 0 && $queries == 3 && $ticks == 1000 ]] ;;
        esac
    done
)
echo 'PASS DNS 启动等待共用 12 秒，快速失败不超过十轮，截止前就绪可以继续'
