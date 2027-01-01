#!/usr/bin/env python3
"""用临时归档和真实 PTY 检查清屏、降级选择和中断重试。不会操作本机服务。"""
import json
import os
import pty
import select
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

CLEAR = b"\x1b[H\x1b[2J"
INIT = r'''
set -Eeuo pipefail
umask 077
# 临时恢复记录由当前测试用户创建，正式脚本仍要求 root 属主。
source <(sed -e '/^main "\$@"/d; /^SELF=/d' -e "s/== 600:0 ]]/== 600:$EUID ]]/g" \
    -e "s|/etc/cron|$PWD/cron|g" "$1")
WORK=$PWD/work live=$PWD/host
ui_size
cb_root(){ printf %s "$live"; }
crontab(){
    [[ $* == -l ]] || exit 97
    echo 'no crontab for root' >&2
    return 1
}
cb_sysinfo(){ printf '%s\n' '{"time":"none","ufw":[]}'; }
cb_preflight(){ declare -gA CB_SVC=(); declare -ga CB_SVC_PARAMS=(); }
cb_quiesce(){ [[ ! -e interrupt ]]; }
cb_before(){ :; }
cb_activate(){ :; }
cb_xray_removed(){ return 1; }
systemctl(){ exit 96; }
lock_manager(){ :; }
'''

def invoke(body, success=True):
    result = subprocess.run(["bash", "-c", INIT + body, "panel", str(script)], cwd=case,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=20)
    assert (result.returncode == 0) == success, result.stdout[-400:]
    return result.stdout.strip()

def screen(body, steps):
    master, slave = pty.openpty()
    termios.tcsetwinsize(slave, (32, 65))
    env = dict(os.environ, TERM="xterm-256color", NO_COLOR="1")
    with subprocess.Popen(["bash", "-c", INIT + body, "panel", str(script)], cwd=case, env=env,
                          stdin=slave, stdout=slave, stderr=slave) as child:
        try:
            for key, marker, required in steps:
                if key:
                    os.write(master, key.encode())
                buf = b""
                deadline = time.monotonic() + 15
                while marker.encode() not in buf or termios.tcgetattr(slave)[3] & termios.ICANON:
                    assert time.monotonic() < deadline and child.poll() is None, (key, marker, buf[-480:].decode(errors="replace"))
                    if select.select([master], [], [], .05)[0]:
                        buf += os.read(master, 32768)
                frame = buf.rsplit(CLEAR, 1)[-1].decode()
                assert all(word in frame for word in required), (required, frame[-600:])
            os.write(master, b"0")
            assert child.wait(timeout=10) == 0
        finally:
            if child.poll() is None:
                child.kill()
            os.close(slave)
            os.close(master)

with tempfile.TemporaryDirectory(prefix="cb-ui-") as base:
    case = Path(base)
    if len(sys.argv) == 2:
        script = Path(sys.argv[1]).resolve(strict=True)
    else:
        script = case / "panel.sh"
        subprocess.run([sys.executable, "-B", str(Path(__file__).resolve().parents[1] / "build.py"),
                        "-o", str(script)], check=True, stdout=subprocess.DEVNULL)
    (case / "work").mkdir()
    live = case / "host"
    store = live / "root/bak/components"
    config = live / "etc/nginx/nginx.conf"
    database = live / "var/lib/bark-server/bark.db"
    for path in [config, database, live / "etc/nginx/conf.d/xray_site.conf",
                 live / "etc/systemd/system/bark-server.service", live / "etc/xray/manager/security.json"]:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("valid")
    good = invoke("cb_capture manual '' nginx bark system")
    config.write_text("changed")
    for _ in range(2):
        bad = invoke("cb_capture manual '' nginx bark system")
        (store / bad / "nginx.tar.gz").write_bytes(b"bad")
    malformed = store / "20000101-000000.abcdefgh"
    malformed.mkdir(mode=0o700)
    notice = "已跳过 2 份（压缩包损坏）"
    # 无论等待页或菜单重画多少次，都只检查最终可交互的一帧。
    screen("cb_cli_restore", [
        ("", "Esc", ["按组件恢复"]),
        ("2", "Esc", [notice, malformed.name]),
        ("7", "Esc", ["已选 0 项"]),
        ("9", "Esc", ["请至少选择一个组件", notice]),
        ("7", "Esc", ["已选 3 项"]),
        ("9", "[y/N]", [notice, "选用", good]),
        ("n", "Esc", ["已取消恢复", "按组件恢复"]),
        ("1", "Esc", [malformed.name]),
        ("1", "Esc", ["压缩包损坏", "已选 2 项"]),
        ("0", "Esc", [malformed.name]),
        ("0", "Esc", ["按恢复点恢复"]),
    ])
    screen("cb_ui_manage", [
        ("", "Esc", ["删除指定备份"]),
        ("4", "Esc", [malformed.name]),
        ("1", "[y/N]", ["确认删除"]),
        ("n", "Esc", ["已取消删除", "删除指定备份"]),
    ])
    assert (store / bad).is_dir() and config.read_text() == "changed"
    print("PASS 单点、组合和删除均保留异常清单提示，连续坏包显示跳过原因和实际来源，取消不写入")
    marker = store / (".restore-" + good + ".json")
    (case / "interrupt").touch()
    invoke("cb_restore " + good + " nginx bark <<<y", success=False)
    record = json.loads(marker.read_text())
    assert record["selected"] == ["nginx", "bark"] and record["changed"] == "nginx"
    assert "上次勾选范围" in invoke("cb_restore " + good + " nginx <<<y", success=False)
    assert "单点恢复未完成" in invoke("cb_engine choices")
    assert marker.exists() and config.read_text() == "changed"
    # 未改变的组件仍属于原计划。若其备份已损坏，不可缩小范围继续。
    archived = store / good / "bark.tar.gz"
    data = archived.read_bytes()
    archived.write_bytes(b"bad")
    assert "未缩小恢复范围" in invoke("cb_available " + good + " restore", success=False)
    # 备份包不可用时仍须能找到中断现场。取消核对不执行回退。
    marker.write_text(json.dumps(dict(record, publishing=[["nginx"]])))
    screen("cb_ui_restore", [
        ("", "Esc", ["按恢复点恢复"]),
        ("1", "Esc", ["北京时间"]),
        ("3", "Esc", ["核对中断的文件替换", "核对完成前保留恢复记录"]),
        ("9", "[y/N]", ["先回退中断的文件替换"]),
        ("n", "Esc", ["已保留原件和进度"]),
    ])
    assert json.loads(marker.read_text())["publishing"] and config.read_text() == "changed"
    archived.write_bytes(data)
    marker.write_text(json.dumps(dict(record, source="0" * 64)))
    assert "上次勾选范围" in invoke("cb_restore " + good + " nginx bark <<<y", success=False)
    marker.write_text(json.dumps(record))
    print("PASS 原勾选项不可用时阻止缩小范围，备份来源不一致时拒绝重试")
    # 模拟读取进度后、查询范围前重试记录消失。不得回退到全选组件。
    screen("cb_available(){ echo 'nginx bark system'; }; cb_ui_restore", [
        ("", "Esc", ["按恢复点恢复"]),
        ("1", "Esc", ["北京时间"]),
        ("3", "按任意键继续", ["恢复进度已变化"]),
        (" ", "Esc", ["按恢复点恢复"]),
    ])
    assert json.loads(marker.read_text()) == record
    screen("cb_ui_restore", [
        ("", "Esc", ["按恢复点恢复"]),
        ("1", "Esc", ["北京时间"]),
        ("3", "Esc", ["仅重试上次勾选", "已选 2 项", "Nginx、Bark"]),
        ("0", "Esc", ["北京时间"]),
        ("3", "Esc", ["仅重试上次勾选", "已选 2 项", "Nginx、Bark"]),
        ("9", "[y/N]", ["发布前", "仅重试上次勾选"]),
        ("n", "Esc", ["已取消恢复"]),
    ])
    (case / "interrupt").unlink()
    assert "组件恢复完成" in invoke("cb_cli_restore " + good + " <<<y")
    assert not marker.exists() and config.read_text() == database.read_text() == "valid"
    print("PASS 恢复中断保存原始选择，含未变化组件，错误范围仍被拒绝，重试后应用并清除进度")
    marker.write_text(json.dumps(record))
    marker.chmod(0o600)
    old = invoke("cb_engine retry-state " + good)
    marker.write_text(json.dumps(record, indent=2))
    assert "进度已变化" in invoke("cb_engine abandon-single " + good + " " + old, success=False)
    assert marker.exists()
    retry = [("", "Esc", ["按恢复点恢复"]), ("1", "Esc", ["北京时间"]),
             ("3", "Esc", ["放弃重试记录", "保留备份"]), ("2", "[y/N]", ["不回滚"])]
    screen("cb_ui_restore", retry + [("n", "Esc", ["已保留恢复点和重试记录"])])
    assert json.loads(marker.read_text()) == record
    archived.write_bytes(b"bad")
    screen("cb_ui_restore", retry + [("y", "按任意键继续", ["备份已保留"]), (" ", "Esc", ["按恢复点恢复"])])
    assert not marker.exists() and archived.read_bytes() == b"bad"
    assert config.read_text() == database.read_text() == "valid"
    archived.write_bytes(data)
    print("PASS 放弃单点重试先核对进度，取消保留记录，组件包损坏时仍能只清记录")
    config.write_text("changed")
    (case / "interrupt").touch()
    invoke(f"cb_restore mix:nginx={good},bark={good} nginx bark <<<y", success=False)
    mixed = store / ".restore-mix.json"
    start = [("", "Esc", ["按组件恢复"]),
             ("2", "Esc", ["预览恢复", "已选 2 项", "放弃重试记录", "保留备份"])]
    screen("cb_ui_restore", start + [("1", "[y/N]", ["发布前", good]), ("n", "Esc", ["已取消恢复"])])
    # 在重试页等待选择时改写合成记录，旧页面不得继续。
    changed = 'ui_choice(){ echo >>"$live/root/bak/components/.restore-mix.json"; printf -v "$1" 1; }'
    assert "恢复进度已变化" in invoke(changed + "; cb_ui_mix", success=False)
    assert mixed.exists() and config.read_text() == "changed"
    screen("cb_ui_restore", start + [("2", "[y/N]", ["放弃重试"]), ("y", "按任意键继续", ["已清除组合恢复进度"]),
                                     (" ", "Esc", ["按组件恢复"])])
    assert not mixed.exists() and archived.read_bytes() == data
    print("PASS 单点进度变化停止重试，组合重试仍用 1 预览、2 放弃并保留备份")
    (store / good / "nginx.tar.gz").write_bytes(b"bad")
    screen("cb_ui_restore", [
        ("", "Esc", ["按组件恢复"]),
        ("2", "Esc", ["已跳过 3 份", "暂无可用备份"]),
        ("0", "Esc", ["按恢复点恢复"]),
    ])
    print("PASS 全部候选受损时保留原因，不勾选损坏组件")
    screen("cb_ui_restore", [
        ("", "Esc", ["按组件恢复"]),
        ("1", "Esc", ["北京时间"]),
        ("1", "Esc", ["压缩包损坏"]),
        ("0", "Esc", ["北京时间"]),
        ("0", "Esc", ["按组件恢复"]),
    ])
    for tgz in store.glob("*/*.tar.gz"):
        tgz.write_bytes(b"bad")
    screen("cb_ui_restore", [
        ("", "Esc", ["按组件恢复"]),
        ("2", "按任意键继续", ["压缩包损坏", "暂无通过校验", malformed.name]),
        (" ", "Esc", ["按组件恢复"]),
    ])
    print("PASS 所有组件都无有效副本时保留异常明细，等待确认后返回")
