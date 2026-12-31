"""Private Debian VM test with an ephemeral local-only AdGuard Home instance."""
import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from http.client import HTTPConnection
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from security.events import parse_journal

BINARY = "/usr/local/bin/AdGuardHome"


def exercise(directory):
    root = Path(directory)
    app = shutil.copy(BINARY, root / "AdGuardHome")
    password = secrets.token_urlsafe(24)
    encoded = subprocess.check_output(["htpasswd", "-niBC", "10", "guardtest"],
                                      input=password + "\n", text=True).split(":", 1)[1].strip()
    config = root / "test.yaml"
    config.write_text(f"""http:
  address: 127.0.0.1:48085
users:
  - name: guardtest
    password: '{encoded}'
dns:
  bind_hosts: [127.0.0.1]
  port: 48086
  upstream_dns: [127.0.0.1:48087]
filters: []
log:
  enabled: true
schema_version: 35
""")
    log = root / "app.log"
    with log.open("wb") as stream:
        proc = subprocess.Popen([app, "-w", str(root), "-c", str(config), "--no-check-update"],
                                stdout=stream, stderr=stream, cwd=root)
        try:
            client = HTTPConnection("127.0.0.1", 48085, timeout=4)
            for _ in range(120):
                if proc.poll() is not None:
                    raise RuntimeError("\n".join(log.read_text().splitlines()[-3:]))
                try:
                    client.connect()
                except ConnectionRefusedError:
                    time.sleep(.1)
                    continue
                break
            else:
                raise RuntimeError("local test process did not listen")
            client.request("POST", "/control/login",
                           json.dumps({"name": "guardtest", "password": password}),
                           headers={"Content-Type": "application/json"})
            reply = client.getresponse()
            assert reply.status == 200, reply.status
            reply.read()
            client.close()
        finally:
            proc.terminate()
            proc.wait(timeout=10)
    login = [row for row in log.read_text().splitlines() if "successful login" in row]
    assert len(login) == 1, len(login)
    print(login[0])
    event = dict(_EXE=BINARY, _SYSTEMD_UNIT="AdGuardHome.service", MESSAGE=login[0])
    assert parse_journal(event) == ("agh", "127.0.0.1", True)
    print("PASS AdGuard Home local-only login event")


if __name__ == "__main__":
    if os.geteuid() or os.stat("/proc/1/ns/net").st_ino == os.stat("/proc/self/ns/net").st_ino:
        raise SystemExit("Run in a private root network namespace only")
    subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
    with tempfile.TemporaryDirectory(dir=".") as private:
        exercise(Path(private).resolve())
