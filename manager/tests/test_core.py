"""Local contracts for the command catalog, change planner and maintenance results.

All file paths are synthetic. The generated Bash snippets see stub functions only.
"""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from core import planner, registry, result
from tools import script_update


def bash(program, *args):
    return subprocess.check_output(
        ["/bin/bash", "--noprofile", "--norc", "-c", "set -eu\n" + program, "test", *args],
        text=True, cwd=ROOT, env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"},
    ).splitlines()


class RegistryTests(unittest.TestCase):
    def setUp(self):
        self.tables = registry.compile_tables()

    def test_menu_keys_labels_and_targets(self):
        names = ["组件安装与卸载", "Xray 管理", "DNS 管理", "站点管理", "系统维护", "备份与恢复", "安全防护"]
        program = 'ui_options() { printf "%s %s\\n" "$1" "$2"; }\n' + self.tables["menu_options"]
        self.assertEqual(bash(program), [f"{i} {s}" for i, s in enumerate(names, 1)])
        routes = ('ui_run() { echo "$1"; }\nfor i in {1..7}; do case "$i" in\n' +
                  self.tables["menu_routes"] + "\n esac; done")
        self.assertEqual(bash(routes), ["install_ui", "nodes_ui", "dns_admin_ui", "website_ui",
                                       "system_ui", "backups_ui", "guard_ui"])

    def test_command_scope_and_argument_ownership(self):
        cmds = {c.option: c for c in registry.COMMANDS}
        self.assertEqual(len(cmds), len(registry.COMMANDS))
        self.assertEqual({c.option for c in cmds.values() if c.scope == "public"}, {"help", "status"})
        # The ACME callback runs during daily maintenance and must never reacquire its lock.
        for name in ("reload-cert", "guard", "guard-notify"):
            self.assertEqual(cmds[name].scope, "direct")
        self.assertEqual(cmds["daily"].scope, "work")
        self.assertEqual({c.option for c in cmds.values() if c.scope == "deploy"}, {"deploy"})
        self.assertNotIn("--guard-notify", self.tables["usage"])
        self.assertIn("-h, --help", self.tables["usage"])
        self.assertEqual(set(self.tables["simple"].split("|")),
                         {"--" + c.option for c in cmds.values() if not c.arguments})
        routes = self.tables["dispatch"].splitlines()
        self.assertEqual(len(routes), len(cmds))
        for c in cmds.values():
            prefix = {"public": "", "direct": "cli_root; ", "work": "cli_work; ",
                      "deploy": "cli_work deploy; ",
                      "locked": "cli_work; lock_manager; ", "read": "cli_work; lock_manager read; "}[c.scope]
            self.assertIn(f"--{c.option}) {prefix}{c.handler} ;;", [line.strip() for line in routes])
        self.assertEqual(self.tables, registry.compile_tables())

    def test_duplicate_cli_registration_is_rejected(self):
        with patch.object(registry, "COMMANDS", registry.COMMANDS + registry.COMMANDS[:1]):
            with self.assertRaises((AssertionError, ValueError)):
                registry.compile_tables()

    def test_script_update_dispatch(self):
        program = """
cli_work() { echo work; }
script_update() { echo "script $*"; }
for option in --check-update --update-script; do
    case "$option" in
""" + self.tables["dispatch"] + """
    esac
done
"""
        self.assertEqual(bash(program), ["work", "script check", "work", "script apply"])

    def endpoints(self, ports):
        program = r"""
P_VIS=$1 P_REAL=$2 P_TLS=$3 REAL_PATH=/first TLS_PATH=/second/
inbound() { printf '%s\n' "$*"; }
""" + self.tables["inbounds"]
        return bash(program, *ports)

    def test_client_and_listener_order_match(self):
        expected = [
            "01_reality_vision_443 443 Reality_Vision_443 front",
            "02_reality_xhttp_443 18081 Reality_XHTTP_443 local /first",
            "03_tls_xhttp_443 18082 TLS_XHTTP_443 local /second/",
            "04_reality_vision_standalone 7413 Reality_Vision_Standalone vision",
            "05_reality_xhttp_standalone 7412 Reality_XHTTP_Standalone reality /first",
            "06_tls_xhttp_standalone 7411 TLS_XHTTP_Standalone tls /second/",
        ]
        self.assertEqual(self.endpoints(["7413", "7412", "7411"]), expected)
        self.assertEqual(self.endpoints(["0", "0", "0"]), expected[:3])
        self.assertEqual(self.endpoints(["0", "7412", "0"]), expected[:3] + [expected[4]])
        defaults = "P_VIS=7413 P_REAL=7412 P_TLS=7411 REAL_PATH=/first TLS_PATH=/second/\n"
        for key, values in {
            "external": ["443"] * 3 + ["7413", "7412", "7411"],
            "security": ["reality", "reality", "tls"] * 2,
            "network": ["tcp", "xhttp", "xhttp"] * 2,
            "name": [s.split()[2] for s in expected],
            "path": ["", "/first", "/second/"] * 2,
        }.items():
            with self.subTest(key=key):
                program = defaults + "a=" + self.tables[key] + '\nprintf "%s\\n" "${a[@]}"'
                self.assertEqual(bash(program), values)


class PlannerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="planner-")
        self.addCleanup(tmp.cleanup)
        self.live = Path(tmp.name) / "deployed"
        self.stage = Path(tmp.name) / "candidates"
        self.targets = {name: self.live / name for name in planner.FILES}
        for root in (self.live, self.stage):
            (root / "config").mkdir(parents=True)
            (root / "config" / "node.json").write_text('{"n":1}')
            for name in self.targets.keys() - {"config"}:
                (root / name).write_text(name + "\n")

    def plan(self, *, xray_active=True, nginx_active=True, **options):
        return planner.plan(self.stage, self.targets, xray_active=xray_active,
                            nginx_active=nginx_active, **options)

    def dispatch(self, paths=None):
        argv = [str(self.stage), "1", "1", "0", "0",
                *map(str, self.targets.values() if paths is None else paths)]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            planner.dispatch(argv)
        return output.getvalue()

    def test_noop_is_read_only(self):
        self.assertEqual(self.plan(), {"@xray": "keep", "@nginx": "keep", "@daemon": 0, "@backup": ""})
        self.assertEqual({p.name for p in self.stage.iterdir()}, set(self.targets))

    def test_single_resource_change_matrix(self):
        # The installer consumes this file order when binding paths from Bash.
        cases = {
            "config": ("xray", "restart", "keep", False),
            "settings.json": ("xray", "keep", "keep", False),
            "unit": ("xray", "restart", "keep", True),
            "rotate": ("xray", "keep", "keep", False),
            "site.conf": ("nginx", "keep", "reload", False),
            "bark.conf": ("nginx", "keep", "reload", False),
            "nginx.conf": ("nginx", "keep", "reload", False),
            "nginx-limit.conf": ("nginx", "keep", "keep", True),
            "nginx-rotate": ("nginx", "keep", "keep", False),
        }
        self.assertEqual(list(planner.FILES), list(cases))
        for key, (owner, xr, ng, daemon) in cases.items():
            with self.subTest(key=key):
                p = self.stage / key
                if key == "config":
                    p /= "node.json"
                original = p.read_bytes()
                try:
                    p.write_bytes(b"new")
                    state = self.plan()
                    self.assertEqual(state, {key: planner.FILES[key][0], "@backup": owner,
                                             "@xray": xr, "@nginx": ng, "@daemon": int(daemon)})
                finally:
                    p.write_bytes(original)

    def test_combined_changes_merge_actions_and_backup_owners(self):
        for name in ("unit", "settings.json", "site.conf", "bark.conf", "nginx-limit.conf"):
            (self.stage / name).write_text("replacement")
        existing = self.plan()
        self.assertEqual(existing["@daemon"], 1)
        self.assertEqual(existing["@backup"], "nginx xray")
        self.assertEqual((existing["@xray"], existing["@nginx"]), ("restart", "reload"))
        self.assertEqual(self.plan(new_nginx=True)["@nginx"], "restart")
        self.assertEqual(self.plan(new_nginx=True, force=True)["@nginx"], "restart")
        fresh = self.plan(xray_active=False, nginx_active=False, new_nginx=True)
        self.assertEqual((fresh["@xray"], fresh["@nginx"]), ("start", "start"))

    def test_force_actions_do_not_create_fictitious_changes(self):
        self.assertEqual(self.plan(force=True),
                         {"@xray": "restart", "@nginx": "reload", "@daemon": 0, "@backup": ""})
        self.assertEqual(self.plan(new_nginx=True)["@nginx"], "keep")
        self.assertEqual(self.plan(xray_active=False, force=True)["@xray"], "start")
        self.assertEqual(self.plan(nginx_active=False, force=True)["@nginx"], "start")

    def test_light_never_manages_a_site(self):
        with self.assertRaises(ValueError):
            self.plan(light=True)
        for name, (_, owner, _) in planner.FILES.items():
            if owner == "nginx":
                (self.stage / name).unlink()
        state = self.plan(light=True, nginx_active=False, force=True)
        self.assertEqual(state["@nginx"], "keep")
        self.assertEqual(state["@xray"], "restart")

    def test_required_and_optional_candidates(self):
        required = ("config", "site.conf", "settings.json")
        for key in self.targets.keys() - set(required):
            (self.stage / key).unlink()
        self.assertFalse(self.plan()["@backup"])
        for name in required:
            with self.subTest(name=name):
                path = self.stage / name
                hidden = self.stage / ".hidden"
                path.rename(hidden)
                with self.assertRaises(ValueError):
                    self.plan()
                hidden.rename(path)

    def test_absent_live_target_is_an_install(self):
        self.targets["settings.json"].unlink()
        state = self.plan()
        self.assertIn("settings.json", state)
        self.assertFalse(self.targets["settings.json"].exists())
        self.assertEqual(state["@backup"], "xray")

    def test_nested_names_and_content_are_compared(self):
        for root in (self.live, self.stage):
            folder = root / "config" / "sub"
            folder.mkdir()
            (folder / "a").write_text("one")
        self.assertNotIn("config", self.plan())
        (folder / "a").rename(folder / "b")
        self.assertIn("config", self.plan())
        (folder / "b").rename(folder / "a")
        (folder / "a").write_text("two")
        self.assertIn("config", self.plan())

    def test_dirty_paths_reject_links_and_special_files(self):
        for side in (self.live, self.stage):
            for name in ("site.conf", "config/node.json"):
                with self.subTest(side=side.name, name=name):
                    original = side / name
                    real = original.with_suffix(".real")
                    original.rename(real)
                    for link in (real, side / "missing"):
                        original.symlink_to(link)
                        with self.assertRaises(ValueError):
                            self.plan()
                        original.unlink()
                    os.mkfifo(original)
                    with self.assertRaises(ValueError):
                        self.plan()
                    original.unlink()
                    real.rename(original)

    def test_directory_symlink_rejected(self):
        path = self.stage / "config"
        dest = self.stage / "elsewhere"
        path.rename(dest)
        path.symlink_to(dest, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.plan()

    def test_plan_has_no_side_files_or_settings(self):
        marker = "CANARY-NOT-A-REAL-SECRET"
        data = json.dumps({"credential": marker})
        (self.stage / "settings.json").write_text(data)
        (self.stage / "config" / "node.json").write_text(data)
        preview = self.dispatch()
        self.assertNotIn(marker, preview + str(self.plan()))
        self.assertEqual(self.targets["settings.json"].read_text(), "settings.json\n")
        self.assertEqual({p.name for p in self.stage.iterdir()}, set(self.targets))
        rows = dict(l.split("\t") for l in preview.splitlines())
        self.assertEqual([rows[k] for k in ("@xray", "@nginx", "@daemon", "@backup")],
                         ["restart", "keep", "0", "xray"])

    def test_unrelated_stage_files_are_ignored(self):
        preview = self.dispatch()
        (self.stage / "validation.log").write_text("test")
        self.assertEqual(self.dispatch(), preview)

    def test_live_path_count(self):
        paths = list(self.targets.values())
        for bad in (paths[:-1], paths + [self.live / "extra"]):
            with self.assertRaises(ValueError):
                self.dispatch(paths=bad)


class ScriptUpdateTests(unittest.TestCase):
    def test_interrupted_guard_rolls_back_without_another_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target, policy = root / "script", root / "policy"
            target.write_bytes(b"old")
            policy.write_text('{"installed":true}')

            def guard(*args, **kwargs):
                if target.read_bytes() == b"new":
                    save.side_effect = OSError("disk full")
                    raise KeyboardInterrupt
                return subprocess.CompletedProcess(args, 0)

            with (
                patch.object(script_update, "save", wraps=script_update.save) as save,
                patch.object(subprocess, "run", side_effect=guard),
                contextlib.redirect_stdout(io.StringIO()),
                self.assertRaisesRegex(SystemExit, "已恢复旧脚本及防护"),
            ):
                script_update.commit(target, root / "bak", policy, root / "unit", b"old", b"new")
            self.assertEqual(target.read_bytes(), b"old")
            self.assertEqual([p.read_bytes() for p in (root / "bak").iterdir()], [b"old"])


class MaintenanceResults(unittest.TestCase):
    def render(self, raw):
        output = io.StringIO()
        with patch.object(sys, "stdin", io.TextIOWrapper(io.BytesIO(raw))), contextlib.redirect_stdout(output):
            result.render()
        return output.getvalue()

    def test_partial_outcomes_and_utf8_do_not_require_text_parsing(self):
        events = [
            ("xray", "version", "1 → 2"), ("geo", "failed", "规则下载失败，保留原文件"),
            ("os", "unchanged", "internal"), ("os", "unchanged", ""),
            ("agh", "updated", ""), ("cert", "changed", "已更换证书"),
            ("xray", "restart", "已重启 Xray"), ("backup", "note", "备份，保留换行\n第二行"),
        ]
        raw = "".join("\0".join(e) + "\0" for e in events).encode()
        lines = self.render(raw)
        self.assertNotIn("internal", lines)
        self.assertEqual(lines.count("无变化　系统"), 1)
        for text in ("【异常详情】", "规则下载失败，保留原文件", "Xray　1 → 2", "已更新　AdGuard Home",
                     "变更　已更换证书", "服务　已重启 Xray", "备份，保留换行\n第二行"):
            self.assertIn(text, lines)

    def test_incomplete_or_unknown_records_fail_closed(self):
        for data in (b"xray\0failed", b"xray\0failed\0", b"xray\0unknown\0foo\0"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                self.render(data)


if __name__ == "__main__":
    unittest.main()
