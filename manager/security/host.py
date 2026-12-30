"""Guard-owned host resources and read-only sources of protected addresses."""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import shutil
import stat
import subprocess
import tempfile
from contextlib import contextmanager
from pathlib import Path

from .rules import address, bans, defaults, require, validate, validate_entry

CONFIG = Path("/etc/xray/manager/security.json")
STATE = Path("/var/lib/vps-guard/state.json")
UNIT = Path("/etc/systemd/system/vps-guard.service")
SERVICE = UNIT.name
SCRIPT = "/root/config_xray.sh"
TABLE = "vps_guard"
TAG = "managed-vps-guard-v1"
UNIT_TEXT = """# managed-vps-guard-v1
[Unit]
Description=VPS authentication monitor
After=network.target ufw.service nftables.service systemd-journald.service

[Service]
Type=notify
ExecStart=/bin/bash /root/config_xray.sh --guard run
Restart=on-failure
RestartSec=5
TimeoutStartSec=45
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_ADMIN CAP_DAC_READ_SEARCH
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/vps-guard /etc/xray/manager
ProtectHome=read-only
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK

[Install]
WantedBy=multi-user.target
"""


def run(*args, data=None, optional=False, timeout=12):
    child = subprocess.run(args, input=data, text=True, encoding="utf-8", errors="replace",
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                           env={**os.environ, "LC_ALL": "C"})
    if child.returncode and not optional:
        raise RuntimeError(f"{args[0]} 执行失败 ({child.returncode})  {child.stderr.strip()[:220]}")
    return child


def prepare(path):
    path.mkdir(mode=0o700, exist_ok=True, parents=True)
    for outer in [path, *path.parents]:
        st = outer.lstat()
        require(stat.S_ISDIR(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o022,
                "安全目录需由 root 管理，不能是链接或允许其他用户写入")


def safe_file(path, private=True):
    if not path.exists() and not path.is_symlink():
        return False
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid == 0 and st.st_nlink == 1 and
            not st.st_mode & (0o077 if private else 0o022), f"文件所有者或权限异常 {path}")
    return True


def atomic(path, text, mode=0o600):
    prepare(path.parent)
    exists = safe_file(path, private=mode == 0o600)
    if exists and path.read_text() == text:
        return
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            out.write(text)
            out.flush()
            os.fchmod(out.fileno(), mode)
            os.fsync(out.fileno())
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


@contextmanager
def lock():
    prepare(STATE.parent)
    fd = os.open(STATE.parent / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def load_config():
    return validate(json.loads(CONFIG.read_text())) if safe_file(CONFIG) else defaults()


def new_state():
    return dict(temporary={}, protected={}, failures={}, events=[], dns={}, files={}, login_notices={},
                last_us=0, seen=[])


def load_state():
    current = new_state()
    if safe_file(STATE):
        current.update(json.loads(STATE.read_text()))
    for ip, entry in current["temporary"].items():
        validate_entry(ip, entry)
        require(entry["until"] > 0)
    return current


def save(path, value):
    atomic(path, json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def management_ip():
    try:
        return str(address(os.environ.get("SSH_CONNECTION", "").split()[0]))
    except (ValueError, IndexError):
        return None


def local_addresses():
    items = set()
    if ip := management_ip():
        items.add(ip)
    if shutil.which("ip"):
        for iface in json.loads(run("ip", "-j", "addr", "show").stdout):
            for entry in iface.get("addr_info", []):
                if entry.get("local"):
                    items.add(str(address(entry["local"])))
    if shutil.which("loginctl"):
        # Only logind sessions created by the SSH PAM module. Network peers
        # still negotiating SSH have not authenticated and cannot self-exempt.
        try:
            listing = run("loginctl", "list-sessions", "--no-legend", "--no-pager",
                          optional=True, timeout=3)
            ids = [x[0] for line in listing.stdout.splitlines()
                   if (x := line.split()) and x[0].isdecimal()]
            if ids:
                sessions = run("loginctl", "show-session", "--no-pager", "-p", "Service",
                               "-p", "RemoteHost", *ids, optional=True, timeout=3)
                for block in sessions.stdout.strip().split("\n\n"):
                    props = dict(row.split("=", 1) for row in block.splitlines() if "=" in row)
                    if props.get("Service") in ("sshd", "sshd-session"):
                        try:
                            items.add(str(address(props.get("RemoteHost", ""))))
                        except ValueError:
                            pass
        except (OSError, subprocess.TimeoutExpired):
            pass
    return items


def resolve(domain):
    try:
        response = run("getent", "ahosts", domain, optional=True, timeout=4)
        if response.returncode:
            return []
        return sorted({str(address(line.split()[0])) for line in response.stdout.splitlines() if line})
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return []


def table_rows():
    if not shutil.which("nft"):
        return []
    res = run("nft", "-j", "list", "table", "inet", TABLE, optional=True)
    if res.returncode:
        if "No such file or directory" in res.stderr:
            return []
        raise RuntimeError("无法核对 nftables 权限或表状态")
    rows = json.loads(res.stdout)["nftables"]
    tables = [o["table"] for o in rows if "table" in o]
    require(len(tables) == 1 and tables[0].get("comment") == TAG,
            "同名 nftables 表由外部管理，已停止修改")
    return rows


def nft_table():
    return bool(table_rows())


def matches(rows, active, now):
    """Skip reloading an intact table. Timeouts are always compared as expiry times."""
    sets = {row["set"]["name"]: row["set"] for row in rows if "set" in row}
    if set(sets) != {"banned4", "banned6"}:
        return False
    chains = [s["chain"] for s in rows if "chain" in s]
    if len(chains) != 1 or chains[0].get("hook") != "input" or chains[0].get("prio") != -5:
        return False
    rules = [s["rule"] for s in rows if "rule" in s]
    if len(rules) != 3:
        return False
    for version, rule in zip((4, 6), rules[1:]):
        body = rule.get("expr", [])
        if len(body) != 2 or body[1] != {"drop": None}:
            return False
        if body[0].get("match", {}).get("right") != f"@banned{version}":
            return False
    actual = {}
    for group in sets.values():
        for entry in group.get("elem", []):
            if isinstance(entry, str):
                actual[entry] = 0
            elif "elem" in entry and "expires" in entry["elem"]:
                actual[entry["elem"]["val"]] = now + entry["elem"]["expires"]
            else:
                return False
    return actual.keys() == active.keys() and all(
        abs(active[ip]["until"] - until) <= 2 for ip, until in actual.items())


def nft_rules(active, now, exists, enforce):
    # One atomic transaction for both address families. No UFW changes.
    commands = [f"delete table inet {TABLE}"] if exists else []
    if enforce:
        commands.extend([f"table inet {TABLE} {{", f'  comment "{TAG}"'])
        sets = {4: [], 6: []}
        for ip, entry in active.items():
            validate_entry(ip, entry)
            until = entry["until"]
            if until and until <= now:
                continue
            suffix = f" timeout {until - now}s" if until else ""
            sets[address(ip).version].append(ip + suffix)
        for v, items in sets.items():
            commands.append(f"  set banned{v} {{ type ipv{v}_addr; flags timeout;")
            if items:
                commands.append("    elements = { " + ", ".join(items) + " }")
            commands.append("  }")
        commands.extend([
            "  chain input {",
            "    type filter hook input priority -5; policy accept;",
            '    iifname "lo" return',
            "    ip saddr @banned4 drop",
            "    ip6 saddr @banned6 drop",
            "  }",
            "}",
        ])
    return "\n".join(commands) + "\n" if commands else ""


def apply_table(cfg, state, now):
    enforce = cfg["mode"] == "enforce"
    if enforce:
        require(shutil.which("nft"), "缺少 nftables")
    rows, active = table_rows(), bans(cfg, state)
    if enforce and matches(rows, active, now):
        return
    instructions = nft_rules(active, now, bool(rows), enforce)
    if instructions:
        run("nft", "-f", "-", data=instructions)


def service_active():
    return bool(shutil.which("systemctl") and
                run("systemctl", "is-active", "--quiet", SERVICE, optional=True).returncode == 0)


def enabled():
    """Only persistent enabled/disabled states can satisfy the selected mode."""
    result = run("systemctl", "is-enabled", SERVICE, optional=True)
    state = result.stdout.strip()
    if result.returncode == 0 and state == "enabled":
        return True
    if state == "disabled":
        return False
    return None


def engine_revision():
    # The single release includes the monitor, loader and notification hook.
    return hashlib.sha256(Path(SCRIPT).read_bytes()).hexdigest()


def unit_managed():
    if not safe_file(UNIT, private=False):
        return False
    require(UNIT.read_text().startswith("# " + TAG + "\n"), "同名服务不属于脚本，不接管")
    return True
