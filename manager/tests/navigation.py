#!/usr/bin/env python3
"""Read-only black-box smoke test for a fully installed Debian 13 lab.

Send exactly one choice only after seeing the intended page and return option.
Do not request exports, send notifications, accept confirmations, or log screens.
"""
import hashlib
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import time

# The documented -I invocation omits the script directory from sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_lock import ManagerBusy, check_result, wait_idle

PANEL = Path(sys.argv[1] if len(sys.argv) > 1 else "/root/config_xray.sh").resolve(strict=True)
END = re.compile(r"(?m)^ +0 +(?:返回|取消|退出|放弃)[^\n]*\n")
ERROR = re.compile("无效选项|syntax error|vless://")
MAIN = "7  安全防护"
SERVICES = ["xray", "nginx", "AdGuardHome", "bark-server", "cron", "vps-guard"]


def baseline(root=Path("/")):
    result = {}
    for pattern in ("etc/xray/manager/*.json", "etc/xray/config/*.json", "etc/nginx/conf.d/*.conf",
                    "etc/nginx/nginx.conf", "etc/nginx/cert/fullchain.crt", "etc/ufw/user*.rules",
                    "etc/AdGuardHome/AdGuardHome.yaml", "var/spool/cron/crontabs/root",
                    "root/bak/components/*/manifest.json", "etc/sysctl.d/*xray*.conf"):
        for f in root.glob(pattern):
            # Concurrent diagnostics and cold menus legitimately refresh this cache.
            if f == root / "etc/xray/manager/overview.json":
                continue
            result[str(f)] = (f.stat().st_mtime_ns, hashlib.sha256(f.read_bytes()).digest())
    result["service-state"] = subprocess.check_output(
        ["systemctl", "show", "-p", "Id,MainPID,ActiveState,NRestarts", *SERVICES],
        stderr=subprocess.DEVNULL)
    return result


class Panel:
    def __init__(self):
        self.proc = subprocess.Popen(
            ["/bin/bash", str(PANEL)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, start_new_session=True, bufsize=0,
            env=dict(os.environ, NO_COLOR="1", TERM="dumb", COLUMNS="96", LINES="40"))
        self.steps = 0
        self.buffer = b""
        self.where = "main"

    def expect(self, marker, key=None, extra=""):
        # Only replay a read-only result after the original menu has returned.
        # Never resend an input into an editor or confirmation prompt.
        try:
            return self._expect(marker, key, extra)
        except ManagerBusy:
            if self.where not in ("1/5", "2/4", "4/1/2") or not extra:
                raise
            wait_idle()
            return self._expect(marker, key, extra)

    def _expect(self, marker, key, extra):
        if key is not None:
            self.proc.stdin.write((str(key) + "\n").encode())
            self.steps += 1
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            s = self.buffer.decode("utf-8", errors="ignore")
            if ERROR.search(s):
                raise RuntimeError(f"operation error on {self.where}")
            end = END.search(s)
            if end:
                page = s[:end.end()]
                self.buffer = self.buffer[len(page.encode()):]
                if marker not in page:
                    raise RuntimeError(f"unexpected menu on {self.where}")
                check_result(page, self.where)
                if extra not in page:
                    raise RuntimeError(f"unexpected screen on {self.where}, expected {marker} {extra}")
                return page
            if not select.select([self.proc.stdout], [], [], 0.5)[0]:
                continue
            part = os.read(self.proc.stdout.fileno(), 65536)
            if not part:
                raise RuntimeError(f"premature exit on {self.where}")
            self.buffer += part
            if len(self.buffer) > 2_000_000:
                raise RuntimeError(f"unexpected output size on {self.where}")
        raise RuntimeError(f"no return option on {self.where}")

    def walk(self, routes, marker=MAIN, path=""):
        for entry in routes:
            key, label, *sub = entry
            self.where = path + str(key)
            if sub:
                self.expect(label, key)
                self.walk(sub[0], label, self.where + "/")
                self.where = path + str(key) + "/back"
                self.expect(marker, 0)
            else:
                self.expect(marker, key, label)
            if not path:
                print("PASS menu", key, label, flush=True)

    def shutdown(self):
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGTERM)
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(self.proc.pid, signal.SIGKILL)
                self.proc.wait()


def main():
    # A complete deployment is required. Do not bootstrap any dependency here.
    if not Path("/etc/xray/manager/settings.json").is_file():
        raise RuntimeError("install lab first")
    wait_idle()
    before = baseline()
    backups = any(Path("/root/bak/components").glob("????????-??????.????????"))
    guard = subprocess.run(["/bin/bash", str(PANEL), "--guard", "status", "--json"],
                           capture_output=True, timeout=30, check=True)
    import json
    status = json.loads(guard.stdout)
    if not status["installed"]:
        raise RuntimeError("install guard in lab first")
    # Submenus have three fields. Result pages return to their current menu.
    routes = [
        (1, "组件状态与路径", [
            (1, "一键部署整机应用", [
                (2, "放弃本页编辑", [(5, "安装参数 · Xray DNS 分流", [])]),
                (3, "组件清单", [(6, "覆盖所有可选组件", []),
                                  (7, "读取配置文件", []),
                                  (8, "启用并同步 UFW", [])])]),
            (2, "配置目录"),
            (3, "全部卸载受管组件", [(1, "Xray 服务和程序", []), (2, "关闭定时通知（保留共用令牌）", [])]),
            (5, "配置预览")]),
        (2, "查看服务端配置", [
            (1, "入口与端口"), (2, "全部二维码", []),
            (3, "DNS 分流与出站策略", [
                (1, "REALITY + Vision", []), (2, "REALITY + XHTTP", []),
                (3, "TLS + XHTTP", []), (4, "REALITY 密钥对", []),
                (5, "添加通用 DNS", [(8, "批量编辑")])]),
            (4, "运行配置与保存参数一致")]),
        (3, "DNS 参数设置", [
            (1, "运行与配置摘要"), (4, "查看登录账号", []),
            (5, "停止 AdGuard Home", []), (6, "Bootstrap DNS", []),
            (7, "添加并启用 HTTPS 订阅", [])]),
        (4, "查看或修改域名", [
            (1, "替换站点首页", [(1, "开机启动"), (2, "配置校验通过")]),
            (3, "证书主体"), (4, "重试证书部署回调", []),
            (5, "后端状态（只读）", [(1, "反向代理配置"), (3, "后端状态")])]),
        # Only check the entry here. The updater contacts GitHub and asks for confirmation.
        (5, "更新管理脚本", [
            (2, "Xray 和 Geo 合并更新", []),
            (3, "设置统一维护时间", [(1, "维护计划与执行情况")]),
            (4, "一键自动调优", [(2, "当前值与建议值"), (6, "选择档位", [])]),
            (5, "核对端口", [(1, "查看 UFW")]),
            (6, "检查日志轮转", []), (7, "恢复默认令牌", [])]),
        (6, "创建备份", [
            (1, "添加备注", []),
            (2, "按恢复点恢复", [(1, "备份与恢复 › 恢复备份", []),
                              (2, "更换恢复点", [])] if backups else []),
            (3, "列出备份", [(1, "备份列表")]),
            (4, "自动备份保留数量", [(6, "定时备份范围", [])])]),
        (7, "安全通知", [
            (1, "防护状态与事件"),
            (2, "自定义", [(1, "SSH 服务日志", []), (2, "内置保护", []),
                           (3, "登录路径", []), (4, "JSON 行日志", [])]),
            ((3, "选择地址解除", []) if status["bans"] else (3, "暂无封禁记录")),
            (4, "移除白名单项", []),
            (6, "卸载防护服务", []), (7, "登录成功通知", []),
            (8, "安全防护配置核对通过")])]
    panel = Panel()
    try:
        panel.expect(MAIN)
        panel.walk(routes)
        panel.proc.stdin.write(b"0\n")
        panel.proc.stdin.close()
        if panel.proc.wait(timeout=30):
            raise RuntimeError("panel returned nonzero status")
    finally:
        panel.shutdown()
    after = baseline()
    changed = sorted(k for k in set(before) | set(after) if before.get(k) != after.get(k))
    if changed:
        raise RuntimeError("unexpected side effects: " + ", ".join(changed))
    print("PASS", panel.steps + 1, "menu inputs, exit, service state and managed files unchanged")


if __name__ == "__main__":
    main()
