"""Explicit Debian lab test. Run via unshare -n, never in the host network namespace."""
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from security import host, rules


def run(*args):
    subprocess.run(args, check=True)


def exercise(pid):
    run("ip", "link", "add", "local0", "type", "veth", "peer", "name", "peer0", "netns", pid)
    peer = ["nsenter", "-t", pid, "-n", "--"]
    for prefix, device, index in (([], "local0", 1), (peer, "peer0", 2)):
        run(*prefix, "ip", "link", "set", "up", device)
        run(*prefix, "ip", "addr", "add", f"192.0.2.{index}/24", "dev", device)
        run(*prefix, "ip", "-6", "addr", "add", f"2001:db8::{index}/64", "dev", device, "nodad")

    def ping(ip, expected):
        got = subprocess.run([*peer, "ping", "-c1", "-W1", ip], stdout=subprocess.DEVNULL)
        assert got.returncode == int(not expected), (ip, got.returncode, expected)

    v4, v6 = "192.0.2.1", "2001:db8::1"
    ping(v4, True)
    ping(v6, True)
    cfg, state = rules.defaults(), host.new_state()
    cfg.update(mode="enforce", installed=True)
    now = int(time.time())
    rules.block(cfg, state, "192.0.2.2", "ssh", now, 5)
    rules.block(cfg, state, "2001:db8::2", "agh", now, 0)
    run("nft", "add", "table", "inet", "unrelated")
    host.apply_table(cfg, state, now)
    assert host.nft_table()
    assert host.matches(host.table_rows(), rules.bans(cfg, state), int(time.time()))
    ping(v4, False)
    ping(v6, False)
    host.apply_table(cfg, state, int(time.time()))
    time.sleep(5)
    ping(v4, True)
    ping(v6, False)
    cfg["allow"].append("2001:db8::/64")
    nets, _, _ = rules.networks(cfg, state, now)
    rules.prune(cfg, state, int(time.time()), nets)
    host.apply_table(cfg, state, int(time.time()))
    ping(v6, True)
    cfg["mode"] = "off"
    host.apply_table(cfg, state, now)
    assert not host.nft_table()
    run("nft", "list", "table", "inet", "unrelated")
    run("nft", "add", "table", "inet", host.TABLE)
    try:
        host.apply_table(cfg, state, now)
        raise AssertionError("unowned table accepted")
    except ValueError:
        pass
    print("PASS ipv4 expiry, ipv6 permanent, allow, unowned and unrelated tables")


if __name__ == "__main__":
    if os.geteuid() != 0 or os.stat("/proc/1/ns/net").st_ino == os.stat("/proc/self/ns/net").st_ino:
        raise SystemExit("Run in a private root network namespace only")
    peer_proc = subprocess.Popen(["unshare", "-n", "sleep", "90"])
    try:
        for _ in range(50):
            if os.stat(f"/proc/{peer_proc.pid}/ns/net").st_ino != os.stat("/proc/self/ns/net").st_ino:
                break
            time.sleep(0.05)
        else:
            raise SystemExit("Peer isolated network unavailable")
        exercise(str(peer_proc.pid))
    finally:
        peer_proc.terminate()
        peer_proc.wait()
