"""Login policy and scoring. Parsers yield only address and authentication result."""
from __future__ import annotations

import ipaddress
import json
import re
from pathlib import PurePosixPath

SOURCES = ("ssh", "agh", "nginx", "custom")
LABELS = {"ssh": "SSH", "agh": "AdGuard Home", "nginx": "Nginx",
          "custom": "自定义认证", "manual": "手动"}
MAX_KEYS = 4096


def defaults():
    rules = {}
    for name in SOURCES:
        rules[name] = dict(enabled=name in ("ssh", "agh"), limit=5, window=600,
                           duration=86400, consecutive=True, path="", uri="")
    rules["nginx"].update(path="/var/log/nginx/access.log", uri="/login")
    rules["custom"].update(path="/var/log/auth-events.jsonl")
    return dict(version=1, installed=False, mode="off", rules=rules, allow=[],
                permanent={}, notify=dict(login=False, ban=True, dedup=True, interval=1800))


def require(ok, reason="安全设置无效"):
    if not ok:
        raise ValueError(reason)


def seconds(text, permanent=False):
    if permanent and text in ("forever", "permanent", "0", "永久"):
        return 0
    match = re.fullmatch(r"([0-9]{1,9})([smhdw]?)", text)
    require(match, "时间格式示例 10m、24h、7d")
    value = int(match[1]) * {"": 1, "s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}[match[2]]
    require(0 < value <= 365 * 86400, "时间必须在 1 秒到 365 天内")
    return value


def address(text):
    require(isinstance(text, str) and "%" not in text, "IP 地址无效")
    addr = ipaddress.ip_address(text)
    return getattr(addr, "ipv4_mapped", None) or addr


def can_block(addr):
    return not (addr.is_loopback or addr.is_unspecified or addr.is_multicast or
                addr.is_link_local or str(addr) == "255.255.255.255")


def allow_network(text):
    """Use the same address family as address(), also for legacy mapped CIDRs."""
    network = ipaddress.ip_network(text, strict=True)
    mapped = getattr(network.network_address, "ipv4_mapped", None)
    # A saved /96 must not silently become a blanket IPv4 exemption.
    if mapped is not None and network.prefixlen > 96:
        return ipaddress.ip_network((mapped, network.prefixlen - 96))
    return network


def allow_value(text):
    require(isinstance(text, str))
    if "/" in text:
        net = allow_network(text)
        require(net.prefixlen > 0 and "%" not in text, "不允许全网白名单")
        # Keep the inert legacy /96 removable on Python versions using dotted tails.
        if net == ipaddress.ip_network("::ffff:0:0/96"):
            return "::ffff:0:0/96"
        return str(net)
    try:
        return str(address(text))
    except ValueError:
        value = text.lower().removesuffix(".")
        require(len(value) <= 253 and "." in value and
                all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part)
                    for part in value.split(".")) and
                re.fullmatch(r"[a-z][a-z0-9-]+", value.split(".")[-1]),
                "请输入 IP、CIDR 或完整域名")
        return value


def validate_entry(ip, entry):
    addr = address(ip)
    require(can_block(addr) and ip == str(addr), "受保护或无效的封禁地址")
    require(type(entry) is dict and set(entry) == {"at", "until", "source"})
    require(entry["source"] in LABELS and type(entry["at"]) is int and
            type(entry["until"]) is int and 0 < entry["at"] < 2**40 and
            (entry["until"] == 0 or entry["at"] < entry["until"] <= entry["at"] + 365*86400))


def validate(cfg):
    base = defaults()
    require(type(cfg) is dict and cfg.keys() == base.keys(), "安全设置字段不完整或版本不匹配")
    require(type(cfg["version"]) is int and cfg["version"] == 1 and type(cfg["installed"]) is bool)
    require(cfg["mode"] in ("enforce", "observe", "off") and (cfg["installed"] or cfg["mode"] == "off"))
    notify = cfg["notify"]
    require(type(notify) is dict and {"login", "ban"} <= notify.keys() <= base["notify"].keys())
    for key in ("dedup", "interval"):
        notify.setdefault(key, base["notify"][key])
    require(all(type(notify[key]) is bool for key in ("login", "ban", "dedup")))
    require(type(notify["interval"]) is int and 1 <= notify["interval"] <= 30 * 86400,
            "登录通知去重时长须为 1 秒至 30 天")
    require(type(cfg["allow"]) is list and len(cfg["allow"]) <= 256)
    normalized = {}
    for value in cfg["allow"]:
        item = allow_value(value)
        # Python 3.13 renders IPv4-mapped networks with a dotted tail. Accept
        # earlier hex spelling when the parsed network is genuinely mapped.
        if value != item:
            require("/" in value and
                    getattr(ipaddress.ip_network(value, strict=True).network_address,
                            "ipv4_mapped", None) is not None)
        normalized[item] = None
    require(len(set(cfg["allow"])) == len(cfg["allow"]))
    cfg["allow"] = list(normalized)
    require(type(cfg["permanent"]) is dict and len(cfg["permanent"]) <= MAX_KEYS)
    for ip, entry in cfg["permanent"].items():
        validate_entry(ip, entry)
        require(entry["until"] == 0)
    require(type(cfg["rules"]) is dict and cfg["rules"].keys() == base["rules"].keys())
    for name, rule in cfg["rules"].items():
        require(type(rule) is dict and rule.keys() == base["rules"][name].keys())
        require(type(rule["enabled"]) is bool and type(rule["consecutive"]) is bool)
        require(type(rule["limit"]) is int and 1 <= rule["limit"] <= 100, "失败次数须为 1 至 100")
        require(type(rule["window"]) is int and 1 <= rule["window"] <= 30 * 86400,
                "统计周期须为 1 秒至 30 天")
        require(type(rule["duration"]) is int and 0 <= rule["duration"] <= 365 * 86400)
        if name in ("nginx", "custom"):
            path = rule["path"]
            require(isinstance(path, str) and len(path) < 512 and
                    re.fullmatch(r"/var/log/[A-Za-z0-9_./-]+", path) and
                    str(PurePosixPath(path)) == path and ".." not in PurePosixPath(path).parts,
                    "日志只能使用 /var/log 下的完整文件路径")
        else:
            require(rule["path"] == "")
        if name == "nginx":
            require(re.fullmatch(r"/[A-Za-z0-9_./~-]{1,250}", rule["uri"]),
                    "须指定专用登录路径，如 /login")
        else:
            require(rule["uri"] == "")
    return cfg


PROFILE_FIELDS = ("installed", "mode", "rules", "allow", "notify")


def profile_config(data):
    """Merge selected preferences with fresh defaults, never import bans or runtime state."""
    require(type(data) is dict and data.keys() <= set(PROFILE_FIELDS))
    cfg = defaults()
    installed = data.get("installed", True)
    cfg.update(installed=installed, mode=data.get("mode", "observe" if installed else "off"),
               allow=data.get("allow", []))
    rules, notify = data.get("rules", {}), data.get("notify", {})
    require(type(rules) is dict and type(notify) is dict)
    for name, values in rules.items():
        require(name in cfg["rules"] and type(values) is dict)
        cfg["rules"][name].update(values)
    cfg["notify"].update(notify)
    validate(cfg)
    # A previously accepted mapped /96 is only supported for removal on its original host.
    require("::ffff:0:0/96" not in cfg["allow"])
    return cfg


def change_setting(cfg, section, key, value):
    if section == "notify":
        rules = cfg["notify"]
    else:
        require(section in SOURCES, "未知监控服务")
        rules = cfg["rules"][section]
    require(key in rules, "未知安全设置")
    if type(rules[key]) is bool:
        require(value in ("on", "off"), "开关请使用 on 或 off")
        value = value == "on"
    elif key in ("duration", "window", "interval"):
        value = seconds(value, permanent=key == "duration")
    elif key == "limit":
        require(re.fullmatch(r"[0-9]{1,3}", value), "失败次数无效")
        value = int(value)
    rules[key] = value
    validate(cfg)


def networks(cfg, state, now, local=()):
    allowed = set(local)
    allowed.update(ip for ip, end in state.get("protected", {}).items() if end > now)
    failed = []
    for item in cfg["allow"]:
        try:
            ipaddress.ip_network(item)
        except ValueError:
            cached = state.get("dns", {}).get(item, {})
            live = bool(cached.get("ips")) and now < cached.get("expires", 0)
            if not live or not cached.get("ok"):
                failed.append(item)
            if live:
                allowed.update(cached.get("ips", []))
        else:
            allowed.add(item)
    return [allow_network(value) for value in sorted(allowed)], failed


def protected(value, nets):
    addr = address(value)
    return not can_block(addr) or any(addr in net for net in nets)


def expunge(cfg, state, ip):
    cfg["permanent"].pop(ip, None)
    state["temporary"].pop(ip, None)
    for name in SOURCES:
        state["failures"].pop(name + "/" + ip, None)


def bans(cfg, state):
    return {**state["temporary"], **cfg["permanent"]}


def prune(cfg, state, now, nets, *, log_release=True):
    for ip, ban in bans(cfg, state).items():
        expired = ban["until"] and ban["until"] <= now
        if expired or protected(ip, nets):
            expunge(cfg, state, ip)
            # Include dynamic address changes. Removing a whitelist entry must
            # never silently re-apply a ban which has already been lifted.
            if not expired and log_release:
                record(state, ban["source"], ip, "protected", now)
    for key, series in list(state["failures"].items()):
        name, ip = key.split("/", 1)
        rule = cfg["rules"][name]
        if not rule["enabled"] or not series or series[-1] < now - rule["window"] or protected(ip, nets):
            del state["failures"][key]
    state["protected"] = {ip: until for ip, until in state["protected"].items() if until > now}


def record(state, source, ip, action, now, until=0):
    event = dict(at=now, source=source, ip=ip, action=action, until=until)
    state["events"].append(event)
    del state["events"][:-100]
    return event


def block(cfg, state, ip, name, at, duration):
    target = state["temporary"] if duration else cfg["permanent"]
    if len(target) >= MAX_KEYS and ip not in target:
        return record(state, name, ip, "full", at)
    expunge(cfg, state, ip)
    until = at + duration if duration else 0
    target[ip] = dict(at=at, source=name, until=until)
    return record(state, name, ip, "ban", at, until)


def score(cfg, state, source, raw_ip, success, at, nets, *, now=None):
    rule = cfg["rules"][source]
    if cfg["mode"] == "off" or not rule["enabled"]:
        return None
    try:
        ip = str(address(raw_ip))
    except ValueError:
        return None
    key = source + "/" + ip
    counts = state["failures"]
    if success:
        if rule["consecutive"]:
            counts.pop(key, None)
        return record(state, source, ip, "login", at)
    if protected(ip, nets) or ip in cfg["permanent"] or ip in state["temporary"]:
        counts.pop(key, None)
        return None
    series = [t for t in counts.pop(key, []) if at - rule["window"] <= t <= at] + [at]
    if len(series) < rule["limit"]:
        if len(counts) >= MAX_KEYS:
            del counts[min(counts, key=lambda k: counts[k][-1])]
        counts[key] = series
        return None
    if cfg["mode"] == "observe":
        return record(state, source, ip, "observe", at)
    if now is not None and rule["duration"] and at + rule["duration"] <= now:
        # The threshold was crossed in the past, but the ban has already expired.
        return None
    return block(cfg, state, ip, source, at, rule["duration"])
