#!/usr/bin/env python3
"""Real bind failure, same-App retry, and stop during setup or from a worker."""
from pathlib import Path
import http.client
import os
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


def check_parked(proc):
    stat = Path("/proc") / str(proc.pid) / "stat"
    if not stat.exists():
        print("SKIP graceful drain CPU: Linux process ticks unavailable", flush=True)
        return
    def ticks():
        fields = stat.read_text().rsplit(")", 1)[1].split()
        return int(fields[11]) + int(fields[12])
    start = time.monotonic()
    before = ticks()
    time.sleep(.5)
    elapsed = time.monotonic() - start
    cpu = (ticks() - before) / os.sysconf("SC_CLK_TCK")
    assert cpu < .25 * elapsed, f"graceful wait used {cpu:.3f}s CPU / {elapsed:.3f}s"


def retire(binary, workers, mode):
    """Keep accepted sockets across stop and a second run of the same Server."""
    with tempfile.TemporaryDirectory() as tmp, socket.socket() as reservation:
        root = Path(tmp)
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
        reservation.close()
        graceful = mode == "retire-graceful"
        proc = subprocess.Popen([binary, str(port), str(workers), mode, tmp],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        clients = []

        def keep_alive():
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            clients.append(c)
            c.request("GET", "/")
            r = c.getresponse()
            assert (r.status, r.read()) == (200, b"ready") and c.sock is not None
            return c

        def retired(c, suffix):
            # Use this exact transport; HTTPConnection must never reconnect it.
            try:
                c.sock.sendall(suffix)
                data = c.sock.recv(80)
            except (ConnectionResetError, BrokenPipeError):
                return
            assert not data, f"retired socket received {data!r}"

        try:
            until(lambda: ready(port), proc, "first run")
            first = keep_alive()
            fragment = keep_alive()
            fragment.sock.sendall(b"GET /la")
            if graceful:
                admitted = keep_alive()
                admitted.request("GET", "/in-flight", headers={"Connection": "close"})
                until(lambda: (root / "in-flight").exists(), proc, "admitted handler")
            (root / "stop-first").touch()
            if graceful:
                until(lambda: (root / "draining").exists(), proc, "drain started")
                retired(first, b"GET /late HTTP/1.1\r\nHost: localhost\r\n\r\n")
                retired(fragment, b"te HTTP/1.1\r\nHost: localhost\r\n\r\n")
                check_parked(proc)
                (root / "release").touch()
                r = admitted.getresponse()
                assert (r.status, r.read()) == (200, b"ready")
            until(lambda: (root / "returned").exists(), proc, "first return")
            if mode == "retire-deadline":
                # Both accepted sockets are still quiet. Only the deadline ends this drain.
                assert int((root / "elapsed-ms").read_text()) >= 240
            if not graceful:
                retired(first, b"GET /late HTTP/1.1\r\nHost: localhost\r\n\r\n")
            (root / "restart").touch()
            until(lambda: ready(port), proc, "second run")
            if not graceful:
                retired(fragment, b"te HTTP/1.1\r\nHost: localhost\r\n\r\n")
            (root / "stop-second").touch()
            output = proc.communicate(timeout=6)[0]
            expected = 6 if graceful else 4
            assert proc.returncode == 0 and f"RETIRED {expected}\n".encode() in output, output
        finally:
            for c in clients:
                c.close()
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
    print(f"PASS listener retirement workers={workers} mode={mode}", flush=True)


for count in (1, 2):
    for scenario in ("early", "timer", "retry", "drain"):
        probe(str(Path(sys.argv[1]).resolve()), count, scenario)
    for mode in ("retire", "retire-graceful", "retire-deadline"):
        retire(str(Path(sys.argv[1]).resolve()), count, mode)
