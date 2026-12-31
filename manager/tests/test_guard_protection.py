"""Guard policy regressions using only in-memory events and stubbed host data."""
import copy
import io
import sys
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from security import events, host, monitor, rules, stage

CLIENT = "192.0.2.20"
OTHER = "2001:db8::2"
DOMAIN = "home.example.org"
MAPPED = "::ffff:192.0.2.20"


class Protection(unittest.TestCase):
    def setUp(self):
        self.cfg = rules.defaults()
        self.cfg.update(installed=True, mode="enforce")
        self.cfg["rules"]["ssh"]["limit"] = 1
        self.cfg["rules"]["agh"]["limit"] = 1
        self.state = host.new_state()
        self.now = 1800000000

    def feed(self, *entries, answers=None):
        return monitor.ingest(self.cfg, self.state, list(entries), self.now, answers or {}, {})

    def test_bulk_release_only_touches_banned_addresses(self):
        pending = "192.0.2.44"
        self.cfg["rules"]["agh"]["limit"] = 5
        for ip, duration in ((CLIENT, "5m"), (OTHER, "forever")):
            stage(["ban", ip, duration], self.cfg, self.state, self.now, {})
        self.feed(*[("agh", pending, False, self.now)] * 4)
        self.state["login_notices"][pending] = self.now
        self.assertTrue(stage(["unban-all"], self.cfg, self.state, self.now, {}))
        self.assertFalse(rules.bans(self.cfg, self.state))
        self.assertEqual(self.state["failures"], {"agh/" + pending: [self.now] * 4})
        self.assertEqual(self.state["login_notices"], {pending: self.now})
        releases = [e["ip"] for e in self.state["events"] if e["action"] == "unban"]
        self.assertCountEqual(releases, [CLIENT, OTHER])
        snapshot = copy.deepcopy(self.state)
        self.assertFalse(stage(["unban-all"], self.cfg, self.state, self.now, {}))
        self.assertEqual(self.state, snapshot)
        self.feed(("agh", pending, False, self.now))
        self.assertIn(pending, rules.bans(self.cfg, self.state))

    def test_bulk_release_skips_expired_and_protected(self):
        stage(["ban", CLIENT, "2s"], self.cfg, self.state, self.now, {})
        stage(["ban", OTHER, "forever"], self.cfg, self.state, self.now, {})
        self.cfg["allow"] = [OTHER]
        stage(["unban-all"], self.cfg, self.state, self.now + 3, {})
        self.assertFalse(rules.bans(self.cfg, self.state))
        self.assertEqual([e["action"] for e in self.state["events"]], ["ban", "ban", "protected"])

    def test_whitelist_releases_are_recorded_and_not_reinstated(self):
        stage(["ban", CLIENT, "forever"], self.cfg, self.state, self.now, {})
        stage(["ban", OTHER, "5m"], self.cfg, self.state, self.now, {})
        stage(["allow", "add", DOMAIN], self.cfg, self.state, self.now + 1,
              {DOMAIN: [CLIENT, OTHER]})
        events = [e for e in self.state["events"] if e["action"] == "protected"]
        self.assertCountEqual([e["ip"] for e in events], [CLIENT, OTHER])
        stage(["allow", "remove", DOMAIN], self.cfg, self.state, self.now + 2, {})
        self.assertEqual(rules.bans(self.cfg, self.state), {})

    def test_ssh_login_notifies_without_exempting_the_source(self):
        self.cfg["notify"]["login"] = True
        accepted = events.parse_journal(dict(
            _EXE="/usr/lib/openssh/sshd-session", _UID="0",
            MESSAGE=f"Accepted publickey for root from {MAPPED} port 2222 ssh2"))
        messages = self.feed((*accepted, self.now), ("ssh", CLIENT, False, self.now))
        self.assertEqual([(m["ip"], m["action"]) for m in messages],
                         [(CLIENT, "login"), (CLIENT, "ban")])
        self.assertIn(CLIENT, rules.bans(self.cfg, self.state))

    def test_ssh_login_does_not_skip_or_release_other_service_bans(self):
        self.feed(("ssh", CLIENT, True, self.now))
        self.now += 1
        self.assertEqual(self.feed(("agh", CLIENT, False, self.now))[0]["action"], "ban")
        self.feed(("ssh", CLIENT, True, self.now))
        self.assertIn(CLIENT, rules.bans(self.cfg, self.state))

    def test_removed_manual_entry_is_not_kept_by_a_login(self):
        self.cfg["allow"] = [CLIENT]
        self.feed(("ssh", CLIENT, True, self.now), ("agh", CLIENT, False, self.now))
        self.assertNotIn(CLIENT, rules.bans(self.cfg, self.state))
        stage(["allow", "remove", CLIENT], self.cfg, self.state, self.now, {})
        self.assertEqual(self.feed(("agh", CLIENT, False, self.now))[0]["action"], "ban")

    def test_static_allowlist_and_ddns(self):
        self.cfg["allow"] = [CLIENT, "198.51.100.0/24", DOMAIN]
        protected = [CLIENT, "198.51.100.4", OTHER]
        remote = "203.0.113.8"
        failures = [("ssh", ip, False, self.now) for ip in [*protected, remote]]
        messages = self.feed(*failures, answers={DOMAIN: [OTHER]})
        self.assertEqual([m["ip"] for m in messages], [remote])
        self.assertEqual(list(rules.bans(self.cfg, self.state)), [remote])
        for ip in protected:
            with self.subTest(ip=ip), self.assertRaises(ValueError):
                stage(["ban", ip, "5m"], self.cfg, self.state, self.now, {})

    def test_local_address_needs_an_explicit_entry(self):
        local = "203.0.113.7"
        with patch.dict("os.environ", SSH_CONNECTION=f"{CLIENT} 2222 {local} 22"), \
             patch.object(host, "run", side_effect=AssertionError("unexpected host query")):
            stage(["allow", "add", local], self.cfg, self.state, self.now, {})
            self.assertFalse(self.feed(("agh", local, False, self.now)))
            stage(["allow", "remove", local], self.cfg, self.state, self.now, {})
            notices = self.feed(("agh", local, False, self.now), ("agh", CLIENT, False, self.now))
        self.assertCountEqual([m["ip"] for m in notices], [local, CLIENT])
        self.assertCountEqual(rules.bans(self.cfg, self.state), [local, CLIENT])

    def test_server_domain_follows_dns_even_when_ssh_still_has_the_old_address(self):
        old, new = "203.0.113.7", "203.0.113.8"
        self.cfg["allow"] = [DOMAIN]
        with patch.dict("os.environ", SSH_CONNECTION=f"{CLIENT} 2222 {old} 22"):
            self.assertFalse(self.feed(("agh", old, False, self.now), answers={DOMAIN: [old]}))
            self.now += 301
            notices = self.feed(("agh", old, False, self.now), ("agh", new, False, self.now),
                                answers={DOMAIN: [new]})
        self.assertEqual([m["ip"] for m in notices], [old])
        self.assertEqual(self.cfg["allow"], [DOMAIN])

    def test_mapped_network(self):
        self.cfg["allow"] = ["::ffff:c000:200/120", "192.0.2.0/24"]
        cfg = rules.validate(self.cfg)
        self.assertEqual(cfg["allow"], ["192.0.2.0/24"])
        self.assertFalse(self.feed(("agh", MAPPED, False, self.now)))
        self.assertFalse(self.feed(("agh", CLIENT, False, self.now)))
        self.assertTrue(stage(["allow", "remove", "::ffff:192.0.2.0/120"],
                              cfg, self.state, self.now, {}))
        self.assertFalse(cfg["allow"])

    def test_mapped_prefix_limits(self):
        self.assertEqual(rules.allow_value("::ffff:192.0.2.20/128"), CLIENT + "/32")
        for spelling in ("::ffff:0:0/96", "::ffff:0.0.0.0/96"):
            with self.assertRaises(ValueError):
                stage(["allow", "add", spelling], self.cfg, self.state, self.now, {})
        self.cfg["allow"] = ["::ffff:0:0/96"]
        cfg = rules.validate(self.cfg)
        self.assertFalse(rules.protected(CLIENT, rules.networks(cfg, self.state, self.now)[0]))
        stage(["allow", "remove", "::ffff:0:0/96"], cfg, self.state, self.now, {})
        self.assertFalse(cfg["allow"])

    def test_first_sync_only_resolves_domains_before_ingest(self):
        self.cfg["allow"] = ["198.51.100.1", "203.0.113.0/24", OTHER, DOMAIN]
        with patch.object(host, "resolve", return_value=[CLIENT]) as query:
            answers = monitor.initial_answers(self.cfg, self.state, self.now)
            query.assert_called_once_with(DOMAIN)
            self.assertFalse(self.feed(("ssh", CLIENT, False, self.now), answers=answers))
            self.assertEqual(monitor.initial_answers(self.cfg, self.state, self.now), {})
            self.assertEqual(query.call_count, 1)

    def test_expiry_and_unrelated_source_protection(self):
        self.cfg["allow"] = [DOMAIN]
        monitor.refresh(self.cfg, self.state, self.now, {DOMAIN: [CLIENT]})
        self.now += 1801
        nets, unresolved, resolved = rules.networks(self.cfg, self.state, self.now)
        self.assertFalse(nets)
        self.assertEqual(resolved, {DOMAIN: []})
        self.assertEqual(unresolved, [DOMAIN])
        with patch.object(host, "resolve", return_value=[]), redirect_stderr(io.StringIO()):
            answers = monitor.initial_answers(self.cfg, self.state, self.now)
            notices = self.feed(("ssh", OTHER, False, self.now), answers=answers)
        self.assertEqual(notices[0]["ip"], OTHER)
        self.assertEqual(rules.networks(self.cfg, self.state, self.now)[1], [DOMAIN])

    def test_short_dns_outage_preserves_good_answer(self):
        self.cfg["allow"] = [DOMAIN]
        monitor.refresh(self.cfg, self.state, self.now, {DOMAIN: [CLIENT]})
        self.now += 301
        with patch.object(host, "resolve", return_value=[]), redirect_stderr(io.StringIO()):
            answers = monitor.initial_answers(self.cfg, self.state, self.now)
            self.assertFalse(self.feed(("ssh", CLIENT, False, self.now), answers=answers))
        self.assertEqual(rules.networks(self.cfg, self.state, self.now)[1], [DOMAIN])

        self.assertEqual(rules.networks(self.cfg, self.state, self.now)[2], {DOMAIN: [CLIENT]})

    def test_saved_notification_defaults(self):
        self.cfg["notify"] = {"login": True, "ban": False}
        cfg = rules.validate(self.cfg)
        self.assertEqual(cfg["notify"], dict(login=True, ban=False, dedup=True, interval=1800))
        rules.change_setting(cfg, "notify", "dedup", "off")
        self.assertFalse(cfg["notify"]["dedup"])
        for text, seconds in (("5m", 300), ("1", 1), ("30d", 2592000)):
            rules.change_setting(cfg, "notify", "interval", text)
            self.assertEqual(cfg["notify"]["interval"], seconds)

    def test_notice_interval_bounds(self):
        for text in ("0", "31d", "forever", "-5m", "1.5s"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                rules.change_setting(copy.deepcopy(self.cfg), "notify", "interval", text)
        for invalid in (0, 2592001, True, "300", None):
            with self.subTest(value=invalid), self.assertRaises(ValueError):
                cfg = copy.deepcopy(self.cfg)
                cfg["notify"]["interval"] = invalid
                rules.validate(cfg)


if __name__ == "__main__":
    unittest.main()
