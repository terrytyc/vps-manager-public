"""Administration of the single-host login monitor."""
from __future__ import annotations

import copy
import hashlib
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import time
from contextlib import redirect_stderr

from . import host
from .events import log_file
from .monitor import domains, initial_answers, refresh, serve, wall_time
from .rules import (LABELS, PROFILE_FIELDS, address, allow_value, bans, block, change_setting, defaults,
                    expunge, networks, profile_config, protected, prune, record, require, seconds,
                    validate)

USAGE = """用法  --guard 命令
  status [--json] | check | install | observe | enable | off | uninstall | sync
  allow add|remove IP、CIDR 或域名
  ban IP 24h|forever | unban IP | unban-all
  set ssh|agh|nginx|custom enabled|window|limit|duration|consecutive 值
  set nginx path|uri 值 | set custom path 路径 | set notify login|ban on|off
  set notify dedup on|off | set notify interval 30m
  validate 策略文件 | preview 变更命令
  off 停用并解除本模块的拦截，保留策略。unban-all 清空全部受管封禁。
"""


def check_logs(cfg, *, restoring=False):
    if cfg["mode"] == "off":
        return
    for key in ("nginx", "custom"):
        rule = cfg["rules"][key]
        if rule["enabled"]:
            try:
                with log_file(rule["path"]):
                    pass
            except FileNotFoundError:
                # On a clean host only Nginx's standard access log may be
                # created by package installation. Always recheck at sync.
                if not (restoring and key == "nginx" and not shutil.which("nginx") and
                        rule["path"] == defaults()["rules"]["nginx"]["path"]):
                    raise


def status():
    now = int(time.time())
    cfg = host.load_config()
    state = host.load_state()
    local = host.local_addresses()
    nets, unresolved = networks(cfg, state, now, local)
    prune(cfg, state, now, nets)
    installed = host.unit_managed()
    table = host.nft_table() if installed or cfg["installed"] else False
    return dict(config=cfg, installed=installed, running=installed and host.service_active(),
                table=table, bans=bans(cfg, state), events=state["events"],
                protected=sorted({*local, *state["protected"]}), unresolved=unresolved)


def health(info):
    cfg = info["config"]
    require(cfg["installed"] == info["installed"], "配置与服务单元状态不一致")
    if cfg["installed"]:
        require(host.UNIT.read_text() == host.UNIT_TEXT, "安全防护服务单元有差异")
        require(host.enabled() == (cfg["mode"] != "off"), "开机启动状态不一致")
        if info["running"]:
            require(host.load_state().get("engine") == host.engine_revision(),
                    "运行中的安全防护版本与脚本不一致，请执行 --guard sync")
    require(info["running"] == (cfg["mode"] != "off"), "防护服务运行状态异常")
    require(info["table"] == (cfg["mode"] == "enforce"), "防护表状态异常")
    if info["table"]:
        require(host.matches(host.table_rows(), info["bans"], int(time.time())),
                "防护表中的实际封禁与预期策略不一致")
    check_logs(cfg)
    if info["unresolved"]:
        print("暂未解析白名单域名  " + "、".join(info["unresolved"]))
    if cfg["rules"]["agh"]["enabled"] and cfg["rules"]["agh"]["limit"] > 5:
        print("请核对 ADG 自身的登录限制，默认 5 次可能先触发内部锁定。")
    print("安全防护配置核对通过")


def show(info):
    cfg = info["config"]
    modes = {"enforce": "自动封禁", "observe": "仅监控", "off": "关闭"}
    labels = {"ban": "封禁", "login": "登录成功", "observe": "达到阈值，未封禁",
              "unban": "解除封禁", "protected": "白名单或管理保护已解除封禁",
              "full": "容量已满，未封禁"}
    running = "运行中" if info["running"] else ("已停止" if info["installed"] else "未安装")
    print(f'  防护状态  {running}  {modes[cfg["mode"]]}')
    print("  入站拦截  " + ("生效" if info["table"] else "未启用"))
    print(f'  封禁记录  {len(info["bans"])} 个')
    if info["unresolved"]:
        print("  待解析    " + "、".join(info["unresolved"]))
    print("\n  最近事件（北京时间）")
    if not info["events"]:
        print("  暂无记录")
    for event in reversed(info["events"][-20:]):
        print("  " + wall_time(event["at"]), LABELS[event["source"]],
              event["ip"], labels[event["action"]], sep="  ")


def stage(args, cfg, state, local, now, answers, *, cutover_us=None):
    previous = copy.deepcopy(cfg)
    old_bans = bans(cfg, state)
    refresh(cfg, state, now, answers)
    nets, _ = networks(cfg, state, now, local)
    prune(cfg, state, now, nets)
    command, *rest = args
    if command == "set" and len(rest) == 3:
        change_setting(cfg, *rest)
        if cfg != previous and rest[0] in cfg["rules"]:
            key = rest[0]
            if rest[1] in ("path", "enabled"):
                state["files"].pop(key, None)
            if rest[1] != "duration":
                state["failures"] = {k: v for k, v in state["failures"].items()
                                     if not k.startswith(key + "/")}
        elif cfg != previous and rest[0] == "notify" and rest[1] in ("dedup", "login"):
            state["login_notices"] = {}
    elif command == "allow" and len(rest) == 2:
        item = allow_value(rest[1])
        if rest[0] == "add":
            require(item != "::ffff:0:0/96", "不允许全网白名单")
            if item not in cfg["allow"]:
                cfg["allow"].append(item)
        elif rest[0] == "remove":
            if item in cfg["allow"]:
                cfg["allow"].remove(item)
        else:
            raise ValueError(USAGE)
        refresh(cfg, state, now, answers)
        nets, _ = networks(cfg, state, now, local)
        prune(cfg, state, now, nets)
    elif command == "ban" and len(rest) == 2:
        require(cfg["mode"] == "enforce", "请先启用自动封禁")
        ip = str(address(rest[0]))
        duration = seconds(rest[1], True)
        require(not protected(ip, nets), "白名单、本机或管理地址不允许封禁")
        if ip not in cfg["permanent"] or duration:
            event = block(cfg, state, ip, "manual", now, duration)
            require(event["action"] != "full", "封禁列表已满")
    elif command == "unban" and len(rest) == 1:
        ip = str(address(rest[0]))
        expunge(cfg, state, ip)
        if ip in old_bans:
            record(state, "manual", ip, "unban", now)
    elif args == ["unban-all"]:
        # Release only active bans, preserving unrelated in-progress failure counts.
        for ip in bans(cfg, state):
            expunge(cfg, state, ip)
            record(state, "manual", ip, "unban", now)
    elif args == ["sync"]:
        pass
    elif args == ["install"]:
        cfg["installed"] = True
    elif args in (["observe"], ["enable"]):
        cfg.update(installed=True, mode="observe" if command == "observe" else "enforce")
    elif args in (["off"], ["uninstall"]):
        cfg["mode"] = "off"
        if command == "uninstall":
            cfg["installed"] = False
    else:
        raise ValueError(USAGE)
    profile = hashlib.sha256(json.dumps([cfg["mode"], cfg["rules"]], sort_keys=True).encode()).hexdigest()
    switching = (cfg["mode"] != previous["mode"] or
                 (command == "sync" and state.get("mode", cfg["mode"]) != cfg["mode"]))
    if switching:
        state.update(failures={}, files={})
        # Do not rewind the journal or replay the beginning of the current second.
        boundary = cutover_us if cutover_us is not None else now * 1000000
        if boundary > state["last_us"]:
            state.update(last_us=boundary, seen=[])
    elif command == "sync" and state.get("profile", profile) != profile:
        state["failures"] = {}
    state["mode"] = cfg["mode"]
    state["profile"] = profile
    validate(cfg)
    if command not in ("off", "uninstall", "unban", "unban-all", "allow") and cfg["mode"] != "off":
        check_logs(cfg)
    return cfg != previous or bans(cfg, state) != old_bans


def install_deps():
    missing = [package for binary, package in (("nft", "nftables"), ("ip", "iproute2"))
               if not shutil.which(binary)]
    if missing:
        env = {**os.environ, "DEBIAN_FRONTEND": "noninteractive", "NEEDRESTART_MODE": "l"}
        print("正在安装安全防护依赖，请稍候。", flush=True)
        for args in (["update"], ["install", "-y", "--no-remove", "--no-install-recommends", *missing]):
            subprocess.run(["apt-get", *args], env=env, check=True, stdin=subprocess.DEVNULL)


def manage_unit(cfg):
    action = "enable" if cfg["mode"] != "off" else "disable"
    existed = host.unit_managed()
    if cfg["installed"]:
        host.atomic(host.UNIT, host.UNIT_TEXT, 0o644)
        host.run("systemctl", "daemon-reload")
    if cfg["installed"] or existed:
        host.run("systemctl", action, host.SERVICE)
        if action == "enable":
            require(host.enabled(), "未能设置安全防护开机启动")
        host.run("systemctl", "restart" if action == "enable" else "stop", host.SERVICE, timeout=55)
    if action == "disable":
        host.apply_table(cfg, host.new_state(), int(time.time()))
    if existed and not cfg["installed"]:
        host.UNIT.unlink()
        host.run("systemctl", "daemon-reload")


def emergency_stop():
    # No configuration or state file needs to be readable to unblock traffic.
    if host.unit_managed():
        host.run("systemctl", "disable", "--now", host.SERVICE)
    host.apply_table(defaults(), host.new_state(), int(time.time()))


def unit_in_sync(cfg, state, unit):
    if unit != cfg["installed"]:
        return False
    if not unit:
        return True
    running = cfg["mode"] != "off"
    return (host.UNIT.read_text() == host.UNIT_TEXT and
            host.enabled() == running and host.service_active() == running and
            (not running or state.get("engine") == host.engine_revision()))


def require_new_guard():
    require(not host.unit_managed() and not host.safe_file(host.STATE),
            "已有安全防护文件，请核对现有策略")
    # Only a full uninstall leaves both a retained-data record and an inactive policy.
    # Recheck under the guard lock before replacing it.
    if host.safe_file(host.CONFIG):
        require(host.safe_file(host.CONFIG.with_name("uninstalled.json")) and
                not host.load_config()["installed"], "已有安全防护策略，未覆盖")


def change(args, preview, *, initial=None):
    require(args, USAGE)
    command = args[0]
    unit = host.unit_managed()
    if initial is not None:
        require(args == ["sync"] and not preview)
        require_new_guard()
        cfg = initial
    else:
        if args == ["sync"] and not host.CONFIG.exists() and not host.CONFIG.is_symlink():
            return False
        if not preview and args == ["off"]:
            emergency_stop()
        cfg = host.load_config()
    lifecycle = command in ("sync", "observe", "enable", "install", "off", "uninstall")
    if not preview and lifecycle and len(args) == 1 and (
            command in ("observe", "enable", "install") or (command == "sync" and cfg["installed"])):
        install_deps()
    local = host.local_addresses()
    answers = {}
    if initial is not None:
        if cfg["mode"] != "off":
            answers = initial_answers(cfg, host.new_state(), int(time.time()))
    elif not preview and command in ("sync", "enable", "observe", "install", "ban"):
        answers = initial_answers(cfg, host.load_state(), int(time.time()))
    if len(args) == 3 and args[:2] == ["allow", "add"]:
        test = dict(cfg, allow=[allow_value(args[2])])
        for name in domains(test):
            answers[name] = host.resolve(name)
            if not answers[name]:
                print("白名单域名暂时无法解析，将在监控期间重试。", file=sys.stderr)
    if preview:
        state = host.load_state()
        old = bans(cfg, state)
        changed = stage(args, cfg, state, local, int(time.time()), answers)
        if args[:2] == ["allow", "add"] and changed:
            released = old.keys() - bans(cfg, state).keys()
            if released:
                permanent = sum(not old[ip]["until"] for ip in released)
                print(f"将解除封禁  临时 {len(released) - permanent} 个  永久 {permanent} 个，"
                      "移出白名单后不会自动恢复。", file=sys.stderr)
        return changed or (lifecycle and not unit_in_sync(cfg, state, unit))
    with host.lock():
        cutover_us = time.time_ns() // 1000
        now = cutover_us // 1000000
        if initial is not None:
            require_new_guard()
            if not cfg["installed"]:
                host.save(host.CONFIG, cfg)
                return True
            # Start at the actual cutover even when importing enforcement directly.
            state = dict(host.new_state(), mode="off")
        else:
            cfg = host.load_config()
            state = host.load_state()
        if source := host.management_ip():
            state["protected"][source] = now + 3600
        changed = stage(args, cfg, state, local, now, answers, cutover_us=cutover_us)
        if command == "sync" and unit_in_sync(cfg, state, unit):
            host.apply_table(cfg, state, now)
            lifecycle = False
        elif not lifecycle and cfg["mode"] == "enforce":
            require(unit, "安全服务未安装，请先执行 sync")
            host.apply_table(cfg, state, now)
        host.save(host.CONFIG, cfg)
        host.save(host.STATE, state)
    if lifecycle:
        manage_unit(cfg)
        if command == "uninstall":
            with host.lock():
                host.STATE.unlink(missing_ok=True)
    if command == "set" and args[1] == "agh" and cfg["rules"]["agh"]["limit"] > 5:
        print("请核对 ADG 自身的登录限制，默认 5 次可能先触发内部锁定。")
    return changed


def profile(argv):
    """Internal deployment hook. Sensitive settings travel only on private file descriptors."""
    def unique(pairs):
        value = dict(pairs)
        require(len(value) == len(pairs))
        return value

    try:
        if argv == ["export"]:
            info = os.fstat(sys.stdin.fileno())
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and
                    info.st_nlink == 1 and not info.st_mode & 0o077)
            cfg = validate(json.load(sys.stdin, object_pairs_hook=unique))
            data = {key: cfg[key] for key in PROFILE_FIELDS}
            profile_config(data)
            print(json.dumps(data, separators=(",", ":")))
            return 0
        require(argv in (["label"], ["preflight", "full"], ["preflight", "light"], ["setup"]))
        cfg = profile_config(json.load(sys.stdin, object_pairs_hook=unique))
        if argv == ["label"]:
            labels = {"off": "关闭", "observe": "仅观察", "enforce": "主动拦截"}
            print(labels[cfg["mode"]] if cfg["installed"] else "未安装")
        elif argv[0] == "preflight":
            # Only a full installation can create Nginx's default access log.
            check_logs(cfg, restoring=argv[1] == "full")
        else:
            require(os.geteuid() == 0)
            check_logs(cfg)
            # The normal DNS warning names the affected allowlist entry.
            # guard_health reports a redacted warning after the service starts.
            with redirect_stderr(io.StringIO()):
                change(["sync"], False, initial=cfg)
        return 0
    except (ValueError, TypeError, KeyError, RuntimeError, OSError, subprocess.SubprocessError):
        print("无法处理安全防护配置，请核对策略、日志路径及服务状态。", file=sys.stderr)
        return 1


def main(argv):
    args = list(argv)
    try:
        if not args or args in (["help"], ["-h"], ["--help"]):
            print(USAGE)
            return 0
        require(os.geteuid() == 0, "请使用 root 运行")
        if args == ["run"]:
            require(os.environ.get("INVOCATION_ID"), "后台监控请使用 systemd 启动")
            serve()
        elif args in (["status"], ["status", "--json"]):
            info = status()
            if args[-1] == "--json":
                print(json.dumps(info, ensure_ascii=False))
            else:
                show(info)
        elif args == ["check"]:
            health(status())
        elif len(args) == 2 and args[0] == "validate":
            with open(args[1], encoding="utf-8") as file:
                policy = validate(json.load(file))
            check_logs(policy, restoring=True)
            ips = host.local_addresses()
            require(not ips.intersection(policy["permanent"]),
                    "恢复策略包含被封禁的管理地址或本机地址，请先调整策略")
        elif args[0] == "preview":
            print("change" if change(args[1:], True) else "same")
        else:
            changed = change(args, False)
            print("安全防护已应用" if changed else "安全防护已核对")
    except (ValueError, TypeError, KeyError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
        print(f"安全防护操作失败  {exc}", file=sys.stderr)
        return 1
    return 0
