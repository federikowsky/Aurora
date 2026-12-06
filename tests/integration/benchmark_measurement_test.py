import importlib.util
from pathlib import Path
import unittest
import os
import select
import socket
import sys
from contextlib import ExitStack

spec = importlib.util.spec_from_file_location('measurement', Path(__file__).resolve().parents[2] / 'benchmarks/compare_admission.py')
measurement = importlib.util.module_from_spec(spec)
spec.loader.exec_module(measurement)
RAW = '100 requests in 5.0s\nRequests/sec: 20.0\np50_us=1.0 p95_us=2.0 p99_us=3.0 p999_us=4.0\n'

class MeasurementTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux") and Path("/proc/self/fdinfo").exists(),
                         "Linux epoll fdinfo is required")
    def test_observe_listener_collocation_without_instrumenting_the_server(self):
        with ExitStack() as stack:
            a, b = [stack.enter_context(socket.socket()) for _ in range(2)]
            for listener in (a, b):
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            a.bind(("127.0.0.1", 0))
            b.bind(a.getsockname())
            for listener in (a, b):
                listener.listen(1)
            first, second = [stack.enter_context(select.epoll()) for _ in range(2)]
            first.register(a, select.EPOLLIN)
            first.register(b, select.EPOLLIN)
            port = a.getsockname()[1]
            shared = measurement.listener_pollsets(os.getpid(), port)
            self.assertTrue(shared["complete"])
            self.assertEqual(list(map(len, shared["epoll_sets"])), [2])
            first.unregister(b)
            second.register(b, select.EPOLLIN)
            split = measurement.listener_pollsets(os.getpid(), port)
            self.assertTrue(split["complete"])
            self.assertEqual(sorted(map(len, split["epoll_sets"])), [1, 1])

    def test_errors_are_ineligible(self):
        for error in ['Non-2xx or 3xx responses: 100', 'Socket errors: connect 0, read 1, write 0, timeout 0']:
            result = measurement.parse_wrk(RAW + error)
            self.assertIs(result.get('eligible'), False)
            self.assertTrue(result['errors'])

    def test_all_percentiles_are_required(self):
        with self.assertRaises(ValueError):
            measurement.parse_wrk(RAW.replace('p999_us=4.0', ''))

    def test_complete_clean_output_is_eligible(self):
        result = measurement.parse_wrk(RAW)
        self.assertIs(result.get('eligible'), True)
        self.assertEqual(result['requests'], 100)
        self.assertEqual(result['p999'], 4)

if __name__ == '__main__':
    unittest.main()
