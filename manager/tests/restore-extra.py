#!/usr/bin/env python3
"""Destructive *lab-only* round trip. Execute only on the isolated vpsmgrlab guest."""
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import stat
import subprocess
import sys

PANEL = Path("/root/config_xray.sh")
AGH = Path("/etc/AdGuardHome/AdGuardHome.yaml")
GUARD = Path("/etc/xray/manager/security.json")
CERT = Path("/etc/nginx/cert")
ACME = Path("/root/.acme.sh")
STORE = Path("/root/bak/components")
MARKER = ACME / (".vpsmgr-restore-" + secrets.token_hex(10))
POINT = re.compile(r"[0-9]{8}-[0-9]{6}\.[A-Za-z0-9]{8}")
END = re.compile(r"(?m)^ +0 +返回[^\n]*\n")
CONFIRM = "仅恢复可信来源的备份。"
ENV = dict(os.environ, TERM="dumb", NO_COLOR="1", COLUMNS="96", LINES="48")
phase = "guest guard"
points = {}


def require(ok, why):
    if not ok:
        raise RuntimeError(why)


def stage(value):
    global phase
    phase = value
    print("TEST", value, flush=True)


def ensure_lab():
    require(os.geteuid() == 0 and socket.gethostname() == "vpsmgrlab", "lab guest required")
    require((Path("/etc/debian_version").read_text().strip().split(".", 1)[0] == "13"
             and Path("/root/first-id").is_file()), "Debian 13 lab marker required")
    for path in (PANEL, AGH, GUARD, ACME, STORE):
        require(path.exists() and path.resolve() == path, "unexpected lab path")
    require(PANEL.stat().st_uid == 0 and not PANEL.stat().st_mode & 0o022, "untrusted panel")
    require(not list(STORE.glob(".restore-*.json")), "unfinished restore exists")
    os.umask(0o077)


def safe_reason(output):
    # Allow-list known diagnostics, never print a child transcript or command input.
    for hint in ("安全防护应用失败", "安全策略校验失败", "计划应用失败", "未通过候选校验",
                 "AdGuard Home 备份失败", "配置已被修改", "程序归属或权限异常", "预检失败",
                 "无法读取", "安装路径异常", "管理操作锁等待超时", "服务状态已改变",
                 "确认期间文件有变化", "无法备份", "组件备份不完整", "证书与域名",
                 "操作未完成", "无法授权", "未执行恢复", "配置未改变", "无需恢复"):
        if hint in output:
            return hint
    return "no completed receipt"


def command(*args, data=""):
    child = subprocess.run(args, input=data, text=True, env=ENV, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=360)
    require(child.returncode == 0, f"{Path(args[0]).name} exit {child.returncode}, {safe_reason(child.stdout)}")
    return child.stdout


def panel(*args, data=""):
    return command("/bin/bash", str(PANEL), *args, data=data)


def backup(component):
    before = set(STORE.iterdir())
    panel("--backup", component)
    created = [d for d in STORE.iterdir() if d not in before and POINT.fullmatch(d.name)]
    require(len(created) == 1, "new restore point not unique")
    d = created[0]
    info = json.loads((d / "manifest.json").read_bytes())["metadata"]
    require(info["kind"] == "manual" and list(info["parts"]) == [component], "wrong backup scope")
    require(info["id"] == d.name and (d / f"{component}.tar.gz").is_file(), "archive missing")
    if component == "system":
        require("etc/xray/manager/security.json" in info["parts"]["system"]["roots"],
                "system backup omitted security settings")
    panel("--verify-backup", d.name)
    return d.name


def restore(component):
    args = ("--restore", points[component], component)
    text = panel(*args, data="n\n")
    require("已取消恢复" in text and CONFIRM in text, safe_reason(text))
    text = panel(*args, data="y\n")
    require("组件恢复完成" in text, safe_reason(text))


def cache_edit(size):
    # DNS > 参数设置 > 缓存. Keep its enabled flag, TTL limits and optimistic mode.
    seq = ["3", "6", "3", "", str(size), "", "", "", "y", "0", "0", "0"]
    text = panel(data="\n".join(seq) + "\n")
    require("AdGuard Home 配置已保存。" in text and "操作未完成" not in text, safe_reason(text))
    require(agh_data()["dns"]["cache_size"] == size * 1048576, "cache change not applied")


def agh_data():
    import yaml
    return yaml.safe_load(AGH.read_text())


def agh_options():
    data = agh_data()
    return data["users"], data["dns"], data["tls"]


def services():
    pids = {}
    for service in ("AdGuardHome", "nginx", "xray", "bark-server", "cron", "vps-guard"):
        command("systemctl", "is-active", "--quiet", service)
        pids[service] = int(command("systemctl", "show", "--value", "-p", "MainPID", service))
        require(pids[service] > 0, "service missing")
    return pids


def stable_files():
    # Certificate identity, current-generation link, program bytes, core configs and root schedule.
    paths = [CERT / "private.key", CERT / "fullchain.crt", ACME / "acme.sh",
             Path("/etc/xray/manager/settings.json"), Path("/etc/nginx/nginx.conf"),
             Path("/var/lib/bark-server/bark.db")]
    return (tuple(hashlib.sha256(f.read_bytes()).digest() for f in paths),
            tuple(os.readlink(CERT / f) for f in ("private.key", "fullchain.crt", ".xray-current")),
            command("crontab", "-l"))


def verify_access():
    require(AGH.owner() == "adguardhome" and stat.S_IMODE(AGH.stat().st_mode) == 0o600, "AGH permissions")
    for account in ("adguardhome", "xray"):
        command("runuser", "-u", account, "--", "test", "-r", str(CERT / "private.key"))
        command("runuser", "-u", account, "--", "test", "!", "-w", str(CERT / "private.key"))
    panel("--guard", "check")


def marker():
    with MARKER.open("x") as handle:
        handle.write("disposable Debian 13 restore check\n")


def mixed_restore():
    """Drive the real 6 > 2 > 2 chooser via --restore. Never assume a latest ID."""
    p = subprocess.Popen(["/bin/bash", str(PANEL), "--restore"], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV, start_new_session=True)
    def key(k):
        p.stdin.write(f"{k}\n".encode())
        p.stdin.flush()

    def screen(label, choice=None, confirmation=False):
        if choice is not None:
            key(choice)
        raw = bytearray()
        while len(raw) < 2_000_000:
            line = p.stdout.readline()
            if not line:
                raise RuntimeError("restore exited early, " + safe_reason(raw.decode(errors="ignore")))
            raw.extend(line)
            row = line.decode(errors="ignore")
            if (CONFIRM in row if confirmation else END.search(row)):
                break
        else:
            raise RuntimeError("oversize restore response")
        page = raw.decode(errors="replace")
        require(label in page, "wrong restore screen, expected " + label)
        return page

    def too_slow(*unused):
        raise RuntimeError("timeout in component picker")

    def chosen(n, page):
        require(f"已选 {n} 项" in page, "unexpected number of selected components")

    previous_handler = signal.signal(signal.SIGALRM, too_slow)
    signal.alarm(540)
    try:
        screen("按组件恢复")
        screen("更换恢复点", 2)
        chosen(0, screen("更换恢复点", 7))
        for n, (i, component) in enumerate(((3, "acme"), (4, "agh"), (6, "system")), 1):
            chosen(n, screen("更换恢复点", i))
            screen("选择组件", 8)
            listing = screen("更换恢复点", i)
            suffix = points[component].split(".")[1]
            options = re.findall(r"(?m)^ +(\d+) +[^\n]*\n +" + re.escape(suffix) + r" +", listing)
            require(len(options) == 1, f"baseline {component} not selectable")
            chosen(n, screen("预览恢复", options[0]))
        preview = screen("将恢复", 9, True)
        require(all(i in preview for i in points.values()), "picker returned different origins")
        require("证书与 ACME、AdGuard Home、系统设置" in preview, "wrong component scope")
        receipt = p.communicate(input=b"y\n", timeout=360)[0].decode(errors="replace")
        require(p.returncode == 0 and "组件恢复完成。" in receipt, safe_reason(receipt))
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous_handler)
        if p.poll() is None:
            os.killpg(p.pid, signal.SIGTERM)
            p.wait(timeout=20)


def main():
    ensure_lab()
    stage("preflight and manual per-component baselines")
    old = services()
    originals = stable_files()
    original_guard = json.loads(GUARD.read_bytes())
    require(original_guard["mode"] == "observe" and not original_guard["notify"]["login"],
            "use observe mode with login notifications off")
    original_options = agh_options()
    size = 8 if original_options[1]["cache_size"] != 8 * 1048576 else 12
    verify_access()
    for component in ("agh", "acme", "system"):
        points[component] = backup(component)
    require(len(set(points.values())) == 3, "expected three different origins")
    print("PASS three independent manual archives and verification", flush=True)

    stage("ADG menu cache edit and standalone restore")
    cache_edit(size)
    edited = services()
    require(edited["AdGuardHome"] != old["AdGuardHome"], "ADG did not restart")
    restore("agh")
    restored = services()
    require(restored["AdGuardHome"] != edited["AdGuardHome"], "ADG restore not applied")
    require(agh_options() == original_options, "AGH account, DNS or TLS drift")
    require(all(old[k] == restored[k] for k in old if k != "AdGuardHome"), "unrelated restart")
    verify_access()
    print("PASS menu edit, cancel and apply ADG-only restore; credentials and permissions preserved", flush=True)

    stage("ACME-only restoration of a harmless archive marker")
    marker()
    restore("acme")
    require(not MARKER.exists(), "ACME marker survived restoration")
    require(originals == stable_files(), "certificate, Bark, core files or crontab changed")
    require(services() == restored, "unchanged certificate triggered a service restart")
    verify_access()
    print("PASS ACME-only restore; unchanged certificate, links and running services", flush=True)

    stage("mixed restore with explicit per-component selections")
    cache_edit(size)
    marker()
    before_mix = services()
    threshold = 7 if original_guard["rules"]["ssh"]["limit"] != 7 else 6
    panel("--guard", "set", "ssh", "limit", str(threshold))
    require(json.loads(GUARD.read_bytes())["rules"]["ssh"]["limit"] == threshold, "guard edit missing")
    mixed_restore()
    require(not MARKER.exists() and agh_options() == original_options, "mixed archive or AGH drift")
    require(json.loads(GUARD.read_bytes()) == original_guard, "guard policy did not round-trip")
    live = json.loads(panel("--guard", "status", "--json"))
    require(live["config"] == original_guard and live["running"] and not live["table"],
            "live guard did not return to observe mode")
    require(originals == stable_files(), "unrelated data drift after mixed restore")
    after = services()
    require(after["AdGuardHome"] != before_mix["AdGuardHome"], "mixed AGH restore not applied")
    require(all(after[k] == old[k] for k in old if k not in ("AdGuardHome", "vps-guard")),
            "unrelated service changed during mixed restore")
    require(not list(STORE.glob(".restore-*.json")), "unfinished restore record")
    verify_access()
    print("PASS explicit mixed origins for ACME, ADG and system; live guard verified; crontab and Bark unchanged")


if __name__ == "__main__":
    try:
        main()
    except Exception as err:
        # Do not echo child stdout, YAML content, credentials, tokens or tracebacks.
        reason = str(err) if type(err) is RuntimeError else type(err).__name__
        print(f"FAIL {phase} — {reason}", file=sys.stderr)
        if points:
            print("Lab baselines:", " ".join(f"{c}={ident}" for c, ident in points.items()), file=sys.stderr)
        sys.exit(1)
    finally:
        if points and MARKER.is_file() and not MARKER.is_symlink():
            MARKER.unlink()
