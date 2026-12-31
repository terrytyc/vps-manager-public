"""Virtual time and synthetic resolver/TLS results. No external traffic."""
import asyncio
import runpy
import selectors
import signal
import socket
import ssl
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch


class EndpointTests(unittest.TestCase):
    tool = Path(__file__).resolve().parents[1] / 'tools/light_endpoint.py'
    ipv6 = '2606:4700:4700::1111'
    ipv4 = '1.1.1.1'
    server = '192.0.2.10'

    def setUp(self):
        self.now = 0.
        self.attempts = []
        self.active = self.peak = 0
        self.ctx = MagicMock()
        self.writer = MagicMock()
        self.tls = self.writer.get_extra_info.return_value
        self.tls.selected_alpn_protocol.return_value = 'h2'
        self.enterContext(patch('time.monotonic', side_effect=lambda: self.now))
        self.enterContext(patch.object(selectors.DefaultSelector, 'select', self.advance))
        self.open = self.enterContext(patch.object(asyncio, 'open_connection', side_effect=self.connect))
        self.resolve = self.enterContext(patch.object(socket, 'getaddrinfo'))
        self.enterContext(patch.object(ssl, 'create_default_context', return_value=self.ctx))
        self.enterContext(patch('subprocess.check_output', return_value=b'[]'))
        self.handler = self.enterContext(patch.object(signal, 'signal'))
        self.alarm = self.enterContext(patch.object(signal, 'alarm'))
        self.enterContext(patch.object(sys, 'argv', ['tool', 'check', self.server, 'target.example']))

    def advance(self, timeout=None):
        self.assertIsNotNone(timeout)
        self.now += timeout
        return []

    async def handshake(self, ip):
        pass

    async def connect(self, ip, port, **kw):
        self.attempts.append(ip)
        self.active += 1
        self.peak = max(self.peak, self.active)
        try:
            await self.handshake(ip)
            return None, self.writer
        finally:
            self.active -= 1

    def check(self, *ips):
        self.resolve.return_value = [
            (socket.AF_INET6 if ':' in ip else socket.AF_INET, socket.SOCK_STREAM, 6, '',
             (ip, 443, 0, 0) if ':' in ip else (ip, 443)) for ip in ips]
        runpy.run_path(str(self.tool))

    def test_dual_stack_fallback(self):
        async def stall(ip):
            if ip != self.ipv4:
                await asyncio.sleep(10)
        self.handshake = stall
        self.check(self.ipv6, self.ipv6, '2606:4700:4700::1001', self.ipv4)
        self.assertEqual(self.attempts, [self.ipv6, self.ipv4])
        self.assertEqual(self.now, .25)
        self.assertEqual(self.active, 0)
        self.alarm.assert_called_once_with(8)
        self.resolve.assert_called_once()
        self.assertEqual(self.ctx.minimum_version, ssl.TLSVersion.TLSv1_3)
        self.ctx.set_ecdh_curve.assert_called_once_with('X25519')
        self.ctx.set_alpn_protocols.assert_called_once_with(['h2'])
        self.open.assert_called_with(self.ipv4, 443, family=socket.AF_INET, proto=6,
                                     ssl=self.ctx, server_hostname='target.example')
        self.writer.transport.abort.assert_called_once()

    def test_h2_and_duplicate_addresses(self):
        self.tls.selected_alpn_protocol.side_effect = ['http/1.1', 'h2']
        self.check(self.ipv4, self.ipv4, '8.8.8.8')
        self.assertEqual(self.attempts, [self.ipv4, '8.8.8.8'])
        self.assertEqual(self.writer.transport.abort.call_count, 2)

    def test_connect_and_handshake_share_budget(self):
        async def slow(ip):
            await asyncio.sleep(3)
            await asyncio.sleep(3)
        self.handshake = slow
        with self.assertRaises(SystemExit):
            self.check(self.ipv4, self.ipv6)
        self.assertEqual(self.now, 5.25)
        self.assertEqual(self.active, 0)
        self.writer.transport.abort.assert_not_called()

    def test_many_answers_allow_a_normal_connection(self):
        async def normal(ip):
            await asyncio.sleep(1.2)
            await asyncio.sleep(.5)
        self.handshake = normal
        self.check(*(f'1.1.1.{i}' for i in range(1, 9)))
        self.assertEqual(len(self.attempts), 2)
        self.assertAlmostEqual(self.now, 1.7)

    def test_slow_first_pair_does_not_starve_later_handshakes(self):
        ips = [f'1.1.1.{i}' for i in range(1, 9)]
        async def stalled_pair(ip):
            await asyncio.sleep(15 if ip in ips[:2] else .4)
            await asyncio.sleep(.4)
        self.handshake = stalled_pair
        self.check(*ips)
        self.assertAlmostEqual(self.now, 2.8)
        self.assertEqual(self.attempts[:3], ips[:3])
        self.assertEqual(self.peak, 2)
        self.assertEqual(self.active, 0)

    def test_many_timeouts_cannot_extend_deadline(self):
        def resolve(*args, **kwargs):
            self.now += 1.5
            return self.resolve.return_value
        self.handshake = lambda ip: asyncio.sleep(20)
        self.resolve.side_effect = resolve
        with self.assertRaises(SystemExit):
            self.check(*(f'1.1.1.{i}' for i in range(1, 9)), self.ipv6)
        self.assertEqual(self.attempts[:2], [self.ipv4, self.ipv6])
        self.assertEqual(self.now, 8)
        self.assertEqual(len(self.attempts), 9)
        self.assertEqual(self.peak, 2)
        self.assertEqual(self.active, 0)
        self.alarm.assert_called_once_with(8)

    def test_slow_resolution_leaves_time_for_second_address(self):
        def resolve(*args, **kwargs):
            self.now += 7.77
            return self.resolve.return_value

        self.resolve.side_effect = resolve
        self.handshake = lambda ip: asyncio.sleep(.03 if ip == self.ipv4 else 20)
        self.check(self.ipv6, self.ipv4)
        self.assertEqual(self.attempts, [self.ipv6, self.ipv4])
        self.assertLess(self.now, 8)
        self.assertEqual(self.active, 0)

    def test_slow_resolution_and_mixed_failures(self):
        ips = [f'1.1.1.{i}' for i in range(1, 7)]
        def resolve(*args, **kwargs):
            self.now += 7.5
            return self.resolve.return_value

        async def probe(ip):
            if ip in (ips[0], ips[1], ips[3], ips[4]):
                raise ConnectionRefusedError
            await asyncio.sleep(.32 if ip == ips[-1] else 20)

        self.resolve.side_effect = resolve
        self.handshake = probe
        self.check(*ips)
        self.assertEqual(self.attempts, ips)
        self.assertAlmostEqual(self.now, 7.82)
        self.assertEqual(self.peak, 2)
        self.assertEqual(self.active, 0)

    def test_closed_transport_falls_back(self):
        self.writer.get_extra_info.side_effect = [None, self.tls]
        self.check(self.ipv6, self.ipv4)
        self.assertEqual(self.attempts, [self.ipv6, self.ipv4])
        self.assertEqual(self.writer.transport.abort.call_count, 2)

    def test_late_address_after_four_timeouts(self):
        ips = [f'1.1.1.{i}' for i in range(1, 6)]
        self.handshake = lambda ip: asyncio.sleep(.15 if ip == ips[-1] else 20)
        self.check(*ips)
        self.assertEqual(self.attempts, ips)
        self.assertLess(self.now, 8)
        self.writer.transport.abort.assert_called_once()

    def test_failed_handshakes_do_not_pass(self):
        self.open.side_effect = ssl.SSLCertVerificationError()
        with self.assertRaises(SystemExit):
            self.check(self.ipv4, self.ipv6)
        self.assertEqual(self.open.call_count, 2)

    def test_validate_all_answers_before_connect(self):
        for ip in (self.server, '127.0.0.1', '::1', '10.0.0.1'):
            with self.assertRaises(SystemExit):
                self.check(self.ipv4, ip)
        self.open.assert_not_called()

    def test_global_alarm_stops_fallback(self):
        def expire(*args, **kwargs):
            self.handler.call_args.args[1]()
        self.resolve.side_effect = expire
        with self.assertRaisesRegex(SystemExit, '超时'):
            self.check(self.ipv4, self.ipv6)
        self.open.assert_not_called()
