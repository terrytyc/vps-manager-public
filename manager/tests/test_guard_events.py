"""Authentication log and login notice regressions. No host services or network."""
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch, Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from security import stage, events, monitor, rules, host

A, B = '192.0.2.12', '2001:db8::42'
UTC = 1798002000


class GuardEvents(unittest.TestCase):
    def setUp(self):
        self.cfg = rules.defaults()
        self.cfg.update(installed=True, mode='enforce')
        self.cfg['notify']['login'] = True
        self.state = host.new_state()
        self.now = UTC

    def feed(self, rows):
        return monitor.ingest(self.cfg, self.state, list(rows), self.now, {}, {})

    def login(self, ip=A, source="ssh"):
        return self.feed([(source, ip, True, self.now)])

    def alter(self, *args, **kw):
        return stage(list(args), self.cfg, self.state, self.now, {}, **kw)

    def test_fixed_window(self):
        self.assertEqual(len(self.login()), 1)
        self.now += 1799
        self.assertEqual(self.login(source="agh"), [])
        self.assertEqual(self.login(ip="::ffff:" + A), [])
        self.assertEqual(len(self.login(ip=B)), 1)
        self.state = json.loads(json.dumps(self.state))
        self.now += 1
        self.assertEqual(len(self.login()), 1)
        self.assertEqual(self.login(ip=B), [])
        self.assertEqual(len(self.state["events"]), 6)

    def test_switches(self):
        self.alter("set", "notify", "dedup", "off")
        self.assertEqual(len(self.login()) + len(self.login()), 2)
        self.alter("set", "notify", "login", "off")
        self.assertEqual(self.login(), [])
        self.alter("set", "notify", "dedup", "on")
        self.alter("set", "notify", "login", "on")
        self.assertEqual(len(self.login()), 1)
        self.assertEqual(self.login(), [])
        self.alter("set", "notify", "interval", "2s")
        self.now += 2
        self.assertEqual(len(self.login()), 1)

    def test_dedup_does_not_change_auth_or_ban(self):
        self.login(source="agh")
        self.feed([("agh", A, False, self.now)] * 4)
        self.assertFalse(self.login(source="agh"))
        self.assertFalse(self.state["failures"])
        action = self.feed([("agh", A, False, self.now)] * 5)
        self.assertEqual(action[0]["action"], "ban")

    def test_change_mode_never_replays(self):
        self.state.update(last_us=self.now * 1000000 + 410000, seen=["first"])
        self.alter("observe")
        self.assertEqual(self.state["seen"], ["first"])
        cutoff = self.now * 1000000 + 833000
        self.alter("enable", cutover_us=cutoff)
        self.assertEqual(self.state["last_us"], cutoff)
        journal = object.__new__(events.Journal)
        journal.proc = Mock()
        journal.proc.poll.return_value = None
        journal.since, journal.chunk, journal.fd = 0, b"", -1
        rows = []
        for ts in (cutoff-2, cutoff+2):
            rows.append(json.dumps(dict(__CURSOR=str(ts), __REALTIME_TIMESTAMP=ts,
                        _UID="0", _EXE="/usr/sbin/sshd",
                        MESSAGE=f"Accepted publickey for user from {A} port 2222 ssh2")))
        with patch("os.read", return_value=("\n".join(rows)+"\n").encode()):
            self.assertEqual(len(journal.poll(self.state)), 1)
            self.assertEqual(journal.poll(self.state), [])

    def test_duration_edits_preserve_offsets_and_counts(self):
        self.state["files"]["nginx"] = dict(offset=198, id=["/var/log/nginx/access.log", 1, 3])
        self.cfg["rules"]["nginx"]["enabled"] = True
        self.state["failures"]["nginx/"+A] = [self.now]
        with patch("security.check_logs"):
            self.alter("set","nginx","duration","15m")
            self.assertIn("nginx/"+A, self.state["failures"])
            self.alter("set","nginx","limit","4")
            self.assertEqual(self.state["files"]["nginx"]["offset"], 198)
            self.alter("set","nginx","path","/var/log/nginx/new.log")
            self.assertNotIn("nginx", self.state["files"])

    def test_expired_ban(self):
        self.cfg["rules"]["agh"]["duration"] = 60
        self.assertEqual(self.feed([("agh", A, False, self.now - 91)] * 5), [])
        self.assertFalse(self.state["temporary"])
        self.assertFalse(self.state["events"])
        self.assertEqual(len(self.feed([("agh", A, False, self.now - 91)] * 4
                                      + [("agh", A, False, self.now)])), 1)

    def test_access_event_time(self):
        rule = self.cfg["rules"]["nginx"]
        rule["enabled"] = True
        def parse(s):
            line = f'{A} - - [{s}] "POST /login?lang=zh HTTP/2.0" 401 0 "-" "-"'
            return events.parse_line("nginx", line, rule)
        at = parse("23/Dec/2026:05:00:00 +0000")
        self.assertEqual(at, parse("23/Dec/2026:13:00:00 +0800"))
        self.assertIsNone(parse("31/Feb/2026:05:00:00 +0000"))
        self.now = at[3]
        samples = [parse(f"{day}/Dec/2026:05:00:00 +0000") for day in range(19,24)]
        with patch.object(monitor, "file_batch", return_value=samples):
            self.assertEqual(self.feed([]), [])
        self.assertEqual(self.state["failures"]["nginx/"+A], [self.now])
        with patch.object(monitor, "file_batch", return_value=[at] * 4):
            self.assertEqual(self.feed([])[0]["action"], "ban")

    def test_custom_timestamp(self):
        rule = self.cfg["rules"]["custom"]
        for value in ("invalid", False, 0, None):
            line = json.dumps(dict(ip=A, result="success", at=value))
            self.assertIsNone(events.parse_line("custom", line, rule))
        line = json.dumps(dict(ip=B, result="success", at=self.now))
        self.assertEqual(events.parse_line("custom", line, rule), ("custom", B, True, self.now))


if __name__ == "__main__":
    unittest.main()
