#!/usr/bin/env python3
"""Offline development check. Requires Linux, Python 3.11+, Bash and jq.

Run as an ordinary user with python3 -IB manager/tests/cloud-check.py.
The build and all test inputs are disposable. No production defaults are read.
"""
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCES = (
    "build.py", "engine.py", "modules.list",
    "core/__init__.py", "core/planner.py", "core/registry.py", "core/result.py",
    "security/__init__.py", "security/events.py", "security/host.py", "security/monitor.py",
    "security/rules.py",
    "tools/__init__.py", "tools/agh_dns_address.py", "tools/agh_filter.py", "tools/agh_editor.py",
    "tools/cb_storage.py", "tools/profile_dns.py", "tools/light_agh.py", "tools/script_update.py",
    "templates/render_home.html", "tests/storage.sh",
    "tests/test_core.py", "tests/test_agh_budget.py", "tests/test_light_endpoint.py", "tests/test_security.py", "tests/test_guard_events.py",
    "tests/test_guard_protection.py", "tests/feedback-pty.py", "tests/backup-menu.py",
    "tests/screen-live.py", "tests/test_screen_live.py", "tests/navigation.py", "tests/live_lock.py",
    "tests/menu-cache-pty.py", "tests/overview-cache.sh", "tests/overview-hooks.sh", "tests/overview-locks.sh",
    "tests/first-run.py", "tests/script-update.sh", "tests/initial-profile.sh", "tests/initial-agh.sh", "tests/notification-defaults.sh",
    "tests/profile-dns.sh", "tests/guard-ui.sh", "tests/profile-guard.sh", "tests/profile-system.sh", "tests/profile-export.sh", "tests/profile-retry.sh",
    "tests/light-xray.sh", "tests/light-maintenance.sh", "tests/light-restore.sh",
    "tests/light-install.sh", "vps-install.light.example.json",
    "tests/patrol-links.sh", "tests/overview-links.sh", "tests/absence-links.sh",
    "tests/ui-links.sh", "tests/maintenance.sh", "tests/bark-status.sh", "tests/job-links.sh", "tests/schedule-dst.sh",
    "tests/autostart-links.sh", "tests/restore-tls.sh",
    "tests/restore-plan.sh", "tests/rotation-links.sh", "tests/rotation-status.sh",
)

# Two unit tests exercise the CLI's preview and validation paths with synthetic
# host data. Model its caller in those tests only. The OS user never changes.
UNIT_TESTS = """
import unittest
from unittest.mock import patch
suite = unittest.defaultTestLoader.discover("tests")
from test_security import Policy
for name in ("test_preview", "test_bad_restore"):
    method = getattr(Policy, name)
    setattr(Policy, name, patch("security.os.geteuid", new=lambda: 0)(method))
result = unittest.TextTestRunner().run(suite)
raise SystemExit(not result.wasSuccessful() or result.testsRun < 74)
"""


def prepare(work):
    def copy(name):
        src = ROOT / name
        if src.resolve(strict=True) != src or not src.is_file():
            raise ValueError(f"Expected regular source file: {name}")
        dst = work / name
        dst.parent.mkdir(exist_ok=True)
        shutil.copyfile(src, dst)
        return dst

    for name in SOURCES:
        copy(name)
    # Follow the release manifest, never enumerate the working tree or copy private/.
    for name in (work / "modules.list").read_text().splitlines():
        if not re.fullmatch(r"bootstrap\.sh|(?:components|core|operations|system|ui)/\w+\.sh", name):
            raise ValueError(f"Unexpected module: {name}")
        for ref in re.findall(r"^@@file (.+)$", copy(name).read_text(), re.M):
            if not re.fullmatch(r"tools/\w+\.py|templates/\w+\.(?:yaml|service|conf|html)", ref):
                raise ValueError(f"Unexpected include: {ref}")
            copy(ref)


def check_public_build(work, env, python, panel):
    # Build a clean checkout first. A workstation with legacy site defaults
    # must produce exactly the same bytes, including the embedded Python zip.
    build = [*python, "build.py"]
    subprocess.run(build, cwd=work, env=env, check=True, stdin=subprocess.DEVNULL)
    legacy = work / "private"
    legacy.mkdir()
    (legacy / "domain.sh").write_text("DEFAULT_DOMAIN=legacy-only.example\n")
    (legacy / "identity.sh").write_text(
        "DEFAULT_ID=sample\nDEFAULT_SHORT_ID=aa\n"
        "DEFAULT_PRIV_KEY=sample-private\nDEFAULT_PUB_KEY=sample-public\n"
        "DEFAULT_BARK_TOKEN=LegacySampleOnly\n"
    )
    (legacy / "agh.sh").write_text("agh_default_hash() { echo sample-only; }\n")
    rebuilt = legacy / "rebuilt.sh"
    subprocess.run([*build, "-o", rebuilt], cwd=work, env=env, check=True,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
    if rebuilt.read_bytes() != (work / panel).read_bytes():
        raise AssertionError("Legacy private files changed the public build")
    shutil.rmtree(legacy)
    print("PASS 无私有目录可构建，旧版站点文件不影响发行文件", flush=True)


def main():
    if sys.version_info < (3, 11):
        raise SystemExit("Python 3.11 or later is required.")
    with tempfile.TemporaryDirectory(prefix="panel-check-") as folder:
        work = Path(folder).resolve()
        env = dict(PATH="/usr/local/bin:/usr/bin:/bin", HOME=str(work), TMPDIR=str(work), LC_ALL="C.UTF-8")
        prepare(work)
        python = [sys.executable, "-B"]
        panel = "dist/config_xray.sh"
        check_public_build(work, env, python, panel)
        for args in (
            ["bash", "-n", panel],
            [*python, "-c", UNIT_TESTS],
            [*python, "-I", "tests/first-run.py", panel],
            ["bash", "tests/script-update.sh", panel],
            ["bash", "tests/initial-profile.sh", panel],
            ["bash", "tests/initial-agh.sh", panel],
            ["bash", "tests/profile-dns.sh", panel],
            ["bash", "tests/guard-ui.sh"],
            ["bash", "tests/profile-guard.sh", panel],
            ["bash", "tests/profile-system.sh", panel],
            ["bash", "tests/profile-export.sh", panel],
            ["bash", "tests/profile-retry.sh", panel],
            ["bash", "tests/notification-defaults.sh"],
            [*python, "tests/feedback-pty.py", panel],
            [*python, "-I", "tests/backup-menu.py", panel],
            [*python, "tests/menu-cache-pty.py", panel],
            ["bash", "tests/overview-cache.sh", panel],
            ["bash", "tests/overview-hooks.sh"],
            ["bash", "tests/overview-locks.sh", panel],
            ["bash", "tests/patrol-links.sh"],
            ["bash", "tests/overview-links.sh"],
            ["bash", "tests/absence-links.sh"],
            ["bash", "tests/ui-links.sh"],
            ["bash", "tests/maintenance.sh"],
            ["bash", "tests/bark-status.sh"],
            ["bash", "tests/job-links.sh"],
            ["bash", "tests/schedule-dst.sh"],
            ["bash", "tests/autostart-links.sh"],
            ["bash", "tests/restore-tls.sh"],
            ["bash", "tests/restore-plan.sh"],
            ["bash", "tests/rotation-links.sh"],
            ["bash", "tests/rotation-status.sh"],
            ["bash", "tests/light-install.sh", panel],
            ["bash", "tests/light-xray.sh", panel],
            ["bash", "tests/light-maintenance.sh", panel],
            ["bash", "tests/light-restore.sh", panel],
        ):
            if "tests/feedback-pty.py" in args and not shutil.which("jq", path=env["PATH"]):
                raise SystemExit("Build and unit tests passed. Install jq to run the PTY tests.")
            subprocess.run(args, cwd=work, env=env, check=True, stdin=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
