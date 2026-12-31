#!/usr/bin/env bash
# 只操作临时目录。crontab、systemd 及 sysctl 全部使用替身。
set -Eeuo pipefail
umask 077
box=$(mktemp -d)
trap 'rm -rf -- "$box"' EXIT
trap 'echo "FAIL profile-system line $LINENO" >&2' ERR
source <(sed -e '/^SELF=/d; /^main "\$@"$/d' \
    -e "s|/etc/cron|$box/cron|g;s|/root/config_xray.sh|$box/panel|g" "$1")
WORK=$box/work STATE_DIR=$box/state CONF=$box/conf XRAY=$box/xray UNIT=$box/xray.service
CERT_DIR=$box/cert ACME=$box/acme AGH_BIN=$box/agh AGH_UNIT=$box/agh.service AGH_CONF=$box/agh.yaml
BARK_BIN=$box/bark BARK_UNIT=$box/bark.service
tuning_home=$box
mkdir -p "$WORK" "$STATE_DIR" "$CONF"
touch "$box/tab" "$UNIT" "$XRAY"
echo sample >"$box/panel"
chmod 700 "$XRAY"
cb_before() { [[ $2 == system ]]; }
job_rotation() { [[ $1 == ensure ]]; }
crontab() { case $1 in -l) cat "$box/tab" ;; -) cat >"$box/tab" ;; *) return 90 ;; esac; }
systemctl() { [[ $* == 'is-active --quiet cron' ]]; }
service_autostart_enabled() { [[ $1 == cron ]]; }
tuning_root() { printf '%s/' "$tuning_home/root"; }
tuning_can_write() { :; }
tuning_capacity() { echo '512 1'; }
tuning_read() { cat "$tuning_home/kernel/$1"; }
tuning_set() { printf '%s\n' "$2" >"$tuning_home/kernel/$1"; }
sysctl() { exit 91; }
curl() { exit 92; }

profile_system_validate
[[ $(profile_maintenance_json) == '{"items":[]}' && $(profile_tuning_json) == '{}' ]]
for invalid in '{"time":"24:01","items":["os"]}' '{"time":"03:15","items":["os","os"]}' \
               '{"time":"08:30","items":["other"]}' '{"items":null}' '{"items":[],"cron":"raw"}'; do
    if INITIAL_MAINTENANCE=$invalid profile_system_validate >/dev/null 2>&1; then exit 1; fi
done
for invalid in '{"queue_depth":999}' '{"tcp_max_mib":true}' '{"tcp_max_mib":2048}' '{"tcp_max_mib":0}' \
               '{"queue_depth":"4096"}' '{"tcp_max_mib":1.5}' '{"net.ipv4.tcp_fastopen":3}' \
               '{"base":1}' '{"base":false,"queue_depth":8192}'; do
    if INITIAL_TUNING=$invalid profile_system_validate >/dev/null 2>&1; then exit 1; fi
done
for invalid in 'agh' 'acme' 'bark'; do
    if MODE=light LIGHT_AGH=0 INITIAL_MAINTENANCE="{\"time\":\"03:15\",\"items\":[\"$invalid\"]}" \
        profile_system_validate >/dev/null 2>&1; then exit 1; fi
done
echo 'PASS 初装计划时间、重复项目、轻量组件、调优类型和范围校验'
plan_want=(0 1 1 1 0 0) ownership=none
(
    INITIAL_MAINTENANCE='{}'
    profile_schedule_load
    [[ $PROFILE_DAILY_TIME == 03:15 ]]
    daily_json | jq -e 'all(.[]; .==true)' >/dev/null
    INITIAL_MAINTENANCE='{"items":["os"]}'
    profile_schedule_load
    [[ $PROFILE_DAILY_TIME == 03:15 && $(daily_items) == 系统软件包 ]]
    INITIAL_MAINTENANCE='{"time":"12:30"}'
    profile_schedule_load selected
    [[ $PROFILE_DAILY_TIME == 12:30 && $DAILY_XRAY$DAILY_AGH$DAILY_BARK$DAILY_ACME == truefalsefalsefalse ]]
    MODE=light LIGHT_AGH=1
    profile_schedule_load
    [[ $DAILY_AGH$DAILY_OS$DAILY_ACME$DAILY_BARK == truetruefalsefalse ]]
    LIGHT_AGH=0
    profile_schedule_load
    [[ $DAILY_AGH == false ]]
    INITIAL_MAINTENANCE='{"items":["agh"]}'
    if profile_schedule_row >/dev/null 2>&1; then exit 1; fi
)
echo 'PASS 计划时间与项目独立省略、轻量和自选默认项目跟随最终组件'
cat >"$box/input" <<'EOF'
{"domain":"sample.example","maintenance":{"time":"04:27","items":["xray","geo"]},
 "tuning":{"queue_depth":32768,"tcp_max_mib":16}}
EOF
initial_read "$box/input"
preview=$(profile_schedule_row 2>&1)
[[ $preview == *'04:27'* && $preview != *'按需重启'* ]]
[[ $(profile_tuning_row) == *'32768'* && $(profile_tuning_row) == *'16 MiB'* ]]
(
    INITIAL_MAINTENANCE='{"time":"04:20","items":["agh"]}'
    if profile_schedule_row selected >/dev/null 2>&1; then exit 1; fi
    plan_want[4]=1
    profile_schedule_row selected >/dev/null 2>&1
)
install_new_schedule
[[ $(profile_maintenance_json) == '{"items":["xray","geo"],"time":"04:27"}' ]]
(
    daily_next() { echo 0; }
    [[ $(daily_checked_time inspect) == 08:00 && $(profile_maintenance_json) == *04:27* ]]
)
cp "$box/tab" "$box/saved"
INITIAL_MAINTENANCE='{"items":[]}' daily_ensure
cmp "$box/tab" "$box/saved"
echo '# [xray-manager] incompatible' >>"$box/tab"
echo "* * * * * /bin/bash $box/panel --daily" >>"$box/tab"
if profile_maintenance_json >/dev/null 2>&1; then exit 1; fi
: >"$box/tab"
(
    STATE_DIR=$box/light
    mkdir "$STATE_DIR"
    echo '{"version":2,"MODE":"light"}' >"$STATE_DIR/settings.json"
    MODE=light LIGHT_AGH=0
    daily_ensure 03:15 light
    [[ $(profile_maintenance_json) == '{"items":["xray","geo"],"time":"04:27"}' ]]
)
: >"$box/tab"
(
    STATE_DIR=$box/off
    mkdir "$STATE_DIR"
    INITIAL_MAINTENANCE='{"items":[]}'
    daily_ensure
    [[ ! -s $box/tab && -s $STATE_DIR/daily.json && $(profile_maintenance_json) == '{"items":[]}' ]]
    jq -e 'all(.[]; .==false)' "$STATE_DIR/daily.json" >/dev/null
)
echo 'PASS 自选和轻量安装按文件建计划、保留已有计划、显式停用、冲突拒绝导出'

tuning_fixture() {
    local key
    tuning_home=$box/$1
    sysdir=$tuning_home/root/etc/sysctl.d
    STATE_DIR=$tuning_home/state
    mkdir -p "$sysdir" "$STATE_DIR" "$tuning_home/kernel"
    while read -r key _; do tuning_set "$key" 1; done < <(tuning_render 1)
    tuning_set net.ipv4.tcp_rmem '4096 131072 4194304'
    tuning_set net.ipv4.tcp_wmem '4096 16384 4194304'
}
(
    tuning_fixture auto
    INITIAL_TUNING='' tuning_deploy >/dev/null 2>&1
    [[ $(profile_tuning_json) == '{"queue_depth":8192,"tcp_max_mib":8}' ]]
)
(
    tuning_fixture higher
    for key in net.core.somaxconn net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog; do
        tuning_set "$key" 65536
    done
    INITIAL_TUNING='{"queue_depth":8192}' tuning_deploy >/dev/null 2>&1
    INITIAL_TUNING=$(profile_tuning_json)
    [[ $INITIAL_TUNING == '{"base":true}' && $(profile_tuning_row) == *保留原队列* ]]
    tuning_fixture imported
    tuning_deploy >/dev/null 2>&1
    [[ $(profile_tuning_json) == "$INITIAL_TUNING" && $(tuning_read net.core.somaxconn) == 1 ]]
    [[ $(tuning_read net.ipv4.tcp_congestion_control) == bbr && $(tuning_read net.core.default_qdisc) == fq ]]
    INITIAL_READY=0 INITIAL_TUNING='' tuning_deploy >/dev/null 2>&1
    [[ $(profile_tuning_json) == '{"base":true}' ]]
)
echo 'PASS 省略调优沿用资源建议，保留更高队列后可导出、导入且不补设队列'

tuning_fixture manual
INITIAL_TUNING='{}' tuning_deploy >/dev/null 2>&1
INITIAL_READY=0 INITIAL_TUNING='' tuning_deploy >/dev/null 2>&1
[[ $(profile_tuning_json) == '{}' ]]
(
    INITIAL_TUNING='{"tcp_max_mib":24}'
    tuning_deploy >/dev/null 2>&1
    INITIAL_READY=0 INITIAL_TUNING='' tuning_deploy >/dev/null 2>&1
    [[ $(profile_tuning_json) == '{"tcp_max_mib":24}' && ! -f $sysdir/99-xray.conf ]]
)
mv "$sysdir/99-zz-xray-buffer.conf" "$box/previous"
tuning_set net.ipv4.tcp_rmem '4096 131072 4194304'
tuning_set net.ipv4.tcp_wmem '4096 16384 4194304'
tuning_prompt auto >/dev/null 2>&1
[[ $(profile_tuning_json) == '{"queue_depth":32768,"tcp_max_mib":16}' ]]
[[ $(tuning_read net.core.somaxconn) == 32768 && $(tuning_read net.ipv4.tcp_rmem) == '4096 131072 16777216' ]]
INITIAL_TUNING='{"queue_depth":65536,"tcp_max_mib":32}' tuning_prompt auto >/dev/null 2>&1
[[ $(profile_tuning_json) == '{"queue_depth":32768,"tcp_max_mib":16}' ]]
mv "$sysdir/99-zz-xray-buffer.conf" "$box/buffer"
[[ $(profile_tuning_json) == '{"queue_depth":32768}' ]]
cp "$sysdir/99-xray.conf" "$box/before-base"
cp "$STATE_DIR/tcp.original" "$box/before-original"
INITIAL_TUNING='{"tcp_max_mib":32}' tuning_deploy >/dev/null 2>&1
[[ $(profile_tuning_json) == '{"queue_depth":32768,"tcp_max_mib":32}' ]]
cmp "$sysdir/99-xray.conf" "$box/before-base"
cmp "$STATE_DIR/tcp.original" "$box/before-original"
mv "$sysdir/99-zz-xray-buffer.conf" "$box/new-buffer"
ln -s "$box/buffer" "$sysdir/99-zz-xray-buffer.conf"
if profile_tuning_json >/dev/null 2>&1; then exit 1; fi
mv "$sysdir/99-zz-xray-buffer.conf" "$box/symlink"
echo 'net.core.somaxconn = 8192' >>"$sysdir/99-xray.conf"
if profile_tuning_json >/dev/null 2>&1; then exit 1; fi
echo 'PASS 受管网络调优开关、独立 TCP 上限、队列和缓冲往返、重装保留、异常文件拒绝导出'
