"""Trusted log inputs. Never treat an arbitrary URL or status as an auth attempt."""
import json
import os
import re
import stat
import subprocess
import sys
import time
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path

from .rules import require

SSH_EXES = {"/usr/sbin/sshd", "/usr/lib/openssh/sshd-session", "/usr/lib/openssh/sshd-auth"}
SSH_AUTH = re.compile(
    r"(Failed|Accepted) (?:publickey|password|keyboard-interactive(?:/pam)?|hostbased|gssapi-with-mic)"
    r" for .+ from ([0-9a-fA-F.:]+) port [0-9]+ ssh2(?:[: ].*)?"
)
AGH_PREFIX = (r"(?:[0-9/.: +TZ-]+\s+)?(?:\[(?:info|error)\]\s+)?"
              r"(?:(?:web|webapi|auth|http|control|api): )?")
AGH_LOGIN = re.compile(AGH_PREFIX + r'successful login user=(?:"(?:[^"\\]|\\.)*"|\S+) ip=([0-9a-fA-F.:]+)')
AGH_DENIED = re.compile(
    AGH_PREFIX + r'http error host=(?:"(?:[^"\\]|\\.)*"|\S+) method=POST '
    r'url=/control/login(?:\?\S*)? status=403 ip=([0-9a-fA-F.:]+) '
    r'(?:err|error)="invalid username or password"'
)
NGINX = re.compile(
    r'^(?P<ip>[a-fA-F0-9:.]+) - [^ ]+ \[(?P<date>[^\]]{26})\] '
    r'"POST (?P<path>[^ "?]+)(?:\?[^ "]*)? HTTP/[0-9.]+" (?P<status>401|2[0-9]{2}) '
)
MONTHS = {m: str(i).zfill(2) for i, m in enumerate(
    "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(), 1)}


def parse_journal(entry):
    text = entry.get("MESSAGE")
    if not isinstance(text, str) or len(text) > 8192 or "\n" in text:
        return None
    exe = entry.get("_EXE", "")
    if isinstance(exe, str) and exe in SSH_EXES and entry.get("_UID") == "0":
        match = SSH_AUTH.fullmatch(text)
        if match:
            return "ssh", match[2], match[1] == "Accepted"
    if (entry.get("_SYSTEMD_UNIT") == "AdGuardHome.service"
            and exe == "/usr/local/bin/AdGuardHome"):
        if match := AGH_LOGIN.fullmatch(text):
            return "agh", match[1], True
        if match := AGH_DENIED.fullmatch(text):
            return "agh", match[1], False
    return None


def parse_line(name, line, rule):
    if name == "custom":
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            return None
        if (isinstance(event, dict) and isinstance(event.get("ip"), str)
                and event.get("result") in ("success", "failure")):
            # Older custom sources have no timestamp. New ones may send Unix seconds.
            at = event.get("at")
            if "at" not in event or (type(at) is int and 0 < at < 2**40):
                return name, event["ip"], event["result"] == "success", at
    elif name == "nginx":
        match = NGINX.match(line)
        if match and match["path"] == rule["uri"]:
            # Nginx $time_local uses English month names regardless of our locale.
            raw = match["date"]
            try:
                stamp = raw[:3] + MONTHS[raw[3:6]] + raw[6:]
                at = int(datetime.strptime(stamp, "%d/%m/%Y:%H:%M:%S %z").timestamp())
            except (KeyError, ValueError, OverflowError, OSError):
                return None
            return name, match["ip"], match["status"] != "401", at
    return None


@contextmanager
def log_file(name):
    path = Path(name)
    for parent in path.parents:
        info = parent.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
                "日志父目录须归 root 所有，不得是软链接或允许非 root 写入")
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        # Debian nginx logrotate can assign the log to www-data:adm.
        require(stat.S_ISREG(info.st_mode) and info.st_uid in (0, 33)
                and not info.st_mode & 0o022 and info.st_nlink == 1,
                "日志须是受信任的普通文件，禁止软链接、硬链接或组写入")
        yield stream, info


def file_batch(name, rule, state):
    with log_file(rule["path"]) as (stream, info):
        identity = [rule["path"], info.st_dev, info.st_ino]
        last = state["files"].get(name)
        same = last and last["id"] == identity and last["offset"] <= info.st_size
        # On first attachment do not ingest historical logins. A rotated
        # log is new, but changing the chosen log is a fresh attachment.
        if same:
            stream.seek(last["offset"])
        elif not last or last["id"][0] != rule["path"]:
            stream.seek(0, os.SEEK_END)
        result = []
        skip = last.get("skip", False) if same else False
        for _ in range(256):
            line = stream.readline(8192)
            if not line:
                break
            if not line.endswith(b"\n"):
                if len(line) < 8192:
                    stream.seek(-len(line), os.SEEK_CUR)
                    break
                skip = True
                continue
            if skip:
                skip = False
                continue
            event = parse_line(name, line.decode("utf-8", "replace"), rule)
            if event:
                result.append(event)
        state["files"][name] = dict(id=identity, offset=stream.tell(), skip=skip)
        return result


class Journal:
    def __init__(self, state):
        since = state.get("last_us", 0) or (time.time_ns() // 1000)
        self.proc = subprocess.Popen([
            "journalctl", "--follow", "--no-tail", "--no-pager", "--output=json",
            "--output-fields=MESSAGE,_EXE,_UID,_SYSTEMD_UNIT",
            "--since=@" + str(since // 1000000),
            "_SYSTEMD_UNIT=AdGuardHome.service", "+", "_COMM=sshd", "+",
            "_COMM=sshd-session", "+", "_COMM=sshd-auth",
        ], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
        self.since = since
        self.fd = self.proc.stdout.fileno()
        os.set_blocking(self.fd, False)
        self.chunk = b""

    def close(self):
        self.proc.terminate()
        self.proc.stdout.close()
        try:
            self.proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()

    def poll(self, state):
        if self.proc.poll() is not None:
            raise RuntimeError("读取 systemd 日志失败")
        batch = []
        try:
            self.chunk += os.read(self.fd, 65536)
        except BlockingIOError:
            return batch
        *rows, self.chunk = self.chunk.split(b"\n")
        if len(self.chunk) > 262144:
            self.chunk = b""
        for line in rows:
            try:
                item = json.loads(line)
                cursor = item["__CURSOR"]
                at = int(item["__REALTIME_TIMESTAMP"])
            except (ValueError, KeyError, TypeError, RecursionError):
                continue
            if at < max(self.since, state["last_us"]) or cursor in state["seen"]:
                continue
            if at != state["last_us"]:
                state["seen"].clear()
            state["last_us"] = at
            state["seen"].append(cursor)
            del state["seen"][:-256]
            if event := parse_journal(item):
                batch.append((*event, at // 1000000))
        return batch
