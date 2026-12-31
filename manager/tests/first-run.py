"""Exercise the built dispatcher in a PTY with a private PATH and simulated APT."""
import os
import pty
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


STUBS = r'''
PATH=$PWD/bin
cli_root() { :; }
speed_begin() { :; }
lock_manager() { :; }
preview_config() { :; }
diagnose() { :; }
status() { :; }
menu() {
    echo menu >>events
    if [[ -f nested ]]; then
        UI_VIEW=1 MODE=light
        ui_run dependencies </dev/null
        ui_run apt_refresh </dev/null
    fi
}
stack_wizard() { echo wizard >>events; }
stack_apply() {
    load_config
    [[ $MODE == light && $SERVER_IP == 203.0.113.10 ]]
    echo profile >>events
    dependencies
}
apt-get() {
    [[ ! -t 0 && $DEBIAN_FRONTEND == noninteractive ]] || return 95
    echo "$*" >>events
    [[ $1 != "$FAIL" ]] || return 96
    [[ $1 == install && $3 == --no-remove && $FAIL != incomplete ]] || return 0
    for pkg in "$@"; do
        case $pkg in
            python3) ln -s "$PYTHON" bin/python3 ;;
            iproute2) ln -s /bin/true bin/ip; ln -s /bin/true bin/ss ;;
            util-linux) ln -s /bin/true bin/flock ;;
            jq|openssl|curl) ln -s /bin/true "bin/$pkg" ;;
            ca-certificates) echo ready >etc/ssl/certs/ca-certificates.crt ;;
        esac
    done
}
main "$@"
'''


def check(root, *args, tty=True, result=0, fail=""):
    events = root / "events"
    events.write_text("")
    master, slave = pty.openpty()
    try:
        proc = subprocess.run(
            ["/bin/bash", "panel", *args], cwd=root, timeout=8,
            stdin=slave if tty else subprocess.DEVNULL, stdout=slave, stderr=subprocess.PIPE,
            env=dict(PATH=os.defpath, LC_ALL="C.UTF-8", PYTHON=sys.executable, FAIL=fail))
    finally:
        os.close(slave)
        os.close(master)
    assert proc.returncode == result, (args, proc.returncode, proc.stderr.decode())
    assert not any((root / "tmp").iterdir())
    return events.read_text().splitlines()


with tempfile.TemporaryDirectory(prefix="first-run-") as folder:
    root = Path(folder).resolve()
    for directory in ("bin", "tmp", "etc/xray/manager", "etc/ssl/certs", "root"):
        (root / directory).mkdir(parents=True)
    # Neither APT nor any network, service or package commands exist on this PATH.
    for tool in ("mktemp", "rm", "ln", "mv", "awk", "grep", "od", "stty", "tail", "cat"):
        (root / "bin" / tool).symlink_to(shutil.which(tool))
    panel, last = Path(sys.argv[1]).read_text().rsplit('main "$@"', 1)
    assert not last.strip()
    for path in ("/etc/", "/var/tmp/", "/root/"):
        panel = panel.replace(path, str(root) + path.replace("/var/", "/"))
    (root / "panel").write_text(panel + STUBS)
    (root / "etc/os-release").write_text("ID=debian\n")
    flock = root / "bin/flock"
    flock.symlink_to("/bin/true")
    for option in ("--help", "--status", "--preview", "--check"):
        assert check(root, option) == []
    assert check(root, "--deploy", "extra", result=2) == []
    assert check(root, tty=False) == ["menu"]
    assert check(root, "--deploy", tty=False, result=1) == []
    settings = root / "etc/xray/manager/settings.json"
    settings.write_text("{}")
    assert check(root) == ["menu"]
    settings.unlink()
    flock.unlink()

    tools = "install -y --no-remove --no-install-recommends "
    missing = tools + "python3 jq curl openssl util-linux iproute2 ca-certificates"
    assert check(root, fail="update", result=1) == ["update"]
    for failure in ("install", "incomplete"):
        assert check(root, fail=failure, result=1) == ["update", missing]
    (root / "nested").touch()
    events = check(root)
    assert events[:3] == ["update", missing, "menu"]
    assert len(events) == 5 and events[3].startswith("install -y ") and events[4] == "update"
    (root / "nested").unlink()
    assert check(root) == ["menu"]
    (root / "bin/jq").unlink()
    assert check(root, "--deploy") == ["update", tools + "jq", "wizard"]

    (root / "bin/python3").unlink()
    profile = root / "root/vps-install.json"
    shutil.copyfile("vps-install.light.example.json", profile)
    profile.chmod(0o600)
    events = check(root, "--deploy", tty=False)
    assert events[:3] == ["update", tools + "python3", "profile"]
    assert len(events) == 4 and events[3].startswith("install -y ") and "nginx" not in events[3]
    print("PASS 新机菜单和无人值守部署按需补包，复用索引，失败停止，已部署与只读入口跳过")
