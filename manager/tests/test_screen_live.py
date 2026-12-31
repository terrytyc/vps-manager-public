"""Exercise the read-only live check against an isolated manager lock."""
import fcntl
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
live = runpy.run_path(str(ROOT / 'tests/screen-live.py'))


class NginxCheck(unittest.TestCase):
    def setUp(self):
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.lock = self.enterContext((folder / 'lock').open('wb'))
        self.enterContext(patch.dict(live['wait_idle'].__globals__, LOCK=self.lock.name))
        self.keys = []

    def page(self, key, *words, result=False, forbid=''):
        self.keys.append(key)
        frame = next(self.results) if result else "替换站点首页"
        live['validate_frame'](frame, len(self.keys), words, forbid)

    def test_timeout_then_retry(self):
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        code = '\n'.join((ROOT / name).read_text() for name in
                         ('core/runtime.sh', 'core/lock.sh', 'ui/site.sh'))
        code = code.replace(live["LOCK"], '"$test_lock"')
        code += '\ntest_lock=$1; nginx_check() { echo invoked; }; website_nginx_action nginx-2'
        busy = subprocess.run(['bash', '-c', code, '_', self.lock.name], capture_output=True, text=True)
        self.assertEqual(busy.returncode, 1)
        self.assertNotIn('invoked', busy.stdout)
        def results():
            yield busy.stderr + '操作未完成（退出码 1）'
            self.assertTrue(self.lock.closed)
            yield 'Nginx 配置校验通过。'
        self.results = results()
        with patch('time.sleep', side_effect=lambda _: self.lock.close()) as sleep:
            live['check_nginx'](self.page)
        sleep.assert_called_once()
        self.assertEqual(self.keys, [b'\x1b[B\r', b' ', b'2', b' '])

    def test_real_failure_is_not_retried(self):
        self.results = iter(['Nginx 配置校验 失败（1）\n操作未完成'])
        with self.assertRaisesRegex(RuntimeError, 'operation error'):
            live['check_nginx'](self.page)
        self.assertEqual(self.keys, [b'\x1b[B\r'])

    def test_retry_at_most_once(self):
        self.results = iter(['等待 3 秒后仍有维护或配置操作正在执行\n操作未完成',
                             '等待 3 秒后管理锁仍被占用\n操作未完成'])
        with self.assertRaises(live['ManagerBusy']):
            live['check_nginx'](self.page)
        self.assertEqual(self.keys, [b'\x1b[B\r', b' ', b'2'])

    def test_busy_wait_is_bounded(self):
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        with patch('time.monotonic', side_effect=[0, 60]), self.assertRaisesRegex(RuntimeError, 'still busy'):
            live['wait_idle']()

    def test_navigation_allows_only_the_overview_cache_to_refresh(self):
        import sys
        root = Path(self.lock.name).parent
        with patch.object(sys, 'argv', ['navigation.py', self.lock.name]):
            navigation = runpy.run_path(str(ROOT / 'tests/navigation.py'))
        manager = root / 'etc/xray/manager'
        manager.mkdir(parents=True)
        settings = manager / 'settings.json'
        settings.write_text('{}')
        cache = manager / 'overview.json'
        with patch.object(subprocess, 'check_output', return_value=b'active') as services:
            before = navigation['baseline'](root)
            cache.write_text('{}')
            self.assertEqual(before, navigation['baseline'](root))
            cache.write_text('{"generation":2}')
            self.assertEqual(before, navigation['baseline'](root))
            services.return_value = b'inactive'
            self.assertNotEqual(before, navigation['baseline'](root))
            services.return_value = b'active'
            settings.write_text('{"version":2}')
            self.assertNotEqual(before, navigation['baseline'](root))

    def test_navigation_waits_for_menu_and_retries_read_only_action_once(self):
        import sys
        folder = Path(self.lock.name).parent
        script = folder / 'mock-panel'
        with patch.object(sys, 'argv', ['navigation.py', str(script)]):
            script.touch()
            navigation = runpy.run_path(str(ROOT / 'tests/navigation.py'))
        cases = [
            ('busy', '4/1/2', 2, None),
            ('always', '4/1/2', 2, live['ManagerBusy']),
            ('failed', '4/1/2', 1, RuntimeError),
            ('moved', '4/1/2', 1, RuntimeError),
            ('busy', '4/1/3', 1, live['ManagerBusy']),
        ]
        for mode, route, count, error in cases:
            with self.subTest(mode=mode, route=route):
                script.write_text('mode=' + mode + r'''
i=0
while read -r key; do
    [[ $key == 2 ]] || exit 9
    ((i+=1))
    if [[ $mode == failed ]]; then echo 'Nginx 配置校验 失败（1）'
    elif [[ $i == 1 || $mode == always ]]; then
        echo '错误：等待 3 秒后管理锁仍被占用'
        echo '操作未完成'
        sleep .02
    else echo '配置校验通过'; fi
    [[ $mode == moved ]] || echo '替换站点首页'
    echo '  0  返回上一级'
done
''')
                p = navigation['Panel']()
                p.where = route
                try:
                    if error:
                        with self.assertRaises(error):
                            p.expect('替换站点首页', 2, '配置校验通过')
                    else:
                        p.expect('替换站点首页', 2, '配置校验通过')
                    self.assertEqual(p.steps, count)
                finally:
                    p.shutdown()
                    p.proc.stdin.close()
                    p.proc.stdout.close()
