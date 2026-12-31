"""Stable contracts shared by previews, deployments and repairs."""
from dataclasses import dataclass
from enum import Enum

class Action(str, Enum):
    KEEP = "keep"
    START = "start"
    RELOAD = "reload"
    RESTART = "restart"

@dataclass(frozen=True)
class Resource:
    name: str
    label: str
    owner: str
    effect: Action = Action.KEEP

@dataclass(frozen=True)
class Request:
    operation: str
    xray_active: bool
    nginx_active: bool
    force: bool
    new_nginx: bool
    light: bool = False

@dataclass(frozen=True)
class Change:
    name: str
    before: str | None
    after: str

@dataclass(frozen=True)
class Plan:
    request: Request
    changes: tuple[Change, ...]
    xray: Action
    nginx: Action
    backup: tuple[str, ...]
    daemon_reload: bool
    revision: str

FILES = (
    Resource("config", "Xray 配置", "xray", Action.RESTART),
    Resource("settings.json", "管理参数", "xray"),
    Resource("unit", "服务单元", "xray", Action.RESTART),
    Resource("rotate", "日志轮转", "xray"),
    Resource("site.conf", "Xray站点", "nginx", Action.RELOAD),
    Resource("bark.conf", "Bark站点", "nginx", Action.RELOAD),
    Resource("nginx.conf", "Nginx主配置", "nginx", Action.RELOAD),
    Resource("nginx-limit.conf", "Nginx文件上限", "nginx"),
    Resource("nginx-rotate", "Nginx日志轮转", "nginx"),
)
