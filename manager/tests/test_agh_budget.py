"""Check the real DNS client's cumulative socket budget with a virtual clock."""
import os
from pathlib import Path
import runpy
import socket
import sys
import time
import unittest
from unittest.mock import patch


class QueryDeadline(unittest.TestCase):
    def exercise(self, deadline, expected):
        tool = Path(__file__).resolve().parents[1] / 'tools/agh_lookup.py'
        delays = []
        clock = [100.]

        class Stream:
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                pass

            def settimeout(self, remaining):
                delays.append(remaining)

            def sendall(self, data):
                clock[0] += .25

            def recv(self, count):
                clock[0] += .5
                return b'\x10'  # Length and body each arrive one byte at a time.

        def connect(address, timeout):
            delays.append(timeout)
            clock[0] += .25
            return Stream()

        with patch.object(sys, 'argv', ['client', '127.0.0.1 53335', 'app.example', 'health']), \
             patch.dict(os.environ, XRAY_AGH_DEADLINE_CS=deadline), \
             patch.object(time, 'clock_gettime', side_effect=lambda _: clock[0]), \
             patch.object(socket, 'create_connection', side_effect=connect), \
             self.assertRaisesRegex(SystemExit, '查询超时'):
            runpy.run_path(str(tool))
        self.assertEqual(delays, expected)

    def test_one_query_cannot_reset_its_deadline_between_reads(self):
        self.exercise('', [3, 2.75, 2.5, 2, 1.5, 1, .5])

    def test_last_query_only_gets_remaining_time(self):
        self.exercise('10100', [1, .75, .5])

    def test_no_connection_after_deadline(self):
        self.exercise('9999', [])
