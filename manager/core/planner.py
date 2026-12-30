"""Compare one set of candidates. Plans contain no plaintext settings."""
import hashlib
import json
import os
from dataclasses import asdict
from pathlib import Path
from .models import Action, Change, FILES, Plan, Request

def fingerprint(path: Path):
    if path.is_symlink():
        raise ValueError("受管文件为符号链接，请先核对路径")
    if not path.exists():
        return None
    if path.is_file():
        with path.open("rb") as f:
            return hashlib.file_digest(f, 'sha256').hexdigest()
    if not path.is_dir():
        raise ValueError("受管文件类型异常")
    entries = [(item.name, fingerprint(item)) for item in sorted(path.iterdir())]
    return hashlib.sha256(json.dumps(entries).encode()).hexdigest()

def plan(req: Request, stage: Path, live: dict[str, Path]) -> Plan:
    changes, effects, owners, snapshot = [], {}, set(), []
    for spec in FILES:
        candidate = stage / spec.name
        if req.light and spec.owner == "nginx":
            if os.path.lexists(candidate):
                raise ValueError("轻量模式不能发布网站或 Nginx 配置")
            continue
        target = live[spec.name]
        if not os.path.lexists(candidate):
            if spec.name in ("config", "settings.json", "site.conf"):
                raise ValueError("候选配置不完整")
            continue
        before, after = fingerprint(target), fingerprint(candidate)
        snapshot.append((str(target), before, after))
        if before == after:
            continue
        changes.append(Change(spec.name, before, after))
        owners.add(spec.owner)
        if spec.effect != Action.KEEP:
            effects[spec.owner] = spec.effect
    dirty = {c.name for c in changes}
    if req.force:
        effects.update(xray=Action.RESTART, nginx=Action.RELOAD)
    if req.new_nginx and "nginx-limit.conf" in dirty:
        effects["nginx"] = Action.RESTART
    def service(name, active):
        return effects.get(name, Action.KEEP) if active else Action.START
    return Plan(req, tuple(changes), service("xray",req.xray_active),
                Action.KEEP if req.light else service("nginx",req.nginx_active), tuple(sorted(owners)),
                bool(dirty & {"nginx-limit.conf","unit"}),
                hashlib.sha256(json.dumps(snapshot).encode()).hexdigest())

def dispatch(argv):
    op, stage, mode, active_x, active_ng, force, new_ng, *paths = argv
    if op not in {"preview", "commit"}:
        raise ValueError("变更计划操作无效")
    if any(v not in ("0", "1") for v in (active_x, active_ng, force, new_ng)):
        raise ValueError("服务状态无效")
    light = paths[:1] == ["--light"]
    if light:
        paths = paths[1:]
    request = Request(mode, *(x == "1" for x in (active_x, active_ng, force, new_ng)), light=light)
    current = plan(request, Path(stage), dict(zip((r.name for r in FILES), map(Path,paths), strict=True)))
    stamp = Path(stage) / ".plan.json"
    if stamp.is_symlink() or (stamp.exists() and not stamp.is_file()):
        raise ValueError("变更计划文件类型异常")
    data = json.dumps(asdict(current), sort_keys=True, separators=(',', ':'))
    if op == "commit" and stamp.exists():
        if stamp.read_text() != data:
            raise ValueError("预览后配置或服务状态变化，请重新预览")
    elif op == "preview":
        with stamp.open("w") as f:
            f.write(data)
    labels = {r.name:r.label for r in FILES}
    for item in current.changes:
        print(item.name,labels[item.name],sep="\t")
    print("@xray",current.xray.value,sep="\t")
    print("@nginx",current.nginx.value,sep="\t")
    print("@daemon",int(current.daemon_reload),sep="\t")
    print("@backup"," ".join(current.backup),sep="\t")
