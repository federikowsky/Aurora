#!/usr/bin/env python3
"""Exercise App middleware semantics over a real HTTP/1.1 socket."""

from __future__ import annotations

import contextlib
from http.client import HTTPConnection
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


def wait_for(predicate, message: str) -> None:
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError(message)


@contextlib.contextmanager
def server(binary: str, workers: int):
    with tempfile.TemporaryDirectory(prefix="aurora-middleware-") as tmp:
        directory = Path(tmp)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        with (directory / "server.log").open("wb") as log:
            process = subprocess.Popen(
                [binary, str(port), tmp, str(workers)], stdout=log, stderr=log
            )
            try:
                def ready() -> bool:
                    if process.poll() is not None:
                        raise AssertionError(f"startup exit {process.returncode}")
                    try:
                        with socket.create_connection(("127.0.0.1", port), 0.1):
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
                assert (directory / "stopped").exists(), "App.listen() did not return"


def request(port: int, method: str, path: str, extra: str = "", payload: bytes | None = None) -> tuple[int, dict[bytes, bytes], bytes]:
    with socket.create_connection(("127.0.0.1", port), 5) as peer:
        peer.settimeout(2)
        if payload is not None:
            extra += f"Content-Type: application/json\r\nContent-Length: {len(payload)}\r\n"
        peer.sendall(
            f"{method} {path} HTTP/1.1\r\n"
            "Host: localhost\r\n"
            f"{extra}Connection: close\r\n\r\n".encode() + (payload or b"")
        )
        response = bytearray()
        while True:
            chunk = peer.recv(65_536)
            if not chunk:
                break
            response.extend(chunk)

    header_block, separator, body = bytes(response).partition(b"\r\n\r\n")
    assert separator, response
    lines = header_block.split(b"\r\n")
    status = int(lines[0].split()[1])
    headers: dict[bytes, bytes] = {}
    for line in lines[1:]:
        name, colon, value = line.partition(b":")
        assert colon, line
        headers[name.strip().lower()] = value.strip()
    return status, headers, body


def assert_global(headers: dict[bytes, bytes], order: bytes) -> None:
    assert headers.get(b"x-global-policy") == b"executed", headers
    assert headers.get(b"x-execution-order") == order, headers


def probe_validation(port: int) -> None:
    valid = b'{"name":"Ada"}'
    for outcome, payload, code, expected, ran in (
        ("ok", valid, 200, b"accepted", True),
        ("handled", valid, 418, b"handled", True),
        ("ok", b'{"name":"reserved"}', 409, b"reserved", False),
        ("unexpected", valid, 500, None, False),  # Fallback creates a fresh response.
    ):
        status, headers, body = request(port, "POST", "/validated/" + outcome, payload=payload)
        assert status == code, (outcome, status, body)
        if expected is None:
            assert json.loads(body) == {"error": "Internal Server Error"}, body
        else:
            assert body == expected, (outcome, body)
        assert (headers.get(b"x-endpoint") == b"ran") == ran, (outcome, headers)

    for payload, reason in (
        (b'{"count":2147483648}', "outside int range"),
        (b'{"count":-2147483649}', "outside int range"),
        (b"", "Request body is empty"),
        (b'{"name":1}', "must be string"),
        (br'{"name":"a\q"}', "Invalid JSON:"),
    ):
        status, headers, body = request(port, "POST", "/validated/ok", payload=payload)
        assert status == 400 and headers[b"content-type"] == b"application/json", (status, headers, body)
        error = json.loads(body)
        assert error["status"] == 400 and reason in error["error"], error
        assert b"x-endpoint" not in headers, headers

    for count in (1, 600):
        readings = list(range(17, 17 + count))
        payload = json.dumps(readings, separators=(",", ":")).encode()
        status, _, body = request(port, "POST", "/readings", payload=payload)
        assert (status, body) == (200, f"{readings[0]}:{sum(readings)}".encode()), (status, body)

    for count in (0, 1, 600):
        readings = list(range(-7, count - 7))
        body_in = json.dumps(readings, separators=(",", ":")).encode()
        status, _, body = request(port, "POST", "/typed-readings", payload=body_in)
        total = sum(i * value for i, value in enumerate(readings, 1))
        assert (status, body) == (200, f"{count}:{total}".encode()), (status, body)
    status, _, _ = request(port, "POST", "/typed-readings", payload=b'[1,2,"no"]')
    assert status == 422, status

    for payload, code, reason in (
        (b'{"name":"Ada"}', 200, b"7"),
        (b'{"count":2147483647}', 200, b"2147483647"),
        (b'{"count":2147483648}', 422, b"count"),
        (b'{"count":"seven"}', 422, b"count"),
        (b'[]', 422, b"Expected object"),
    ):
        status, _, body = request(port, "POST", "/mapped", payload=payload)
        assert status == code, (status, body)
        assert (body == reason if code == 200 else reason in body), body


def probe_request_count(port: int) -> None:
    with contextlib.closing(HTTPConnection("127.0.0.1", port, timeout=2)) as conn:
        conn.connect()
        peer = conn.sock

        def get(target: str, expected_status: int) -> bytes:
            conn.request("GET", target)
            response = conn.getresponse()
            body = response.read()
            assert response.status == expected_status, (target, response.status, body)
            assert conn.sock is peer, "connection was not reused"
            return body

        before = int(get("/request-count", 200))
        get("/ok", 200)
        get("/missing", 404)
        get("/boom", 418)
        after = int(get("/request-count", 200))
        assert after == before + 4, (before, after)


def probe(port: int) -> None:
    status, headers, body = request(port, "GET", "/ok")
    assert (status, body) == (200, b"ok"), (status, headers, body)
    assert_global(headers, b"5")

    status, headers, body = request(port, "GET", "/missing")
    assert status == 404 and b"Not Found" in body, (status, headers, body)
    assert_global(headers, b"4")

    status, headers, body = request(port, "OPTIONS", "/missing", "Origin: https://example.org\r\n")
    assert (status, body) == (204, b""), (status, headers, body)
    assert headers.get(b"x-preflight-policy") == b"handled", headers
    assert_global(headers, b"4")

    status, headers, body = request(port, "GET", "/blocked")
    assert (status, body) == (401, b"blocked"), (status, headers, body)
    assert_global(headers, b"4")

    status, headers, body = request(port, "GET", "/users/42")
    assert (status, body) == (200, b"user"), (status, headers, body)
    assert headers.get(b"x-route-id") == b"42", headers
    assert_global(headers, b"5")

    status, headers, body = request(port, "GET", "/api/nested")
    assert (status, body) == (200, b"nested"), (status, headers, body)
    assert_global(headers, b"5")

    status, headers, body = request(port, "GET", "/boom")
    assert (status, body) == (418, b"handled"), (status, headers, body)
    assert headers.get(b"x-global-policy") == b"executed", headers
    assert b"x-execution-order" not in headers, headers

    role = "X-Probe-Role: admin\r\n"
    path = "/api/admin/items/42"
    cases = [
        ("GET", "/api/public", "", 200, b"public", b"G"),
        ("GET", path, "", 403, b"role required", b"GAD/A"),
        ("GET", path + "?v=1", role, 200, b"item:42", b"GABRH/R/B/A"),
        ("GET", "/api/admin/items/fixed", role, 200, b"item:fixed", b"GABRH/R/B/A"),
        ("POST", path, role, 200, b"item:42", b"GABH/B/A"),
        ("OPTIONS", path, role, 200, b"item:42", b"GABH/B/A"),
        ("DELETE", path, role, 404, None, b"G"),
        ("GET", "/api/admin/missing", "", 404, None, b"G"),
        ("OPTIONS", "/api/missing", "", 404, None, b"G"),
        ("GET", "/api/admin/error", role, 418, b"handled", b"GABE"),
        ("PATCH", "/direct/7", "", 200, b"item:7", b"GPH/P"),
    ]
    for method, target, extra, expected, payload, trace in cases:
        status, headers, body = request(port, method, target, extra)
        assert (status, headers.get(b"x-scopes")) == (expected, trace), (target, status, headers, body)
        assert body == payload if payload is not None else b"Not Found" in body
        assert headers.get(b"x-local-id") == (payload.removeprefix(b"item:") if trace == b"GABRH/R/B/A" else None)
    status, headers, body = request(port, "OPTIONS", path, "Origin: https://example.org\r\n")
    assert (status, body, headers.get(b"x-preflight-policy")) == (204, b"", b"handled")
    assert b"x-scopes" not in headers  # Earlier global short-circuit.


if __name__ == "__main__":
    binary = str(Path(sys.argv[1]).resolve())
    try:
        for workers in (1, 2):
            with server(binary, workers) as port:
                probe(port)
                probe_validation(port)
                probe_request_count(port)
            print(f"PASS socket contract (19 routing + 9 validation + 5 typed mapping + 4 typed-array + 2 retained-value cases + 5 request-count reads/requests, workers={workers})", flush=True)
    except (AssertionError, OSError) as error:
        print(f"FAIL middleware socket contract: {error!r}", flush=True)
        sys.exit(1)
