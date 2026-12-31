"""Offline user-visible guard contracts. No network, service or real credentials."""
import copy
import io
import json
import sys
import tempfile
import unittest
from contextlib import contextmanager, redirect_stdout, redirect_stderr
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import security
from security import events, host, monitor, rules

V4 = "192.0.2.23"
V6 = "2001:db8::23"


class Policy(unittest.TestCase):
    def setUp(self):
        self.cfg = rules.defaults()
        self.cfg.update(installed=True, mode="enforce")
        self.state = host.new_state()
        self.now = 1700000000

    def apply(self, *args, answers=None):
        return security.stage(list(args), self.cfg, self.state, self.now,
                              answers if answers else {})

    def event(self, n=1, success=False, source="ssh", ip=V4, delta=0):
        nets, _, _ = rules.networks(self.cfg, self.state, self.now)
        result = None
        for _ in range(n):
            result = rules.score(self.cfg, self.state, source, ip, success, self.now + delta, nets)
        return result

    def test_defaults_no_notification(self):
        self.assertEqual(self.cfg["notify"], {"login": False, "ban": True, "dedup": True, "interval": 1800})
        self.assertEqual(self.cfg["rules"]["ssh"]["limit"], 5)
        self.assertEqual(self.cfg["rules"]["agh"]["window"], 600)
        self.assertFalse(self.cfg["rules"]["nginx"]["enabled"])

    def test_invalid_settings(self):
        for args in (["set", "ssh", "window", "0"], ["set", "agh", "enabled", "yes"],
                     ["set", "ssh", "limit", "101"], ["set", "ssh", "limit", "0"],
                     ["set", "agh", "duration", "366d"], ["set", "custom", "path", "/etc/shadow"],
                     ["set", "nginx", "uri", "/login?data"], ["set", "custom", "path", "/var/log/../data"],
                     ["allow", "add", "::/0"], ["allow", "add", "0.0.0.0/0"],
                     ["allow", "add", "bad name"], ["ban", "1.2.3.4;", "24h"]):
            with self.subTest(args=args), self.assertRaises(ValueError):
                security.stage(args, copy.deepcopy(self.cfg), host.new_state(), self.now, {})

    def test_consecutive(self):
        self.assertIsNone(self.event(4))
        self.assertEqual(self.event(success=True)["action"], "login")
        self.assertIsNone(self.event(4))
        event = self.event()
        self.assertEqual(event["action"], "ban")
        self.assertEqual(event["until"], self.now + 86400)
        self.assertIsNone(self.event(10))
        rules.prune(self.cfg, self.state, self.now + 86400, [])
        self.assertFalse(self.state["temporary"])

    def test_accumulation(self):
        self.apply("set", "ssh", "consecutive", "off")
        self.event(4)
        self.event(success=True)
        self.assertEqual(self.event()["action"], "ban")

    def test_sliding_window(self):
        self.event(3)
        self.event(delta=300)
        self.assertIsNone(self.event(delta=601))
        self.assertEqual(self.event(3, delta=899)["action"], "ban")

    def test_independent_source(self):
        self.event(4)
        self.assertIsNone(self.event(4, source="agh"))
        self.assertIsNone(self.event(4, ip=V6))
        self.assertEqual(self.event(ip="::ffff:" + V4)["action"], "ban")
        self.assertFalse(self.state["failures"].get("agh/" + V4))

    def test_observe(self):
        self.apply("observe")
        self.assertEqual(self.event(5)["action"], "observe")
        self.assertFalse(rules.bans(self.cfg, self.state))
        self.event(4)
        self.apply("enable")
        self.assertIsNone(self.event())
        self.apply("off")
        self.assertIsNone(self.event(10))

    def test_never_deny_invalid_targets(self):
        for ip in ("127.0.0.1", "::1", "::ffff:127.0.0.1", "fe80::1", "0.0.0.0", "::",
                   "224.0.0.1", "255.255.255.255"):
            with self.subTest(ip=ip), self.assertRaises(ValueError):
                self.apply("ban", ip, "forever")

    def test_static_allowlist_requires_no_host_or_dns_queries(self):
        self.cfg["allow"] = [V4, "2001:db8::/64"]
        with patch.object(host, "run", side_effect=AssertionError("unexpected host query")), \
             patch.object(host, "resolve", side_effect=AssertionError("unexpected DNS query")):
            self.assertEqual(monitor.initial_answers(self.cfg, self.state, self.now), {})
            self.now += 86400
            self.assertEqual(monitor.initial_answers(self.cfg, self.state, self.now), {})
            for ip in (V4, V6):
                with self.subTest(ip=ip), self.assertRaises(ValueError):
                    self.apply("ban", ip, "5m")

    def test_status_shows_static_allowlist_and_effective_ddns_without_refresh(self):
        current, retry, expired = "home.example.com", "retry.example.com", "old.example.com"
        self.cfg["allow"] = ["198.51.100.1", current, retry, expired]
        monitor.refresh(self.cfg, self.state, self.now - 1800, {expired: ["198.51.100.4"]})
        monitor.refresh(self.cfg, self.state, self.now - 300, {retry: ["198.51.100.3"]})
        with redirect_stderr(io.StringIO()):
            monitor.refresh(self.cfg, self.state, self.now, {current: ["198.51.100.2"], retry: []})
        with patch.object(security.time, "time", return_value=self.now), \
             patch.object(host, "load_config", return_value=self.cfg), \
             patch.object(host, "load_state", return_value=self.state), \
             patch.object(host, "run", side_effect=AssertionError("unexpected host query")), \
             patch.object(host, "resolve", side_effect=AssertionError("unexpected DNS query")), \
             patch.object(host, "unit_managed", return_value=False), \
             patch.object(host, "nft_table", return_value=False):
            info = security.status()
        self.assertNotIn("protected", info)
        self.assertEqual(info["config"]["allow"], ["198.51.100.1", current, retry, expired])
        self.assertEqual(info["resolved"], {current: ["198.51.100.2"], retry: ["198.51.100.3"], expired: []})
        self.assertCountEqual(info["unresolved"], [retry, expired])

    def test_whitelist(self):
        self.event(5)
        self.apply("allow", "add", "192.0.2.0/24")
        self.assertFalse(self.state["temporary"])
        self.assertIsNone(self.event(50))
        self.apply("allow", "remove", "192.0.2.0/24")
        self.assertEqual(self.event(5)["action"], "ban")

    def test_ddns(self):
        self.apply("allow", "add", "Home.Example.COM.", answers={"home.example.com": [V4, V6]})
        self.assertIsNone(self.event(5))
        self.assertIsNone(self.event(5, ip=V6))
        monitor.refresh(self.cfg, self.state, self.now + 300, {"home.example.com": [V6]})
        self.now += 300
        self.assertEqual(self.event(5)["action"], "ban")
        with redirect_stderr(io.StringIO()):
            monitor.refresh(self.cfg, self.state, self.now + 300, {"home.example.com": []})
        self.now += 301
        self.assertIsNone(self.event(5, ip=V6))
        self.now += 1800
        self.assertEqual(self.event(5, ip=V6)["action"], "ban")

    def test_forever(self):
        self.apply("set", "agh", "duration", "forever")
        self.event(5, source="agh")
        cfg = rules.validate(json.loads(json.dumps(self.cfg)))
        self.assertEqual(cfg["permanent"][V4]["until"], 0)
        self.assertFalse(self.state["temporary"])
        self.apply("unban", V4)
        self.assertFalse(self.cfg["permanent"])
        self.apply("ban", V4, "7d")
        self.assertEqual(self.state["temporary"][V4]["until"], self.now + 7 * 86400)
        self.apply("unban-all")
        self.assertFalse(self.state["temporary"])

    def test_notifications(self):
        def feed(*entries):
            return monitor.ingest(self.cfg, self.state, list(entries), self.now, {}, {})
        item = ("ssh", V4, True, self.now)
        self.assertFalse(feed(item))
        self.apply("set", "notify", "login", "on")
        self.apply("set", "notify", "dedup", "off")
        notice = monitor.notice(feed(item, item))
        self.assertIn("登录成功", notice["title"])
        self.assertIn("2 次", notice["body"])
        self.apply("set", "notify", "ban", "off")
        self.assertFalse(feed(*[("ssh", V6, False, self.now)] * 5))
        self.assertIn(V6, self.state["temporary"])

    def test_ssh(self):
        entry = dict(_EXE="/usr/lib/openssh/sshd-session", _UID="0",
                     MESSAGE=f"Accepted publickey for root from {V6} port 1000 ssh2: ED25519 SHA256:test")
        self.assertEqual(events.parse_journal(entry), ("ssh", V6, True))
        entry["MESSAGE"] = f"Failed password for invalid user joe from {V4} port 1234 ssh2"
        self.assertEqual(events.parse_journal(entry), ("ssh", V4, False))
        self.assertIsNone(events.parse_journal(dict(entry, _UID="1000")))
        self.assertIsNone(events.parse_journal(dict(entry, _EXE="/bin/logger")))
        self.assertIsNone(events.parse_journal(dict(entry, MESSAGE="Connection closed by invalid user")))

    def test_agh(self):
        entry = dict(_EXE="/usr/local/bin/AdGuardHome", _SYSTEMD_UNIT="AdGuardHome.service")
        for line, result in (
            (f'2026/12/23 11:30:00.123456 [error] webapi: http error host=localhost method=POST url=/control/login status=403 ip={V4} err="invalid username or password"', ("agh", V4, False)),
            (f'successful login user=root ip={V6}', ("agh", V6, True)),
            ('http error host=test method=POST url=/control/login status=429 ip=192.0.2.8 err="auth: blocked for 60s"', None),
            ('http error host=test method=POST url=/control/login status=403 ip=192.0.2.8 err="internal error"', None),
            ('fake successful login user=foo ip=192.0.2.8', None)):
            self.assertEqual(events.parse_journal(dict(entry, MESSAGE=line)), result)

    def test_http_and_custom(self):
        rule = self.cfg["rules"]["nginx"]
        line = f'{V4} - - [23/Dec/2026:05:00:00 +0000] "POST /login HTTP/2.0" 401 148 "-" "-"'
        self.assertEqual(events.parse_line("nginx", line, rule), ("nginx", V4, False, 1798002000))
        self.assertEqual(events.parse_line("nginx", line.replace("401", "200"), rule), ("nginx", V4, True, 1798002000))
        for token in ("404", "403", "429"):
            self.assertIsNone(events.parse_line("nginx", line.replace("401", token), rule))
        self.assertIsNone(events.parse_line("nginx", line.replace("/login", "/api"), rule))
        self.assertEqual(events.parse_line("custom", '{"ip":"192.0.2.23","result":"failure"}', {}),
                         ("custom", V4, False, None))

    def test_bad_restore(self):
        with tempfile.NamedTemporaryFile(mode="w") as temp:
            self.apply("ban", V4, "forever")
            self.cfg["permanent"]["127.0.0.1"] = self.cfg["permanent"].pop(V4)
            json.dump(self.cfg, temp)
            temp.flush()
            with redirect_stderr(io.StringIO()):
                self.assertEqual(security.main(["validate", temp.name]), 1)

    def test_preview(self):
        with patch.object(host, "load_config", return_value=self.cfg), \
             patch.object(host, "load_state", return_value=self.state), \
             patch.object(host, "unit_managed", return_value=False), \
             patch.object(host, "run", side_effect=AssertionError("unexpected host query")), \
             patch.object(host, "save", side_effect=AssertionError("preview wrote state")), \
             redirect_stdout(io.StringIO()) as text:
            self.assertEqual(security.main(["preview", "set", "notify", "login", "off"]), 0)
            self.assertEqual(security.main(["preview", "set", "notify", "login", "on"]), 0)
            self.assertEqual(text.getvalue(), "same\nchange\n")

    def test_replay(self):
        journal = object.__new__(events.Journal)
        journal.proc = unittest.mock.Mock()
        journal.proc.poll.return_value = None
        journal.since, journal.chunk, journal.fd = 0, b"", -1
        line = json.dumps(dict(__CURSOR="demo", __REALTIME_TIMESTAMP=self.now * 1000000,
                               _EXE="/usr/sbin/sshd", _UID="0",
                               MESSAGE=f"Failed password for root from {V4} port 1000 ssh2"))
        with patch("os.read", return_value=(line + "\n").encode()):
            self.assertEqual(len(journal.poll(self.state)), 1)
            self.assertFalse(journal.poll(self.state))

    def test_file_rotation_and_split_write(self):
        # Use synthetic, trusted file descriptors. Real /var/log is not touched.
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "events"
            row = '{"ip":"192.0.2.23","result":"failure"}'
            path.write_text(row + "\n")

            @contextmanager
            def trusted(_):
                with path.open("rb") as stream:
                    yield stream, path.stat()

            def entries():
                with patch.object(events, "log_file", trusted):
                    return events.file_batch("custom", self.cfg["rules"]["custom"], self.state)

            self.assertFalse(entries())
            with path.open("a") as out:
                out.write(row[:5])
            self.assertFalse(entries())
            with path.open("a") as out:
                out.write(row[5:] + "\n")
            self.assertEqual(entries(), [("custom", V4, False, None)])
            self.assertFalse(entries())
            path.rename(path.with_suffix(".old"))
            path.write_text(row.replace("failure", "success") + "\n")
            self.assertEqual(entries(), [("custom", V4, True, None)])
            self.assertFalse(entries())

    def test_service_disabled_ignores_events(self):
        self.event(4)
        self.apply("set", "ssh", "enabled", "off")
        self.assertIsNone(self.event(10))
        self.assertIsNone(self.event(success=True))
        self.apply("set", "ssh", "enabled", "on")
        self.assertIsNone(self.event())

    def test_domain_unblocks_permanent(self):
        self.apply("ban", V4, "forever")
        self.apply("allow", "add", "host.example.com", answers={"host.example.com": [V4]})
        self.assertNotIn(V4, self.cfg["permanent"])

    def test_aged_entries_after_boot(self):
        self.apply("ban", V4, "30m")
        previous = json.loads(json.dumps(self.state))
        rules.prune(self.cfg, previous, self.now + 1300, [])
        ruleset = host.nft_rules(rules.bans(self.cfg, previous), self.now + 1300, False, True)
        self.assertIn(V4 + " timeout 500s", ruleset)
        rules.prune(self.cfg, previous, self.now + 1800, [])
        self.assertFalse(previous["temporary"])

    def test_allowlisted_success_notifies(self):
        self.apply("allow", "add", V4)
        self.apply("set", "notify", "login", "on")
        events = monitor.ingest(self.cfg, self.state, [("ssh", V4, True, self.now)],
                                self.now, {}, {})
        self.assertEqual(events[0]["action"], "login")

    def test_post_disable_stale_events_ignored(self):
        events = monitor.ingest(self.cfg, self.state, [("ssh", V4, False, self.now - 1000)] * 5,
                                self.now, {}, {})
        self.assertFalse(events)
        self.assertFalse(self.state["temporary"])

    def test_off_and_uninstall_keep_policy(self):
        self.apply("ban", V4, "forever")
        self.apply("off")
        self.assertTrue(self.cfg["installed"])
        self.assertIn(V4, self.cfg["permanent"])
        self.assertFalse(host.nft_rules(rules.bans(self.cfg, self.state), self.now, False, False))
        self.assertEqual(host.nft_rules({}, self.now, True, False), "delete table inet vps_guard\n")
        self.apply("uninstall")
        self.assertFalse(self.cfg["installed"])
        self.assertIn(V4, self.cfg["permanent"])
        self.apply("install")
        self.assertEqual(self.cfg["mode"], "off")

    def test_log_preflight(self):
        self.cfg["rules"]["nginx"]["enabled"] = True
        with patch.object(security, "log_file", side_effect=FileNotFoundError), \
             patch.object(security.shutil, "which", return_value=None):
            security.check_logs(self.cfg, restoring=True)
            with self.assertRaises(FileNotFoundError):
                security.check_logs(self.cfg)
            self.cfg["rules"]["nginx"]["path"] = "/var/log/another.log"
            with self.assertRaises(FileNotFoundError):
                security.check_logs(self.cfg, restoring=True)
            self.cfg["rules"]["custom"]["enabled"] = True
            self.cfg["rules"]["nginx"]["enabled"] = False
            with self.assertRaises(FileNotFoundError):
                security.check_logs(self.cfg, restoring=True)
            self.cfg["mode"] = "off"
            security.check_logs(self.cfg)
            self.cfg["installed"] = False
            security.check_logs(self.cfg, restoring=True)

    def test_sync_preserves_counters_and_offsets(self):
        self.apply("sync")
        self.state["files"]["custom"] = {"offset": 100}
        self.event(4)
        self.assertFalse(self.apply("sync"))
        self.assertEqual(self.state["files"]["custom"]["offset"], 100)
        self.assertEqual(self.event()["action"], "ban")
        self.event(4, ip=V6)
        self.cfg["rules"]["ssh"]["limit"] = 3
        self.apply("sync")
        self.assertFalse(self.state["failures"])

    def test_guard_requires_persistent_autostart(self):
        self.state["engine"] = "release-v1"
        with patch.object(host, "UNIT") as unit, patch.object(host, "run") as run, \
             patch.object(host, "service_active", return_value=True), \
             patch.object(host, "engine_revision", return_value="release-v1"):
            unit.read_text.return_value = host.UNIT_TEXT
            for state, code, expected in (("enabled", 0, True), ("disabled", 1, False),
                                          ("enabled-runtime", 0, None), ("static", 0, None),
                                          ("enabled", 1, None), ("", 1, None)):
                run.return_value.stdout = state + "\n"
                run.return_value.returncode = code
                self.assertIs(host.enabled(), expected)
                self.assertEqual(security.unit_in_sync(self.cfg, self.state, True), expected is True)

    def test_guard_rechecks_after_enable(self):
        with patch.object(host, "unit_managed", return_value=True), patch.object(host, "atomic"), \
             patch.object(host, "run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = "enabled-runtime\n"
            with self.assertRaisesRegex(ValueError, "开机启动"):
                security.manage_unit(self.cfg)
            self.assertEqual([call.args[1] for call in run.call_args_list],
                             ["daemon-reload", "enable", "is-enabled"])
            run.return_value.stdout = "enabled\n"
            security.manage_unit(self.cfg)
            self.assertEqual(run.call_args.args[1], "restart")

    def test_stale_process_or_unit_requires_restart(self):
        self.state["engine"] = "release-v1"
        with patch.object(host, "UNIT") as unit, \
             patch.object(host, "enabled", return_value=True), \
             patch.object(host, "service_active", return_value=True), \
             patch.object(host, "engine_revision", return_value="release-v1") as rev:
            unit.read_text.return_value = host.UNIT_TEXT
            self.assertTrue(security.unit_in_sync(self.cfg, self.state, True))
            unit.read_text.return_value += "# stale\n"
            self.assertFalse(security.unit_in_sync(self.cfg, self.state, True))
            unit.read_text.return_value = host.UNIT_TEXT
            rev.return_value = "release-v2"
            self.assertFalse(security.unit_in_sync(self.cfg, self.state, True))
            self.assertFalse(security.unit_in_sync(self.cfg, self.state, False))


if __name__ == "__main__":
    unittest.main()
