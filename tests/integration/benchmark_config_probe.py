#!/usr/bin/env python3
"""Check configured workers, process CPU at idle (Linux), TCP service and exit."""
from pathlib import Path
import http.client
import os
import signal
import subprocess
import sys
import time


def check_response():
    conn = http.client.HTTPConnection("127.0.0.1", 8080, timeout=1)
    try:
        conn.request("GET", "/", headers={"Connection": "close"})
        response = conn.getresponse()
        assert (response.status, response.read()) == (200, b"Hello, World!")
    finally:
        conn.close()


def cpu_seconds(pid):
    # /proc/PID/stat: after '(comm)' fields 14/15 are user/system CPU ticks.
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def probe(binary, workers):
    server = subprocess.Popen([binary, f"--workers={workers}", "--in-flight=17"],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        deadline = time.monotonic() + 6
        while True:
            if server.poll() is not None:
                raise AssertionError("server exited before readiness")
            try:
                check_response()
                break
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(.05)
        if sys.platform.startswith("linux"):
            time.sleep(.25)  # let startup and the readiness connection settle
            before = cpu_seconds(server.pid)
            start = time.monotonic()
            time.sleep(1.25)
            elapsed = time.monotonic() - start
            used = cpu_seconds(server.pid) - before
            print(f"workers={workers} process_cpu_s={used:.3f} idle_wall_s={elapsed:.3f}", flush=True)
            assert used / elapsed < .25, "idle listeners consumed >= 1/4 of one CPU"
        check_response()
    finally:
        if server.poll() is None:
            server.send_signal(signal.SIGINT)
        try:
            output, _ = server.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            server.kill()
            server.communicate()
            raise AssertionError("shutdown timeout")
    assert server.returncode == 0, output
    assert f"Workers: {workers}\n".encode() in output, output
    assert b"Max in-flight requests: 17\n" in output, output


for count in (1, 2):
    probe(str(Path(sys.argv[1]).resolve()), count)
print("PASS canonical configuration, idle listeners, HTTP responses and shutdown")
