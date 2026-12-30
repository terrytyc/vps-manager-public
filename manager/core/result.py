"""Pure maintenance report renderer. No access to log files or secrets."""
from dataclasses import dataclass
import sys

LABELS = {"os":"系统", "agh":"AdGuard Home", "cert":"证书", "bark":"Bark",
          "xray":"Xray", "geo":"Geo", "backup":"定时备份"}

@dataclass(frozen=True)
class Result:
    component: str
    status: str
    detail: str

def sections(events):
    failures, changes, versions, notes, stable, updated = [], [], [], [], set(), []
    packages = []
    for event in events:
        text=event.detail
        name=LABELS.get(event.component,event.component)
        match event.status:
            case "unchanged": stable.add(event.component)
            case "failed": failures.append(text)
            case "changed": changes.append(text)
            case "version": versions.append((name,text))
            case "packages": packages.extend(text.splitlines())
            case "updated": updated.append(name)
            case "restart": notes.append(("服务",text))
            case "note": notes.append(("",text))
            case _: raise ValueError("无效的维护记录")
    if failures:
        yield "【异常详情】"
        yield from failures
        yield ""
    if updated or versions or changes or stable or packages:
        yield "【更新详情】"
        yield from packages
        for name,detail in versions:
            yield f"{name}　{detail}"
        if updated:
            yield "已更新　"+"、".join(updated)
        for detail in changes:
            yield "变更　"+detail
        if stable:
            yield "无变化　"+"、".join(label for key,label in LABELS.items() if key in stable)
        yield ""
    yield "【执行情况】"
    for label,detail in notes:
        yield f"{label}　{detail}" if label else detail

def render():
    words = sys.stdin.buffer.read().decode().split("\0")
    if words.pop() or len(words)%3:
        raise ValueError("维护事件不完整")
    entries = (Result(*words[i:i+3]) for i in range(0,len(words),3))
    print("\n".join(sections(entries)))
