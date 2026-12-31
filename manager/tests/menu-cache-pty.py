"""Exercise the built menu and its real cache with gated, synthetic probes only."""
import os
import re
import runpy
import select
import signal
import tempfile
import termios
import time
from contextlib import contextmanager
from pathlib import Path


pty_test = runpy.run_path(str(Path(__file__).with_name("feedback-pty.py")))
SETUP = r'''
source <(sed '/^SELF=/d; /^main "\$@"$/d' "$1")
cd "$2"
fixture=$PWD
STATE_DIR=$fixture/state LOG_LINK_DIR=$fixture CERT_DIR=$fixture/cert WORK=$fixture/work.$BASHPID
mkdir -m 700 "$WORK"
OVERVIEW_SESSION=$WORK OVERVIEW_REQUEST=$WORK/.overview-refresh UI_COLOR_ON=0 SPEED_PID=''
if [[ -e $fixture/speed ]]; then SPEED_PID=$BASHPID SPEED_ROOT=$fixture; fi
cpu_sample() { :; }
system_brief() { echo '主机状态'; }
resource_line() {
    local deadline=$((SECONDS+8))
    if [[ -f $fixture/hold-frame ]]; then
        echo "绘制中 ${UI_COLS}×${UI_ROWS}"
        while [[ -f $fixture/hold-frame ]]; do
            (( SECONDS < deadline )) || return 1
            sleep 0.02
        done
    fi
    echo '资源'
}
overview_collect() {
    local sample deadline=$((SECONDS+12))
    sample=$(<"$fixture/next")
    echo "$sample" >>"$fixture/calls"
    while [[ ! -f $fixture/release-$sample ]]; do
        (( SECONDS < deadline )) || return 1
        sleep 0.03
    done
    [[ $sample != fail ]] || return 1
    OVERVIEW=(
        [xray_state]=active [xray_version]=1.2.3 [nginx_state]=active [nginx_version]=1.2
        [agh_state]=active [agh_version]=v1.0 [bark_state]=active [bark_version]=1.0
        [ufw_state]=active [acme_state]=active [acme_version]=2.0
        [domain]="$sample.example" [listeners]='6/6 已监听' [geo]=20260201
        [daily]=03:00 [expiry]='' [backups]=暂无
    )
}
# Intercept every route. The second option must remain focused across a refresh.
ui_run() {
    local choice UI_FOCUS=''
    if [[ $1 == system_ui ]]; then speed_monitor; return; fi
    ui_page "子菜单 $1"
    ui_options 1 继续 0 返回
    ui_choice choice 子菜单
    [[ $choice == 1 ]] || return 1
    ui_page '仍在子菜单'
    ui_options 0 返回
    ui_choice choice 子菜单
    [[ $choice == 0 ]]
}
menu
'''


@contextmanager
def session(folder, cols=80, rows=32):
    cmd = ["bash", "-c", SETUP, "isolated", pty_test["PANEL"], str(folder)]
    term = pty_test["Terminal"](cmd, cols, rows)
    try:
        yield term
        term.finish()
    finally:
        term.close()


def home(term, keys, *expected, absent=""):
    screen = term.read(keys, page="主菜单", absent=absent)
    if not re.search(r"管理脚本[^\n]*v3-[0-9a-f]{12}", screen):
        raise RuntimeError("missing script version in component status")
    if re.search(r"\033\[[0-9;]*m", screen):
        raise RuntimeError("unexpected color in NO_COLOR mode")
    for text in expected:
        if text not in screen:
            raise RuntimeError("missing main menu text " + text)
    if term.rows <= 18:
        visible = "\n".join(screen.split("\n")[-term.rows:])
        for hint in ("更新于", "正在刷新", "刷新失败"):
            if hint in screen and hint not in visible:
                raise RuntimeError("overview hint scrolled off screen")


def wait_for(condition, description):
    deadline = time.monotonic() + 6
    while not condition():
        if time.monotonic() >= deadline:
            raise RuntimeError("timeout waiting for " + description)
        time.sleep(0.03)


def resize(term, cols, rows):
    term.cols, term.rows = cols, rows
    termios.tcsetwinsize(term.master, (rows, cols))
    # The isolated PTY has no controlling foreground process group.
    os.killpg(term.proc.pid, signal.SIGWINCH)


def check_speed(folder):
    (folder / "speed").touch()
    network = folder / "network"

    def sample(down, up):
        path = folder / ".network"
        path.write_text(f"{down} {up} 1.00 0.50 2.00 7.00 test0\n")
        path.replace(network)

    # Only the two speed rows fit. The first sample should not wait a full tick.
    with session(folder, 80, 22) as term:
        home(term, "", "-- Mbps")
        sample("1.23", "4.56")
        if not select.select([term.master], [], [], 0.8)[0]:
            raise RuntimeError("initial speed sample was delayed")
        update = term.read(until="\0338")
        if not all(token in update for token in ("\033[21A", "1.23", "4.56")) or "资源" in update:
            raise RuntimeError("partial viewport update crossed the top of the screen")
        term.read("\033[B", until="›")
        resize(term, 96, 32)
        home(term, "", "更新于", "1.23")
        sample("2.34", "5.67")
        term.read(until="5.67")
        term.read("\r", page="子菜单 nodes_ui")
        term.read("1", page="仍在子菜单")
        home(term, "0", "2.34")

    # Interrupt a warm frame after the overview offsets were computed but before
    # the first menu row registers. At 28 columns both speed rows scroll away.
    with session(folder, 80, 43) as term:
        home(term, "", "更新于")
        term.read("2", page="子菜单 nodes_ui")
        term.read("1", page="仍在子菜单")
        hold = folder / "hold-frame"
        hold.touch()
        term.read("0", until="绘制中 80×43")
        resize(term, 28, 26)
        hold.unlink()
        home(term, "", "主菜单  更新于", "2.34")
        if select.select([term.master], [], [], 1.25)[0]:
            raise RuntimeError("hidden speed rows overwrote the resized menu")
        term.read("\r", page="子菜单 nodes_ui")
        term.read("1", page="仍在子菜单")
        home(term, "0", "更新于")
    print("PASS mid-frame resize, preserved focus and hidden speed rows")

    with session(folder, 28, 18) as term:
        home(term, "", "更新于")
        term.read("5", until="Esc/q 退出", page="实时网速")
        sample("3.45", "6.78")
        update = term.read(until="\0338")
        if "\033[2A" not in update or "6.78" not in update or update.count("\n") != 2:
            raise RuntimeError("monitor update overwrote the narrow prompt")
        resize(term, 80, 24)
        term.read(until="结束实时监控", page="实时网速")
        sample("4.56", "7.89")
        term.read(until="7.89")
        home(term, "q", "4.56")
    print("PASS initial speed, partial viewport, focus after resize and narrow monitor")


def check(folder):
    state = folder / "state"
    state.mkdir(mode=0o700)
    cache = state / "overview.json"
    calls, sample = folder / "calls", folder / "next"
    calls.touch()

    # The main prompt must be usable before the first probe can possibly finish.
    sample.write_text("one")
    with session(folder) as term:
        home(term, "", "正在刷新", absent="one.example")
        wait_for(lambda: calls.read_text() == "one\n", "cold probe")
        term.read("\033[B", until="›")
        (folder / "release-one").touch()
        home(term, "", "更新于", "one.example", absent="正在刷新")
        term.read("\r", page="子菜单 nodes_ui")
        term.read("1", page="仍在子菜单")
        home(term, "0", "one.example", absent="正在刷新")

    sample.write_text("two")
    with session(folder, 48, 15) as term:
        home(term, "", "更新于", "one.example", "R 刷新", absent="正在刷新")
        if calls.read_text() != "one\n":
            raise RuntimeError("warm start repeated probes")
        home(term, "\033[Br", "正在刷新", "one.example")
        wait_for(lambda: calls.read_text() == "one\ntwo\n", "manual refresh")
        term.read("R\r", page="子菜单 nodes_ui")
        (folder / "release-two").touch()
        wait_for(lambda: "two.example" in cache.read_text(), "refresh inside submenu")
        if "主菜单" in term.read("r1", page="仍在子菜单"):
            raise RuntimeError("background refresh interrupted the submenu")
        home(term, "0", "two.example", absent="one.example")

    previous = cache.read_bytes()
    sample.write_text("fail")
    with session(folder, 48, 15) as term:
        home(term, "", "two.example", absent="正在刷新")
        home(term, "R", "正在刷新", "two.example")
        (folder / "release-fail").touch()
        home(term, "", "刷新失败", "two.example")
        if cache.read_bytes() != previous:
            raise RuntimeError("failed refresh replaced the previous snapshot")
        sample.write_text("three")
        home(term, "r", "正在刷新", "two.example")
        (folder / "release-three").touch()
        home(term, "", "更新于", "three.example", absent="刷新失败")
    check_speed(folder)
    if calls.read_text() != "one\ntwo\nfail\nthree\n":
        raise RuntimeError("unexpected probe count or order")
    print("PASS main menu cold/warm, r/R, focus, submenu, failure and compact NO_COLOR")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        check(Path(work))
