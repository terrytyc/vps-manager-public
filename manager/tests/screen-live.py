"""Read-only PTY check for an installed Debian 13 server. Never store screen contents."""
import fcntl
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import sys
import termios
import time

# The documented -I invocation omits the script directory from sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_lock import ManagerBusy, check_result, wait_idle, LOCK

CLEAR = b"\x1b[H\x1b[2J"
MAIN = "主菜单"
ESC = b"\x1b"


def validate_frame(frame, steps, words, forbid):
    check_result(frame, f"step {steps}")
    if not all(w in frame for w in words) or (forbid and forbid in frame):
        raise RuntimeError(f"unexpected frame at step {steps}, expected {words}")


def check_nginx(page):
    try:
        page(b"\x1b[B\r", "配置校验通过", result=True)
    except ManagerBusy:
        # The menu remembers the last cursor position. Select 2 explicitly
        # on retry so a second down-arrow can never select reload.
        page(b" ", "替换站点首页", forbid="配置校验通过")
        wait_idle()
        page(b"2", "配置校验通过", result=True)
    page(b" ", "替换站点首页", forbid="配置校验通过")


def check(cols, rows, term="xterm-256color"):
    wait_idle()
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    env = dict(os.environ, TERM=term, COLUMNS=str(cols), LINES=str(rows), NO_COLOR="1")
    child = subprocess.Popen(["bash", sys.argv[1]], start_new_session=True, env=env,
                             stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    steps = 0

    def page(key, *words, result=False, forbid=""):
        nonlocal steps
        steps += 1
        if key:
            os.write(master, key)
        deadline = time.monotonic() + 60
        marker = ("按任意键继续" if result else "Esc").encode()
        out = b""
        while marker not in out:
            if time.monotonic() > deadline or len(out) > 500_000:
                raise RuntimeError(f"no prompt at step {steps}, expected {words[0]}")
            if select.select([master], [], [], 1)[0]:
                out += os.read(master, 32768)
        if out.count(CLEAR) != (term != "dumb") or b"\x1b[3J" in out:
            raise RuntimeError(f"clear count {out.count(CLEAR)} on step {steps}, expected {words[0]}")
        frame = out.split(CLEAR)[-1].decode(errors="replace")
        validate_frame(frame, steps, words, forbid)

    try:
        page(None, MAIN, "主机状态", "安全防护")
        page(b"1", "组件状态与路径")
        page(b"1", "一键部署整机应用")
        page(ESC, "组件状态与路径")
        page(b"0", MAIN, "主机状态")
        if term != "dumb":
            page(b"2", "查看服务端配置")
            page(b"1", "入口与端口", "服务端与客户端", "DNS 与分流", result=True)
            page(b" ", "查看服务端配置", forbid="入口与端口")
            page(b"3", "DNS 分流与出站策略")
            page(b"5", "添加通用 DNS")
            page(ESC, "DNS 分流与出站策略")
            page(ESC, "查看服务端配置")
            page(ESC, MAIN, "主机状态")
            page(b"3", "DNS 参数设置")
            page(b"4", "查看登录账号")
            page(ESC, "DNS 参数设置")
            page(ESC, MAIN, "主机状态")
            page(b"4", "查看或修改域名")
            page(b"1", "替换站点首页")
            check_nginx(page)
            page(ESC, "查看或修改域名")
            page(ESC, MAIN, "主机状态")
            page(b"5", "更新管理脚本")
            page(b"3", "设置统一维护时间")
            page(ESC, "更新管理脚本")
            page(ESC, MAIN, "主机状态")
            page(b"6", "备份管理")
            page(b"1", "添加备注")
            page(b"7", "已选 0 项")
            page(b"9", "请至少选择一个组件", "已选 0 项")
            page(b"1", "已选 1 项", forbid="请至少选择一个组件")
            page(b" ", "已选 0 项")
            page(ESC, "备份管理")
            page(b"2", "按恢复点恢复")
            page(b"1", "北京时间，最新的排在最前")
            page(ESC, "按恢复点恢复")
            page(ESC, "备份管理")
            page(ESC, MAIN, "主机状态")
            page(b"7", "安全通知")
            page(b"2", "自定义")
            page(ESC, "安全通知")
            page(ESC, MAIN, "主机状态")
        os.write(master, b"0")
        if child.wait(timeout=10):
            raise RuntimeError("nonzero exit")
        print("PASS", term, cols, rows, steps, "frames", flush=True)
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            child.wait(timeout=10)
        os.close(master)


if __name__ == "__main__":
    check(48, 32)
    check(105, 40)
    check(80, 26, "dumb")
