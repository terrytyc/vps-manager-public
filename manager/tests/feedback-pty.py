"""Exercise the final visible terminal rows. Default mode runs isolated handlers.
--live only enters installed menus, submits invalid input, cancels or keeps defaults.
No screen contents are logged.
"""
import fcntl
import os
import pty
import re
import select
import shlex
import signal
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
from pathlib import Path

# The documented -I invocation omits the script directory from sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_lock import check_result, wait_idle

CLEAR = "\033[H\033[2J"
PAUSE = "按任意键继续"
PANEL = str(Path(sys.argv[1]).resolve(strict=True))
ANSI = re.compile(r"\033(?:\[[0-9;]*[a-zA-Z]|[78])")


class Terminal:
    def __init__(self, command, cols=48, rows=18):
        self.live = sys.argv[2:] == ["--live"]
        if self.live:
            wait_idle()
        self.cols, self.rows = cols, rows
        self.master, slave = pty.openpty()
        termios.tcsetwinsize(slave, (rows, cols))
        self.proc = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave,
                                     start_new_session=True, env=dict(os.environ,
                                     TERM="xterm-256color", NO_COLOR="1", LC_ALL="C.UTF-8"))
        os.close(slave)

    def resize(self, cols, rows):
        self.cols, self.rows = cols, rows
        termios.tcsetwinsize(self.master, (rows, cols))

    def read(self, key="", until="Esc", *, page="", feedback="", absent=""):
        if key:
            os.write(self.master, key.encode())
        raw = b""
        deadline = time.monotonic() + 40
        while until.encode() not in raw:
            if time.monotonic() > deadline or len(raw) > 200000:
                raise RuntimeError("missing prompt " + until)
            if select.select([self.master], [], [], 0.25)[0]:
                raw += os.read(self.master, 32768)
            if until != PAUSE and PAUSE.encode() in raw:
                if self.live:
                    check_result(raw.decode(errors="replace"), "feedback")
                raise RuntimeError("unexpected pause before " + until)
        out = raw.decode(errors="replace")
        frame = ANSI.sub("", out.split(CLEAR)[-1]).replace("\r", "")
        if self.live:
            check_result(frame, "feedback")
        if page and page not in frame:
            raise RuntimeError("unexpected page, wanted " + page)
        if absent and absent in frame:
            raise RuntimeError("stale feedback")
        if feedback:
            if not out.count(CLEAR) or frame.count(feedback) != 1 or out.count(feedback) != 1:
                raise RuntimeError("lost or duplicated feedback " + feedback)
            # Measure from the first cell of the message row through the final prompt.
            tail = frame[frame.rfind("\n", 0, frame.index(feedback)) + 1:]
            used, col = 1, 0
            for c in tail:
                if c == "\n":
                    used, col = used + 1, 0
                    continue
                w = 2 if unicodedata.east_asian_width(c) in ("W", "F") else 1
                if col + w > self.cols:
                    used, col = used + 1, 0
                col += w
            if used > self.rows:
                raise RuntimeError("feedback scrolled off screen")
        return out

    def close(self):
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGTERM)
            self.proc.wait(timeout=8)
        os.close(self.master)

    def finish(self):
        os.write(self.master, b"0")
        if self.proc.wait(timeout=10):
            raise RuntimeError("abnormal menu exit")


def dns(t, live=False):
    if live:
        t.read(page="主菜单")
        t.read("2", page="查看服务端配置")
        t.read("3", page="DNS 分流与出站策略")
    t.read("5" if live else "", page="添加通用 DNS")
    t.read("1", "输入隐藏")
    t.read("bad address\r", page="添加通用 DNS", feedback="解析地址不能包含空白字符")
    if live:
        t.read("0", page="DNS 分流与出站策略", absent="解析地址不能包含空白字符")
        t.read("0", page="查看服务端配置")
        t.read("0", page="主菜单")
    print("PASS DNS feedback", t.cols, t.rows, flush=True)


def installed():
    t = Terminal(["bash", PANEL])
    try:
        dns(t, True)
        t.read("3", page="DNS 参数设置")
        t.read("6", page="加密与证书")
        for i, fields in enumerate((("新上游 DNS", "策略 1"), ("Bootstrap DNS",),
                                    ("缓存", "容量 MiB", "最小 TTL", "最大 TTL", "乐观缓存"),
                                    ("查询日志", "保留时间"),
                                    ("TLS 域名", "HTTP 跳转", "严格 SNI", "证书来源")), 1):
            for n, field in enumerate(fields):
                t.read(str(i) if not n else "\r", field)
            t.read("\r", page="加密与证书", feedback="配置未改变。")
        t.read("0", page="DNS 参数设置", absent="配置未改变。")
        t.read("0", page="主菜单")
        print("PASS all five ADG default paths", flush=True)
        t.read("7", page="安全通知")
        t.read("7", page="登录成功通知")
        t.read("1", "确认应用")
        t.read("n", page="Bark 通知", feedback="已取消，防护设置未修改。")
        t.read("0", page="监控服务与规则", absent="已取消")
        t.read("2", page="自定义")
        t.read("1", page="失败阈值")
        t.read("3", "失败阈值（次）")
        t.read("\r", page="失败阈值", feedback="规则无变化。")
        t.read("0", page="自定义", absent="规则无变化。")
        t.read("0", page="监控服务与规则")
        t.read("0", page="主菜单")
        t.finish()
        print("PASS security cancel, unchanged and return", flush=True)
    finally:
        t.close()
    t = Terminal(["bash", PANEL, "--restore"], 48, 18)
    try:
        t.read(page="按组件恢复")
        t.read("2", page="取消全选")
        t.read("7", page="已选 0 项")
        t.read("9", page="已选 0 项", feedback="请至少选择一个组件")
        t.read("\033", page="按组件恢复", absent="请至少选择一个组件")
        t.finish()
        print("PASS standalone restore, empty selection", flush=True)
    finally:
        t.close()


def isolated(body, check, cols=48, rows=18):
    with tempfile.TemporaryDirectory() as work:
        setup = r'''
source <(sed '/^SELF=/d; /^main "\$@"$/d' "$1")
cd "$2"
WORK=$PWD STATE_DIR=$PWD AGH_BIN=$PWD/not-installed UI_COLOR_ON=0
ui_size
parent() { ui_page '父菜单'; ui_options 1 '测试操作' 0 '返回'; ui_choice choice; }
'''
        t = Terminal(["bash", "-c", setup + body, "isolated", PANEL, work], cols, rows)
        try:
            check(t)
            t.finish()
        finally:
            t.close()


def client_pages():
    def check(t):
        t.read(page="标准 VLESS → 小火箭")
        # At 61 columns the pending warning wraps to two rows. The title fits in one.
        t.read("2", page="61 列 × 35 行", absent="▀")
        # Even a long wait at the first QR page must not block another manager operation.
        with open(lock, "r") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        t.read("D", page="vless://", absent="▀")
        t.read("D", page="窗口太小")
        t.resize(40, 18)
        t.read("\033[B", page="61 列 × 35 行", absent="▀")
        t.resize(60, 40)
        t.read("r", page="窗口太小", absent="▀")
        t.resize(61, 34)
        t.read("r", page="窗口太小", absent="▀")
        t.resize(61, 35)
        frame = t.read("r", page="2/2", absent="窗口太小")
        assert frame.count("▀") == 61 * 31
        t.read("\033[A", page="1/2", absent="2/2")
        # A wider terminal fits the same warning on just one line.
        t.resize(80, 34)
        os.kill(t.proc.pid, signal.SIGWINCH)
        frame = t.read(page="1/2", absent="窗口太小")
        assert frame.count("▀") == 61 * 31
        t.read("\033[B", page="2/2", absent="1/2")
        t.read("\033[A", page="1/2", absent="2/2")
        t.read("\033", page="全部二维码", absent="▀")
        t.read("3", page="1/1")
        t.resize(80, 24)
        t.read("d", page="导入后核对", feedback="Xray 配置待应用", absent="▀")
        t.resize(48, 18)
        t.read("r", feedback="Xray 配置待应用")
        t.read("0", page="全部二维码")
        t.read("A", page="小火箭 → 标准 VLESS")
        frame = t.read("3", page="导入后核对", feedback="二维码生成失败", absent="▀")
        assert frame.index("二维码生成失败") < frame.index("Xray 配置待应用")
        t.read("q", page="全部二维码")
        t.read("2", page="二维码生成失败", absent="▀")
        t.read("q", page="全部二维码")
        t.read("1", until=PAUSE, page="vless://")
        t.read(" ", page="全部二维码")

    with tempfile.TemporaryDirectory() as folder:
        lock = Path(folder) / "lock"
        isolated(r'''
defaults light
DOMAIN=example.org SERVER_IP=192.0.2.1 SID=ab PUB=$(printf 'k%.0s' {1..43})
REAL_PATH=/$(printf '%02816d' 1)
ID=$(cat /proc/sys/kernel/random/uuid)
XRAY=/bin/true UNIT=$1
read_state() { :; }
xray_intentionally_absent() { return 1; }
client_export_guard() { :; }
config_apply_pending() { return 0; }
config_apply_read() {
    local -n actions=$1
    actions=([@daemon]=0 [@xray]=restart [@nginx]=keep [@ufw]=existing)
}
lock_manager() { exec 9>''' + shlex.quote(str(lock)) + r'''; flock 9; }
qrencode() {
    local data row i
    data=$(cat)
    [[ $data == *@* ]] || return 1
    if [[ $data == *'type=xhttp'* ]]; then
        # A long numeric path fits only with automatic segmentation.
        [[ ${#data} -gt 2953 && $data == *"${REAL_PATH#/}"* && $* == '-t ANSIUTF8' ]] || return 1
    else
        [[ $* == '-8 -t ANSIUTF8' ]] || return 1
    fi
    row=$(printf '▀%.0s' {1..61})
    for ((i=0;i<31;i++)); do printf '\033[40m%s\033[0m\n' "$row"; done
}
clients
''', check, 80, 24)
    print("PASS 二维码尺寸、翻页、切换链接、释放管理锁、长链接编码与可见告警")


def offline():
    client_pages()
    for width, height, n in ((48, 18, 2), (80, 24, 10)):
        isolated('DOMAIN_STRATEGY=ForceIPv4; DNS_JSON=$(jq -cn \'{servers:[range(' +
                 str(n) + ')|"192.0.2.\\(.+1)"]}\'); ui_run dns_menu', dns, width, height)

    def results(t):
        t.read(until=PAUSE, page="提交完成")
        t.read(" ", page="父菜单", absent="提交完成")
        t.read("1", until=PAUSE, page="操作未完成（退出码 9）")
        t.read(" ", page="父菜单", absent="操作未完成")
        t.read("1", page="父菜单", feedback="取消提交")
        t.read("1", page="父菜单", absent="取消提交")
    isolated(r'''
ok() { ui_report; log 提交完成; }
fail() { ui_report; return 9; }
cancel() { ui_feedback 取消提交; ui_screen; echo 载入中; }
ui_run ok; parent
ui_run fail; parent
ui_run cancel; parent
parent
''', results)
    print("PASS success, failure, one-shot result across loading screen")

    def missing(t):
        t.read(page="DNS 管理")
        t.read("2", feedback="AdGuard Home 未安装")
        t.read("1", until=PAUSE, page="AdGuard Home 未安装")
        t.read(" ", page="DNS 管理", absent="未安装")
    isolated("ui_run dns_admin_ui", missing)
    print("PASS missing ADG on action and result pages")

    def light_fields(t):
        t.read(page="安装参数")
        t.read("1", until="NAT 主机")
        t.read("invalid\r", page="192.0.2.1", feedback="请提供有效的 IPv4 或 IPv6 地址")
        t.read("2", until="目标主机名")
        t.read("bad/name\r", page="example.org", feedback="请输入完整目标域名", absent="IPv4 或 IPv6")
    isolated(r'''
defaults light
SERVER_IP=192.0.2.1 DOMAIN=example.org INITIAL_FILE=$WORK/missing
ui_run light_editor
''', light_fields)
    print("PASS 轻量模式保留原地址并在重绘后显示输入错误")

    def deps(t):
        t.read(until="确认安装缺少的依赖")
        t.read("y", until=PAUSE, page="未能安装安全防护依赖")
        t.read(" ", page="父菜单")
    isolated(r'''
command() { return 1; }
lock_manager() { return 1; }
apt_refresh() { exit 95; }
ui_run guard_ui
parent
''', deps)
    print("PASS security dependency failure remains visible")


if __name__ == "__main__":
    if sys.argv[2:] == ["--live"]:
        installed()
    elif len(sys.argv) == 2:
        offline()
    else:
        raise SystemExit("usage: feedback-pty.py PANEL [--live]")
