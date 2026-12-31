#!/usr/bin/env bash
# 在临时目录运行安装向导、候选计划、端口校验、程序替换和配置提交。系统服务、下载和监听均为替身。
# shellcheck disable=SC2034,SC2317
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/.."
box=$(mktemp -d "${TMPDIR:-/tmp}/install-links.XXXXXXXX")
trap 'rm -rf -- "$box"' EXIT
python3 -B build.py -o "$box/panel" >/dev/null
# shellcheck source=/dev/null
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' -e "s|/var/tmp/xray-reinstall-apt|$box/xray-reinstall-apt|g" "$box/panel")
fixture_defaults() {
    defaults full 7413 7412 7411 /one /two/
    DOMAIN=panel.example ID=${fixture_id:-00000000-0000-4000-8000-000000000001} SID=aa
    PRIV=$(printf 'p%.0s' {1..43}) PUB=$(printf 'k%.0s' {1..43})
}
DAILY_JOB=$box/daily-job
crontab() { [[ $1 == -l ]] || exit 93; if [[ -s $box/crontab ]]; then cat "$box/crontab"; fi; }
programs=('' Xray Nginx ACME AGH Bark)
available=(0 1 1 1 1 1) plan_want=(0 1 1 1 1 1)
has_saved=1 has_jobs=1 with_jobs=0 with_fw=0 with_tuning=0
config_policy=自定义参数 ownership=managed
event() { echo "$*" >>"$events"; }
need() { :; }
# 仅模拟临时待应用记录的 root 属主，权限和硬链接数仍从实际文件读取。
stat() {
    if [[ ${2:-} == '%a:%u:%h' && ${3:-} == "$STATE_DIR/config.pending-apply" && $STATE_DIR == "$box"/* ]]; then
        command stat -c '%a:0:%h' "$3"
    else command stat "$@"; fi
}
cert_setup_incomplete() { return 1; }
keypair() { :; }
eval "$(declare -f xm_install | sed '1s/xm_install/test_install/')"
xm_install() {
    if [[ $2 == "$XRAY" && $test_case == write-failure ]]; then return 1; fi
    if [[ $2 == "$pending" && $test_case == *marker-failure ]]; then return 1; fi
    if [[ $2 == "$STATE_DIR/config.pending-apply" && $test_case == *ledger-failure ]]; then return 1; fi
    test_install "$@"
}
systemctl() {
    case $* in
        'is-active --quiet AdGuardHome') return 1 ;;
        'is-active --quiet xray') [[ -e $base/running ]] ;;
        'is-active --quiet nginx') return 0 ;;
        'is-enabled xray'|'is-enabled nginx') echo enabled ;;
        'show -p InvocationID --value xray') printf '%032d\n' "$(<"$base/pid")" ;;
        'show -p MainPID --value xray') cat "$base/pid" ;;
        'restart xray'|'try-restart xray'|'start xray')
            event "$*"
            [[ $test_case != *restart-failure ]] || return 1
            if [[ $test_case != *stuck ]]; then echo 322 >"$base/pid"; fi
            touch "$base/running" ;;
        'reload nginx') event "$*"; [[ $test_case != *reload-failure ]] ;;
        *) exit 94 ;;
    esac
}
sleep() { :; }
nginx() { [[ $1 == -T ]]; echo "configuration file $SITE:"; }
nginx_check() { :; }
ss() {
    if [[ $* == *'-lntp sport = :7778' ]]; then echo check >>"$base/port-check"; fi
    if [[ $* == *'-lntp sport = :7778' && -e $base/busy ]]; then
        event conflict
        echo 'users:(("other",pid=123,fd=8))'
    elif [[ $* == *'-lunp sport = :5556' && $test_case == udp ]]; then
        event conflict
        echo 'users:(("other",pid=123,fd=8))'
    fi
}
lock_manager() { event lock; if [[ $test_case == locked ]]; then touch "$base/busy"; fi; }
cb_before_setup() { event backup; }
cb_before() { if [[ ${CB_SKIP:-0} != 1 ]]; then event backup; fi; }
xm_core() {
    event fetch
    if [[ $test_case == same-* ]]; then echo old >"$1/xray"; else echo new >"$1/xray"; fi
    chmod 755 "$1/xray"
    if [[ $test_case == fetching ]]; then touch "$base/busy"; fi
}
ri_nginx_candidate() { echo fixture; }
ri_nginx_prepare() { event prepare-web; }
ri_nginx_install() { event replace-web; }
nginx_preflight() {
    [[ $1 == "$STAGE/site.conf" ]]
    if [[ $test_case == web-invalid ]]; then
        [[ ${4:-} == "$WORK"/reinstall.????????/pkg/usr/sbin/nginx ]] || exit 95
        die '模拟新站点校验失败'
    fi
}
xray_check() {
    if [[ $1 != "$XRAY" && $2 != "$CONF" && $test_case == core-invalid ]]; then die '模拟新核心不接受新配置'; fi
}
ensure_xray_cert_access() { :; }
prepare_web() { if [[ $test_case == *publishing ]]; then return 1; fi; }
publish_config() { cp -a "$STAGE/config/." "$CONF/"; }
eval "$(declare -f health | sed '1s/^health /test_health /')"
health() { echo "$P_VIS $(<"$base/pid")" >>"$base/health"; }
firewall_sync() { event "ufw ${1:-existing}"; [[ $test_case != *ufw-failure ]]; }
cert_ready() { :; }
stage_services() { cp "$UNIT" "$STAGE/unit"; }
repair_bark_site_enabled() { return 1; }
ensure_service_account() { :; }
ensure_log_links() { :; }
job_rotation() { :; }

run_case() {
    test_case=$1
    base=$(mktemp -d "$box/$1.XXXXXXXX"); WORK=$base/work
    STATE_DIR=$base/state CONF=$base/config UNIT=$base/unit ROTATE=$base/rotate
    CERT_DIR=$base/cert WEB_DIR=$base/web SITE=$base/site.conf BARK_SITE=$base/bark.conf NG_MAIN=$base/main
    XRAY=$base/xray LOGDIR=$base/log events=$base/events pending=$base/state/xray.pending-update
    mkdir -p "$WORK" "$WEB_DIR" "$STATE_DIR" "$CERT_DIR"
    touch "$WEB_DIR/index.html" "$BARK_SITE" "$NG_MAIN" "$base/running" "$events"
    echo 'fixture' >"$UNIT"
    echo temporary >"$CERT_DIR/fullchain.crt"; echo temporary >"$CERT_DIR/private.key"
    echo old >"$XRAY"; chmod 755 "$XRAY"; echo 321 >"$base/pid"
    fixture_defaults
    STAGE=$base/initial
    mkdir "$STAGE"
    render_all
    cp -a "$STAGE/config" "$CONF"
    cp "$STAGE/settings.json" "$STATE_DIR/settings.json"; cp "$STAGE/site.conf" "$SITE"
    STAGE=''
    replace=(0 1 0 0 0 0)
    available=(0 1 1 1 1 1)
    P_VIS=7778 with_fw=0
    case $1 in
        preview) touch "$base/busy" ;;
        udp) P_TLS=5556 ;;
        web-invalid|combined|same-geo-restart-failure) replace[2]=1; TLS_PATH=/new-xhttp/ ;;
        unchanged|stopped|same-unchanged|same-pending|same-stale) P_VIS=7413 ;;
        partial) available[2]=0; touch "$base/busy" ;;
        partial-add) available[1]=0; replace[1]=0; rm "$UNIT"; touch "$base/busy" ;;
        plain-*|same-reload-failure|same-ufw-failure|same-marker-failure|same-ledger-failure) TLS_PATH=/new-xhttp/ ;;
        nginx-only-*) TLS_PATH=/new-xhttp/; replace[1]=0; replace[2]=1 ;;
        same-full-ufw-failure) with_fw=1 ;;
    esac
    case $1 in
        stack-*) jq '.P_VIS="7778"' "$STATE_DIR/settings.json" >"$base/before"; mv "$base/before" "$STATE_DIR/settings.json"; touch "$base/busy" ;;
    esac
    case $1 in
        publishing|write-failure|same-publishing|same-pending|same-geo*)
            printf '%032d 321 geo\n' 321 >"$pending" ;;
        same-stale) printf '%032d 320 geo\n' 320 >"$pending" ;;
    esac
    if [[ $1 == stopped || $1 == start ]]; then rm "$base/running"; fi
    begin_edit
    set +e
    (
        set -Eeuo pipefail
        trap 'echo "$?" >"$base/parent-status"' EXIT
        case $1 in
            plain-*) apply_changes 0 0 <<<y ;;
            stack-*) stack_pin() { exit 98; }; stack_apply "${1#stack-}" ;;
            *) install_review <<<REINSTALL ;;
        esac
    ) >"$base/out" 2>&1
    result=$?
    set -e
    [[ $(<"$base/parent-status") == "$result" ]]
    case $1 in
        *restart-failure|*stuck|*reload-failure|*ufw-failure)
            config_apply_pending && grep -q '1 → 6' "$base/out" || { echo "FAIL hint $1 rc=$result"; return 1; } ;;
        *) if config_apply_pending; then echo "FAIL leftover $1"; return 1; fi ;;
    esac
}
for scenario in preview udp partial partial-add stack-deploy stack-restore core-invalid web-invalid marker-failure; do
    run_case "$scenario"
    if [[ $result != 1 || $(<"$XRAY") != old || -e $pending ]] || grep -q '^replace-web$' "$events"; then
        echo "FAIL $scenario rc=$result core=$(<"$XRAY") events=$(tr '\n' ' ' <"$events")"
        exit 1
    fi
    case $scenario in
        preview|udp|partial|partial-add|stack-*) [[ $(<"$events") == conflict ]] ;;
        core-invalid) grep -q 模拟新核心 "$base/out" ;;
        web-invalid) grep -q 模拟新站点 "$base/out" ;;
        marker-failure) grep -q 无法保存 "$base/out" ;;
    esac
    if [[ $scenario == udp ]]; then
        save_state "$STATE_DIR/settings.json"
        : >"$events"
        if (preview_config) >"$base/preview" 2>&1; then exit 1; fi
        grep -q 'UDP 5556 已被其他程序占用' "$base/preview"
        [[ $(<"$events") == $'lock\nconflict' && ! -e $pending ]]
        echo 'PASS 完整模式配置预览核对候选独立 TLS 的 HTTP/3 端口'
    fi
    echo "PASS 合并重装提前拒绝 $scenario"
done
for scenario in locked fetching; do
    run_case "$scenario"
    [[ $result == 0 && $(<"$base/port-check") == check && ! -e $pending ]]
done
echo 'PASS 安装预览检查一次独立端口，后续锁定、下载及发布复用结果'
run_case write-failure
[[ $result == 1 && $(<"$XRAY") == old && $(<"$pending") == "$(printf '%032d 321 geo' 321)" ]]
echo 'PASS 替换失败保留原有 Geo 待应用记录'
for scenario in publishing restart-failure stuck; do
    run_case "$scenario"
    [[ $result != 0 && $(<"$XRAY") == new && -f $pending ]]
    kind=core
    if [[ $scenario == publishing ]]; then
        kind=both
        cmp "$base/initial/settings.json" "$STATE_DIR/settings.json"
    fi
    [[ $(<"$pending") == "$(printf '%032d 321 %s' 321 "$kind")" ]]
    echo "PASS 失败后保留实际待应用范围 $scenario"
done
for scenario in combined unchanged stopped start; do
    run_case "$scenario"
    [[ $result == 0 && $(<"$XRAY") == new && ! -e $pending ]]
    effects=$(grep -E 'xray$|nginx$|replace-web' "$events" || :)
    case $scenario in
        combined)
            [[ $effects == $'replace-web\nrestart xray\nreload nginx' && $(<"$base/health") == '7778 322' ]] ;;
        unchanged) [[ $effects == 'try-restart xray' && $(<"$base/health") == '7413 322' ]] ;;
        stopped) [[ -z $effects && ! -e $base/running ]] ;;
        start) [[ $effects == 'start xray' ]]; grep -q 按计划启动 "$base/out" ;;
    esac
    echo "PASS 只应用预览的服务动作 $scenario"
done
run_case nginx-only-combined
[[ $result == 0 && $(<"$XRAY") == old && $(<"$base/health") == '7778 322' ]]
echo 'PASS 仅重装 Nginx 并更换代理端口时，待新 Xray 进程启动后再检查监听'
for scenario in same-restart-failure same-geo-restart-failure same-stuck; do
    run_case "$scenario"
    [[ $result != 0 && $(<"$XRAY") == old && $(<"$base/pid") == 321 ]]
    [[ $(jq -r .P_VIS "$STATE_DIR/settings.json") == 7778 ]]
    kind=core
    if [[ $scenario == same-geo-* ]]; then
        kind=both
        grep -q '/new-xhttp/' "$SITE"
        [[ $(grep -E 'xray$|nginx$' "$events") == 'restart xray' ]]
    fi
    [[ -f $pending && $(<"$pending") == "$(printf '%032d 321 %s' 321 "$kind")" ]]
    echo "PASS 同版配置已写入但进程未切换 $scenario"
done
for scenario in same-publishing same-marker-failure; do
    run_case "$scenario"
    [[ $result != 0 && $(<"$base/pid") == 321 ]]
    cmp "$base/initial/settings.json" "$STATE_DIR/settings.json"
    diff -qr "$base/initial/config" "$CONF"
    if [[ $scenario == same-publishing ]]; then
        [[ $(<"$pending") == "$(printf '%032d 321 geo' 321)" ]]
    else
        [[ ! -e $pending ]]; grep -q 无法保存 "$base/out"
    fi
    echo "PASS 同版提交前失败未污染进程状态 $scenario"
done
for scenario in same-unchanged same-stale same-pending same-geo; do
    run_case "$scenario"
    [[ $result == 0 && $(<"$XRAY") == old && ! -e $pending ]]
    effects=$(grep -E 'xray$|nginx$' "$events" || :)
    case $scenario in
        same-unchanged|same-stale) [[ -z $effects && $(<"$base/pid") == 321 ]] ;;
        same-pending) [[ $effects == 'try-restart xray' && $(<"$base/pid") == 322 ]] ;;
        same-geo) [[ $effects == 'restart xray' && $(<"$base/pid") == 322 &&
            $(jq -r .P_VIS "$STATE_DIR/settings.json") == 7778 ]] ;;
    esac
    echo "PASS 同版仅应用实际变更 $scenario"
done

run_case same-ledger-failure
[[ $result != 0 && ! -e $pending ]]
cmp "$base/initial/settings.json" "$STATE_DIR/settings.json"
cmp "$base/initial/site.conf" "$SITE"
diff -qr "$base/initial/config" "$CONF"
echo 'PASS 配置动作登记失败，在首次写入前停止'

for scenario in plain-restart-failure same-geo-restart-failure nginx-only-restart-failure \
        plain-reload-failure same-reload-failure plain-ufw-failure same-ufw-failure same-full-ufw-failure; do
    run_case "$scenario"
    [[ $result != 0 ]]
    case $scenario in
        *restart-failure) expect=$'restart xray\nreload nginx\nufw existing' ;;
        *reload-failure) expect=$'reload nginx\nufw existing' ;;
        *full-ufw-failure) expect='ufw full' ;;
        *ufw-failure) expect='ufw existing' ;;
    esac
    [[ $(stat -c %a "$STATE_DIR/config.pending-apply") == 600 ]]
    : >"$events"
    test_case=retry
    WORK=$base/resume; mkdir "$WORK"
    set +e
    (set -Eeuo pipefail; repair_config) <<<y >"$base/retry" 2>&1
    result=$?
    set -e
    effects=$(grep -E 'xray$|nginx$|^ufw ' "$events" || :)
    if [[ $result != 0 || $effects != "$expect" || -e $pending ]] || config_apply_pending; then
        echo "FAIL $scenario retry rc=$result effects=$effects"
        exit 1
    fi
    grep -q '上次未完成' "$base/retry"
    echo "PASS 按已保存参数仅补应用未完成步骤 $scenario"
done

# 计划命令仍在，但项目设置缺失时，不能替用户推断原开关，更不能先卸载程序。
(
    : >"$events"
    ACME=$base/acme/acme.sh AGH_BIN=$base/AdGuardHome BARK_SITE=$base/missing-bark.conf
    mkdir -p "${ACME%/*}"
    touch "$ACME"
    acme_uninstall_plan() { :; }
    uninstall_acme() { event remove-acme; exit 93; }
    stack_pin() { event pin; exit 93; }
    printf '%s\n' '15 19 * * * /bin/bash /root/config_xray.sh --daily' >"$box/crontab"
    for scenario in preview locked deploy acme geo; do
        : >"$events"
        set +e
        (
            set -Eeuo pipefail
            case $scenario in
                preview) install_flow components <<<0 ;;
                locked) with_jobs=1 has_jobs=0; begin_edit; install_review <<<REINSTALL ;;
                deploy) stack_apply deploy ;;
                acme) uninstall_components 0 0 0 0 0 0 0 0 1 0 0 <<<REMOVE ;;
                geo) uninstall_components 0 0 1 0 0 0 0 0 0 0 0 <<<REMOVE ;;
            esac
        ) >"$base/probe" 2>&1
        result=$?
        set -e
        if [[ $result != 1 || ! -f $ACME ]] || grep -qv '^lock$' "$events" || ! grep -q -- '--schedule' "$base/probe"; then
            echo "FAIL schedule $scenario rc=$result events=$(tr '\n' ' ' <"$events")"
            exit 1
        fi
    done
    daily_none
    daily_json >"$STATE_DIR/daily.json"
    stack_plan_exists
    echo 'PASS 维护设置缺失时阻止安装、锁内提交、整机部署和 ACME/Geo 卸载，保留全关状态'
)

# 清屏和跨菜单补应用。所有状态都限定在临时目录，服务、端口、安装源均使用替身。
: >"$box/crontab"
(
    fixture_defaults
    install_editor <<< $'1\nchanged.example\n3\n7788\n88888\n067\n6688\nn\ns' >"$base/edit" 2>&1
    [[ $DOMAIN == changed.example && $P_VIS == 7788 && $P_REAL == 6688 && $P_TLS == 0 && $LAST_P_TLS == 7411 ]]
    [[ $(grep -c '请输入 1 至 65535' "$base/edit") == 2 ]]
    install_editor <<< $'3\n7776\ninvalid\n6611\n5566\n0' >"$base/edit" 2>&1
    [[ $DOMAIN == changed.example && $P_VIS == 7788 && $P_REAL == 6688 && $P_TLS == 0 ]]
    echo 'PASS 安装端口只重问错误字段，保留前序输入，仍能放弃整页草稿'
)
(
    fixture_id=00000000-0000-4000-8000-000000000123
    run_case plain-restart-failure
    main_file=$STATE_DIR/config.pending-apply
    [[ $(<"$main_file") == 'v1 0 restart reload existing' ]]
    test_case=manual
    : >"$events"
    # 仍实际执行检查和导出循环，不生成私有链接。
    names=(reality_vision_443 reality_xhttp_443 tls_xhttp_443 reality_vision_standalone reality_xhttp_standalone tls_xhttp_standalone)
    transport=(tcp xhttp xhttp tcp xhttp xhttp) security=(reality reality tls reality reality tls)
    node() { event "node $1"; }
    export_clients 1 >"$base/links" 2>&1
    [[ $(grep -c '^node ' "$events") == 6 ]]
    grep -q 'Xray 配置待应用' "$base/links"
    : >"$events"
    echo 'PASS 全部客户端导出提示 Xray 尚待应用，保留离线查看'

    # 以虚拟进程目录核对重启前后 PID、程序、参数、Geo 路径及每个 TCP、UDP 监听。
    eval "$(declare -f config_xray_loaded | sed "s|/proc/|$base/proc/|g")"
    mkdir -p "$base/proc/322"
    ln -s "$XRAY" "$base/proc/322/exe"
    printf '%s\0' "$XRAY" run -confdir "$CONF" >"$base/proc/322/cmdline"
    printf 'XRAY_LOCATION_ASSET=%s\0' "$SHARE" >"$base/proc/322/environ"
    ss() { printf 'users:(("xray",pid=%s,fd=7))\n' "$port_pid"; }
    health() { test_health "$@"; }
    port_pid=123
    if (service_action xray-restart <<<y) >"$base/manual" 2>&1; then exit 1; fi
    [[ $(<"$main_file") == 'v1 0 restart reload existing' ]]
    grep -q '保留待应用步骤' "$base/manual"
    port_pid=322
    if (service_action xray-restart <<<y) >"$base/manual" 2>&1; then exit 1; fi
    [[ $(<"$main_file") == 'v1 0 restart reload existing' ]]
    echo 'PASS 监听属于其他 PID 或进程未切换时保留全部待应用动作'
    echo 321 >"$base/pid"
    : >"$events"
    service_action xray-restart <<<y >"$base/manual" 2>&1
    [[ $(<"$main_file") == 'v1 0 keep reload existing' ]]
    export_clients 5 >"$base/one" 2>&1
    grep -q '共享 TLS XHTTP 的 Nginx 配置待应用' "$base/one"
    export_clients 8 >"$base/direct" 2>&1
    if grep -q 'Nginx 配置待应用' "$base/direct"; then exit 1; fi
    grep -q '防火墙规则待同步' "$base/direct"
    echo 'PASS 待重载共享 TLS 站点的提醒不误用于独立 TLS 入口'
    health() { :; }
    ss() { :; }
    (repair_config) <<<y >"$base/repair" 2>&1
    [[ $(grep -E 'xray$|nginx$|^ufw ' "$events") == $'restart xray\nreload nginx\nufw existing' ]]
    [[ ! -e $main_file ]]
    echo 'PASS 手动重启通过核验后再修复，仅补 Nginx 和防火墙，未再次中断 Xray'
)
(
    run_case unchanged
    test_case=cert-failure
    : >"$events"
    stack_pin() { :; }
    cert_temporary() { [[ $DOMAIN == panel.example && ! -f $base/issued ]]; }
    cert_ready() { [[ -f $base/issued ]]; }
    issue_cert() { event issue; if [[ $test_case == cert-failure ]]; then die '模拟 HTTP 80 不可达'; fi; touch "$base/issued"; }
    available[3]=0
    replace[1]=0
    P_VIS=7799
    begin_edit
    set +e
    (set -Eeuo pipefail; install_review) <<<y >"$base/failed" 2>&1
    result=$?
    set -e
    [[ $result != 0 && $(<"$STATE_DIR/config.pending-apply") == 'v1 0 keep keep existing' ]]
    grep -q 'HTTP 80.*4 → 4 → 1.*1 → 6' "$base/failed"
    touch "$STATE_DIR/initial.pending.json"
    hints=$(config_apply_hint 2>&1)
    [[ $hints == *UFW* && $hints == *'1 → 1'* && $hints != *'1 → 6'* ]]
    rm "$STATE_DIR/initial.pending.json"
    if (repair_config) >"$base/nocert" 2>&1; then exit 1; fi
    grep -q '4 → 4 → 1' "$base/nocert"
    begin_edit
    install_review </dev/null >"$base/blocked" 2>&1
    grep -q '4 → 4 → 1' "$base/blocked"
    [[ $(grep -c '^issue$' "$events") == 1 ]]
    test_case=cert-retry
    cert_action acme-1 <<<y >"$base/issued-log" 2>&1
    grep -q '1 → 6' "$base/issued-log"
    (repair_config) <<<y >"$base/repair" 2>&1
    [[ ! -e $STATE_DIR/config.pending-apply && $(grep -c '^issue$' "$events") == 2 ]]
    echo 'PASS 证书签发失败指向 ACME，显式重试后可补应用，修复和预览不触发签发'
)
(
    run_case unchanged
    : >"$events"
    command() {
        if [[ $* == '-v jq' && $PATH != "$WORK/preview-jq:"* && ! -f $base/permanent ]]; then return 1; fi
        builtin command "$@"
    }
    install_preview_jq() { PATH="$WORK/preview-jq:$PATH"; event preview; }
    dependencies() { event deps; touch "$base/permanent"; }
    stack_pin() { :; }
    # 调用真实 bootstrap，仅模拟系统写入并在安装依赖后停止。
    install() { :; }
    maintain() {
        [[ $1 == bootstrap && $PATH != "$WORK/preview-jq:"* && -f $base/permanent ]] || exit 91
        event ready
        exit 0
    }
    stack_wizard <<<y >"$base/wizard" 2>&1
    [[ $(grep -E '^preview$|^deps$|^ready$' "$events") == $'preview\ndeps\nready' ]]
    echo 'PASS 一键部署用临时 jq 预览，正式安装前重新检测系统依赖'
)
