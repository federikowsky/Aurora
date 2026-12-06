#!/usr/bin/env python3
"""Real bind failure, same-App retry, and stop during setup or from a worker."""
from pathlib import Path
import http.client
import socket
import subprocess
import sys
import tempfile
import time


def until(predicate, proc, name):
    deadline = time.monotonic() + 6
    while not predicate():
        if proc.poll() is not None or time.monotonic() >= deadline:
            raise AssertionError(f"{name}: exited early or timed out")
        time.sleep(.015)


def ready(port):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
    try:
        try:
            c.request("GET", "/")
            r = c.getresponse()
        except OSError:
            return False
        assert (r.status, r.read()) == (200, b"ready")
        return True
    finally:
        c.close()


def probe(binary, workers, mode):
    with tempfile.TemporaryDirectory() as tmp, socket.socket() as owner:
        root = Path(tmp)
        owner.bind(("127.0.0.1", 0))
        port = owner.getsockname()[1]
        if mode in ("retry", "early"):
            owner.listen(1)
        else:
            owner.close()
        proc = subprocess.Popen([binary, str(port), str(workers), mode, tmp],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        output = b""
        try:
            if mode == "retry":
                failure = root / "failure"
                until(failure.exists, proc, "bind failure")
                assert f"127.0.0.1:{port}" in failure.read_text(), failure.read_text()
                owner.close()
                (root / "retry").touch()
                until(lambda: ready(port), proc, "retry readiness")
                # Immediate stop may close the transport; the handler marker and
                # normal exit prove the worker notified the server's event loop.
                with socket.create_connection(("127.0.0.1", port), timeout=1) as c:
                    c.sendall(b"GET /stop HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
                    until(lambda: (root / "handler").exists(), proc, "worker stop")
            if mode == "drain":
                until(lambda: ready(port), proc, "drain readiness")
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
                try:
                    c.request("GET", "/drain", headers={"Connection": "close"})
                    r = c.getresponse()
                    assert (r.status, r.read()) == (200, b"ready")
                finally:
                    c.close()
            output = proc.communicate(timeout=6)[0]
            assert proc.returncode == 0, output
            want = b"RETURNED 2 2" if mode == "retry" else b"RETURNED 1 1"
            assert (b"DRAINED" if mode == "drain" else want) in output, output
        finally:
            if proc.poll() is None:
                proc.kill()
                output = proc.communicate()[0]
            if proc.returncode:
                sys.stderr.buffer.write(output)
    print(f"PASS listener lifecycle workers={workers} mode={mode}", flush=True)


for count in (1, 2):
    for scenario in ("early", "timer", "retry", "drain"):
        probe(str(Path(sys.argv[1]).resolve()), count, scenario)
