"""Read login events, reconcile the managed filter, and send batched receipts."""
from __future__ import annotations

import concurrent.futures
import json
import os
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone, timedelta

from . import host
from .events import Journal, file_batch
from .rules import LABELS, MAX_KEYS, address, bans, networks, prune, score


def domains(cfg):
    for item in cfg["allow"]:
        try:
            address(item.split("/", 1)[0])
        except ValueError:
            yield item


def initial_answers(cfg, state, now):
    """Resolve due exceptions before first enforcement, with one shared deadline."""
    names = []
    for name in domains(cfg):
        cached = state["dns"].get(name, {})
        expired = cached.get("ok") and now >= cached.get("expires", 0)
        if expired or cached.get("retry", 0) <= now:
            names.append(name)
    if not names:
        return {}
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=4)
    try:
        jobs = {pool.submit(host.resolve, name): name for name in names}
        done, _ = concurrent.futures.wait(jobs, timeout=5)
        # Unfinished domains remain due for the normal asynchronous loop.
        return {jobs[job]: job.result() for job in done}
    finally:
        pool.shutdown(wait=False, cancel_futures=True)


def refresh(cfg, state, now, answers):
    dns = state["dns"]
    wanted = set(domains(cfg))
    for key in set(dns) - wanted:
        del dns[key]
    for name, ips in answers.items():
        if name not in wanted:
            continue
        entry = dns.setdefault(name, {})
        if ips:
            entry.update(ips=ips, expires=now + 1800)
        if not ips and entry.get("ok") is not False:
            print(f"白名单域名暂时无法解析  {name}", file=sys.stderr)
        entry.update(ok=bool(ips), retry=now + (300 if ips else 60))


def wall_time(epoch):
    return datetime.fromtimestamp(epoch, timezone(timedelta(hours=8))).strftime("%Y-%m-%d %H:%M:%S")


def notice(items):
    first = items[0]
    kind = first["action"]
    label = LABELS[first["source"]]
    if kind == "login":
        title, heading = "【VPS】登录成功", "检测到成功登录"
    else:
        title, heading = "【VPS】安全警报", "已封禁异常登录来源"
    lines = [heading, "", f"服务　{label}", f"来源　{first['ip']}", f"时间　{wall_time(first['at'])}（北京时间）"]
    if kind == "ban":
        end = first["until"]
        lines += ["范围　全部入站端口", "解除　" + (wall_time(end) if end else "永久封禁")]
    if len(items) > 1:
        lines.append(f"\n本批共 {len(items)} 次同类事件，详情见安全防护。")
    return {"title": title, "body": "\n".join(lines)}


def send(items):
    try:
        result = host.run("/bin/bash", host.SCRIPT, "--guard-notify",
                          data=json.dumps(notice(items), ensure_ascii=False),
                          optional=True, timeout=20)
        if result.returncode in (0, 75):
            return result.returncode == 0
    except (OSError, RuntimeError, subprocess.TimeoutExpired):
        pass
    print("Bark 安全通知未送达", file=sys.stderr)
    return False


def reserve_login(settings, state, ip, now):
    """A fixed window per canonical address. Another login never extends it."""
    if not settings["dedup"]:
        return True
    sent = state["login_notices"]
    if ip in sent and 0 <= now - sent[ip] < settings["interval"]:
        return False
    if len(sent) >= MAX_KEYS:
        del sent[min(sent, key=sent.get)]
    sent[ip] = now
    return True


def deliver_login(event, reserved):
    if send([event]) or reserved is None:
        return
    # A paused Bark server or a rejected delivery must not suppress the next login.
    with host.lock():
        state = host.load_state()
        if state["login_notices"].get(event["ip"]) == reserved:
            del state["login_notices"][event["ip"]]
            host.save(host.STATE, state)


def ready():
    if path := os.environ.get("NOTIFY_SOCKET"):
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.sendto(b"READY=1", path.replace("@", "\0", 1) if path.startswith("@") else path)


def protect_logins(state, batch, now):
    """Bridge the time until logind sees a new session. Only use trusted SSH successes."""
    protected = state["protected"]
    for source, raw, success, at in batch:
        if source != "ssh" or not success or not now - 60 < at <= now + 5:
            continue
        try:
            ip = str(address(raw))
        except ValueError:
            continue
        protected[ip] = max(protected.get(ip, 0), at + 60)


def recheck_sources(cfg, state, messages, now):
    """Check newly authenticated management addresses again before installing a ban."""
    local = host.local_addresses()
    nets, _ = networks(cfg, state, now, local)
    proposed = bans(cfg, state)
    prune(cfg, state, now, nets, log_release=False)
    skipped = proposed.keys() - bans(cfg, state).keys()
    if skipped:
        def committed(event):
            ip = event["ip"]
            return not (event["action"] == "ban" and ip in skipped and
                        event["at"] == proposed[ip]["at"] and event["until"] == proposed[ip]["until"])
        state["events"] = list(filter(committed, state["events"]))
        messages[:] = list(filter(committed, messages))
    return local


def ingest(cfg, state, batch, now, local, answers, blocked_files, *, login_slots=1024):
    """Process a bounded batch, including successes on allowlisted addresses."""
    refresh(cfg, state, now, answers)
    protect_logins(state, batch, now)
    nets, _ = networks(cfg, state, now, local)
    prune(cfg, state, now, nets)
    for source in ("nginx", "custom"):
        rule = cfg["rules"][source]
        if not rule["enabled"]:
            state["files"].pop(source, None)
            continue
        if blocked_files.get(source, 0) > now:
            continue
        try:
            for kind, ip, success, stamp in file_batch(source, rule, state):
                batch.append((kind, ip, success, now if stamp is None else stamp))
        except (OSError, ValueError) as exc:
            print(f"{source} 日志不可用  {exc}", file=sys.stderr)
            blocked_files[source] = now + 60
    notices = state["login_notices"]
    settings = cfg["notify"]
    for addr, sent_at in list(notices.items()):
        if not settings["login"] or not settings["dedup"] or not 0 <= now - sent_at < settings["interval"]:
            del notices[addr]
    messages = []
    for source, ip, success, at in batch:
        rule = cfg["rules"][source]
        if at > now + 5 or at < now - rule["window"]:
            continue
        event = score(cfg, state, source, ip, success, at, nets, now=now)
        if not event:
            continue
        action = event["action"]
        if action == "login" and settings["login"] and login_slots > 0:
            if reserve_login(settings, state, event["ip"], now):
                messages.append(event)
                login_slots -= 1
        elif action == "ban" and settings["ban"]:
            messages.append(event)
        if action == "full":
            print("封禁列表已满，请核对策略", file=sys.stderr)
    return messages


def serve():
    revision = host.engine_revision()
    state = host.load_state()
    startup = initial_answers(host.load_config(), state, int(time.time()))
    journal = Journal(state)
    due, ban_queue = 0, []
    pending_logins = set()
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=4)
    pending, blocked_files = {}, {}
    check_at, started = 0, False
    local = set()
    generation = None
    try:
        while True:
            now = int(time.time())
            audit = now >= check_at
            if audit:
                local = host.local_addresses()
                check_at = now + 30
            answers = {name: pending.pop(name).result()
                       for name, task in list(pending.items()) if task.done()}
            if not started:
                answers.update(startup)
            with host.lock():
                cfg = host.load_config()
                if cfg["mode"] == "off":
                    return
                state = host.load_state()
                state["engine"] = revision
                before = dict(cfg["permanent"])
                for name in domains(cfg):
                    if (name not in pending and name not in answers and
                            state["dns"].get(name, {}).get("retry", 0) <= now):
                        pending[name] = pool.submit(host.resolve, name)
                batch = journal.poll(state)
                previous = bans(cfg, state)
                pending_logins = {job for job in pending_logins if not job.done()}
                messages = ingest(cfg, state, batch, now, local, answers, blocked_files,
                                  login_slots=1024 - len(pending_logins))
                if bans(cfg, state).keys() - previous.keys():
                    local = recheck_sources(cfg, state, messages, now)
                signature = (cfg["mode"], bans(cfg, state))
                if audit or generation != signature:
                    host.apply_table(cfg, state, now)
                    generation = signature
                if before != cfg["permanent"]:
                    host.save(host.CONFIG, cfg)
                host.save(host.STATE, state)
            if not started:
                ready()
                started = True
            for event in messages:
                if event["action"] == "login":
                    reserved = now if cfg["notify"]["dedup"] else None
                    pending_logins.add(pool.submit(deliver_login, event, reserved))
                elif len(ban_queue) < 1024:
                    ban_queue.append(event)
            if not cfg["notify"]["ban"]:
                ban_queue.clear()
            if ban_queue and now >= due:
                pool.submit(send, ban_queue.copy())
                ban_queue.clear()
                due = now + 30
            time.sleep(0.1 if batch else 1)
    finally:
        journal.close()
        pool.shutdown(wait=False, cancel_futures=True)
