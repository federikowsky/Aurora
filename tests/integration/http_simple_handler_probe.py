#!/usr/bin/env python3
"""Check low-level responses and HTTP event counters through a real Server."""
import contextlib
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

from http_framing_probe import receive_response


def wait_for(predicate, message):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError(message)


@contextlib.contextmanager
def server(binary, workers):
    with tempfile.TemporaryDirectory(prefix="aurora-simple-handler-") as tmp:
        directory = Path(tmp)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        with (directory / "server.log").open("wb") as log:
            process = subprocess.Popen([binary, str(port), tmp, str(workers)], stdout=log, stderr=log)
            try:
                def ready():
                    if process.poll() is not None:
                        raise AssertionError(f"startup exit {process.returncode}")
                    try:
                        with socket.create_connection(("127.0.0.1", port), .1):
                            return True
                    except OSError:
                        return False

                wait_for(ready, "server did not start")
                yield port
            finally:
                (directory / "stop").touch()
                try:
                    code = process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                    raise AssertionError("stop did not terminate the server")
                assert code == 0, (code, (directory / "server.log").read_text())
                assert (directory / "stopped").exists(), "Server.run() did not return"


def request(port, raw, expected):
    with socket.create_connection(("127.0.0.1", port), timeout=5) as peer:
        peer.sendall(raw)
        response = receive_response(peer)
    header, body = response.split(b"\r\n\r\n", 1)
    assert int(header.split(b" ", 2)[1]) == expected, header
    return body


def get(path):
    return b"GET " + path + b" HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"


def probe(port, workers):
    assert request(port, get(b"/"), 200) == b"simple handler"

    def snapshot():
        return tuple(map(int, request(port, get(b"/stats"), 200).split()))

    previous = snapshot()
    failures = []

    def after(event, expected):
        nonlocal previous
        current = snapshot()
        delta = tuple(b - a for a, b in zip(previous, current))
        previous = current
        # The snapshot is itself a parsed request.
        if delta != expected:
            failures.append(f"{event}: {delta} != {expected}")
        print(f"workers={workers} {event}: {delta}", flush=True)

    def await_close(data=b"", *, half_close=False):
        with socket.create_connection(("127.0.0.1", port), timeout=5) as peer:
            if data:
                peer.sendall(data)
            if half_close:
                peer.shutdown(socket.SHUT_WR)
            assert peer.recv(1) == b"", "expected EOF without an HTTP response"

    request(port, b"GET / HTTP/1.1\r\nHost: localhost\r\nX-Note: " + b"a"*192 + b"\r\n\r\n", 431)
    after("header limit", (1, 1, 0, 0, 0))
    request(port, b"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello", 413)
    after("body limit", (1, 0, 1, 0, 0))
    partial = b"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nx"
    await_close(partial)
    after("partial read deadline", (1, 0, 0, 1, 0))
    await_close(partial, half_close=True)
    after("partial EOF", (1, 0, 0, 0, 1))
    await_close()
    after("idle deadline", (1, 0, 0, 0, 0))
    assert request(port, get(b"/error"), 500) == b"application response"
    after("application 500", (2, 0, 0, 0, 0))
    return failures


if __name__ == "__main__":
    binary = str(Path(sys.argv[1]).resolve())
    failures = []
    for workers in (1, 2):
        with server(binary, workers) as port:
            failures.extend(f"workers={workers} {f}" for f in probe(port, workers))
    if failures:
        raise AssertionError("; ".join(failures))
    print("PASS low-level response and HTTP event counters (1/2 workers)", flush=True)
