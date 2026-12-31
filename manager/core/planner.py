"""One comparison produces the file labels, backup scope and service actions."""
import hashlib
from pathlib import Path

# The order matches the live paths passed by build_plan.
FILES = {
    "config": ("Xray 配置", "xray", "restart"),
    "settings.json": ("管理参数", "xray", None),
    "unit": ("服务单元", "xray", "restart"),
    "rotate": ("日志轮转", "xray", None),
    "site.conf": ("Xray站点", "nginx", "reload"),
    "bark.conf": ("Bark站点", "nginx", "reload"),
    "nginx.conf": ("Nginx主配置", "nginx", "reload"),
    "nginx-limit.conf": ("Nginx文件上限", "nginx", None),
    "nginx-rotate": ("Nginx日志轮转", "nginx", None),
}


def fingerprint(path):
    if path.is_symlink():
        raise ValueError("受管文件为符号链接，请先核对路径")
    if not path.exists():
        return None
    if path.is_file():
        with path.open("rb") as f:
            return hashlib.file_digest(f, 'sha256').digest()
    if path.is_dir():
        return {p.name: fingerprint(p) for p in path.iterdir()}
    raise ValueError("受管文件类型异常")


def plan(stage, live, *, xray_active, nginx_active, force=False, new_nginx=False, light=False):
    changes, effects, owners = {}, {}, set()
    for name, (label, owner, effect) in FILES.items():
        after = fingerprint(stage / name)
        if light and owner == "nginx":
            if after is not None:
                raise ValueError("轻量模式不能发布网站或 Nginx 配置")
            continue
        if after is None:
            if name in ("config", "settings.json", "site.conf"):
                raise ValueError("候选配置不完整")
            continue
        if after != fingerprint(live[name]):
            changes[name] = label
            owners.add(owner)
            if effect:
                effects[owner] = effect
    if force:
        effects.update(xray="restart", nginx="reload")
    if new_nginx and "nginx-limit.conf" in changes:
        effects["nginx"] = "restart"

    def action(name, active):
        return effects.get(name, "keep") if active else "start"

    changes["@xray"] = action("xray", xray_active)
    changes["@nginx"] = "keep" if light else action("nginx", nginx_active)
    changes["@daemon"] = int("unit" in changes or "nginx-limit.conf" in changes)
    changes["@backup"] = " ".join(sorted(owners))
    return changes


def dispatch(argv):
    stage, xr, ng, force, new_ng, *paths = argv
    targets = dict(zip(FILES, map(Path, paths), strict=True))
    rows = plan(Path(stage), targets, xray_active=xr == "1", nginx_active=ng == "1",
                light=ng == "-", force=force == "1", new_nginx=new_ng == "1")
    for key, value in rows.items():
        print(key, value, sep="\t")
