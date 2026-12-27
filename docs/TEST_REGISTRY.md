# Validation guide

The executable sources, DUB configurations and workflow at the checkout SHA define what runs. This guide records entry points and blind spots, not a manually maintained coverage percentage or test count. Results and revisions belong in [ENGINEERING_STATUS](ENGINEERING_STATUS.md).

## Ordinary validation

From the repository root with LDC 1.42.0, DUB and native C/C++ toolchain available:

```bash
git rev-parse HEAD
git status --porcelain=v1
dub build --compiler=ldc2
dub build --compiler=ldc2 --build=release
dub test --compiler=ldc2 --config=unittest
dub build tests/integration/protocol_probe_server.d --single --compiler=ldc2 --build=release
python3 tests/integration/http_framing_probe.py ./tests/integration/aurora_protocol_probe_server
```

The Python probe starts/stops its local fixture on port 8080. Ensure that port is free; it exercises fragmented Content-Length, pipelined ordering, fragmented chunked bodies, retirement headers, write timeout and the response boundary. Response checks cover custom-field preservation, framework-owned framing, connection close, HEAD body suppression on success and fallback error, 204/304 body suppression and ETag preservation. [Source](../tests/integration/http_framing_probe.py) is authoritative for assertions and timeouts.

`DUB_HOME` may select an isolated package cache without changing `HOME`. `--skip-registry=all` is an offline fallback only when all selected dependencies are already available; it is not proof of a clean installation. Preserve and report the selections file and exact dependency revisions.

## What CI covers

[ci.yml](../.github/workflows/ci.yml) runs debug/release builds, the unittest configuration, the release-active bounded-response contract, the documented minimal example build, the HTTP probe, microbenchmark and D-GC profiler, then uploads logs. It triggers on default configured `main` pushes, PRs targeting `main` and manual dispatch. Recheck actual default metadata if the branch changes; the workflow itself is currently hard-coded.

[validate-candidate.yml](../.github/workflows/validate-candidate.yml) accepts a candidate ref and records its checkout SHA. Its optional latency/NUMA/copy-budget hooks refer to files absent from this baseline, so skipped steps are not validations. It is not equivalent to ordinary CI.

Unit selection excludes `tests/stress/*`, `tests/realworld/*` and the standalone protocol server. Some integration-named modules only check API availability/state; others skip network checks when no server runs. “Modules passed” does not mean every scenario was exercised. Coverage is optional via `unittest-cov`; no current percentage is certified.

## Additional suites

- Listener lifecycle: build `tests/integration/listener_lifecycle_probe_server.d` with the usual single-file debug/release options and run `python3 tests/integration/listener_lifecycle_probe.py ./tests/integration/aurora_listener_lifecycle`. On loopback, one/two workers stop immediately in a setup hook on a reserved port, stop from a timer, report a real occupied-port bind failure, retry on the same App after release, stop from a worker handler, and finish a valid response while a worker requests graceful shutdown. The probe checks hook counts, process exit, response on retry and the reported endpoint. It also keeps real HTTP connections across two runs of the same low-level Server. A later request and a partially received request must not reach the handler after stop/restart; during a drain the previously admitted handler must still return its correct body. The probe checks the cumulative request total, a deadline with two parked peers, and a drain with admitted work still outstanding. Where Linux process ticks are available, the latter must use less than 0.25 of one CPU during a half-second wait.
- Idle listeners: `python3 tests/integration/benchmark_config_probe.py ./benchmarks/aurora_benchmark` checks the canonical server with one/two workers, a correct TCP response on each side of an idle interval, and normal shutdown. On Linux it reads process user+system ticks over 1.25 s; the coarse gate is <0.25 of one CPU. It does not measure throughput or energy.
- Admission: build `tests/integration/admission_probe_server.d` with the same single-file DUB options as the protocol fixture, then run `python3 tests/integration/http_admission_probe.py ./tests/integration/aurora_admission_probe_server`. CI runs debug/release. Twelve scenarios per build cover one/two workers, limits 0/1/2, bursts, exceptions, write-timeout cleanup, pipelining and keep-alive. Two-worker mode does not force socket placement on separate workers.

- WebSocket: build `tests/integration/websocket_probe_server.d` with `dub build tests/integration/websocket_probe_server.d --single --compiler=ldc2 --build=release` (or `--build=debug`), then run `python3 tests/integration/http_websocket_probe.py ./tests/integration/aurora_websocket_probe_server`. CI exercises both builds over a real socket: valid 101, masked echo and server close; a peer Close that must receive its reply and reach TCP EOF while the handler remains active; plus application HTTP 400 for non-GET, HTTP/1.0, malformed Base64 and the wrong decoded key length. Deferred post-handler ownership and exhaustive RFC 6455 coverage are outside this gate.

- [HTTP unit tests](../tests/unit/http) and [router tests](../tests/unit/web) cover selected malformed inputs, boundaries, precedence and backtracking. They do not establish full RFC compliance, fuzz coverage or concurrent mutation safety.
- [Stress tests](../tests/stress) and [realworld fixtures](../tests/realworld/README.md) are experimental and outside ordinary CI. Inspect their dependencies, server assumptions and resource costs before execution.
- [Benchmarks](../benchmarks/README.md) separate component cost, allocations and network measurements. They are not correctness or readiness substitutes.
- [Response capacity regressions](../tests/unit/http/response_buffer_test.d) are selected by ordinary unittest and also compiled/run standalone in release by CI. They use `enforce`, so checks survive `-release`.
- Low-level handler: build `tests/integration/simple_handler_probe_server.d` as a single-file package in debug or release, then run `python3 tests/integration/http_simple_handler_probe.py ./tests/integration/aurora_simple_handler_probe_server`. CI verifies a complete borrowed-writer response and public HTTP counter deltas at one/two workers: header/body limits (431/413), partial read deadline, premature EOF, idle timeout and an application-generated 500. Assertions run in the external client in debug and release; shutdown must return normally.
- App, group and route middleware: build `tests/integration/middleware_probe_server.d` in debug or release, then run `python3 tests/integration/http_middleware_probe.py ./tests/integration/aurora_middleware_probe_server`. The TCP fixture checks one/two workers, misses and explicit/unmatched OPTIONS, nested inline groups, ordered route policies, a direct App method, parsed parameters, method-specific policy, static-prefix backtracking, short-circuit, exception cleanup and graceful stop. Seven validation cases on the same fixture exercise valid input; callback, typed endpoint and unhandled failures; empty input, wrong field type and a parser diagnostic requiring JSON escaping. They assert actual HTTP status, response body and endpoint entry where observable. Five requests on one persistent connection check that the public App request count advances through successful, missing and throwing endpoints. Unit tests cover immutable policy membership, local paths for custom methods, failed definitions and conflicting mounts, duplicate registration and single-use continuations. For setup, runtime, D-GC and loopback controls see [the benchmark instructions](../benchmarks/README.md#endpoint-policy-cost).
- [HTTP response tests](../tests/unit/http/http_test.d) cover exact bounded sizing, framework-owned framing, HEAD/204 suppression, case-insensitive replacement and response-splitting rejection. The socket probe establishes the high-level runtime boundary; unit serialization alone is not an end-to-end guarantee.
- [Typed JSON mapping](../tests/unit/schema/json_test.d) checks absent/defaulted and present/invalid members, nested objects/arrays, numeric limits, and independent text storage. The existing middleware socket fixture also checks the explicit application mapping to 422 separately from middleware input errors (400), with debug/release and one/two workers. The [FastjsonD owner suite](https://github.com/federikowsky/Fastjsond/blob/3ccb67a279184e8b679e71cb30b53e705628d4ff/tests/native_test.d) covers overlapping documents, parser lifetime, complete member names and retained children from lookups and iteration. The `/readings` socket case checks the first reading and sum after walking 1 or 600 integers at one and two workers in debug/release. The typed-array gate also checks ordering, nested arrays, empty results and a late incompatible member; `/typed-readings` verifies a weighted sum or an application-selected 422. [Owner iteration failure fixture](https://github.com/federikowsky/Fastjsond/blob/3ccb67a279184e8b679e71cb30b53e705628d4ff/tests/fixtures/iterator_failure.d) distinguishes native setup failure from a successfully empty input.
- [HTTP request tests](../tests/unit/http/http_test.d) include the consumer boundary for two simultaneously live requests. Wire owns the underlying parser-lease tests, including non-LIFO release, moves, thread handoff, incomplete input and parse-error isolation.

For a new behavior fix, add the smallest meaningful executable contract test at the failing boundary, run it red then green, exercise relevant exit/error/reuse paths and link raw results. Test selection must follow risk and information gain, not historical suite size. Never report a timed-out, skipped or assertion-disabled run as a pass.

## Logger process lifecycle

CI builds `tests/fixtures/logger_lifecycle.d` directly with LDC in debug/release, then runs:

```bash
ldc2 -i -Isource tests/fixtures/logger_lifecycle.d -of=/tmp/aurora-logger-debug
python3 tests/integration/logger_lifecycle_probe.py /tmp/aurora-logger-debug
ldc2 -O2 -release -enable-inlining -i -Isource tests/fixtures/logger_lifecycle.d -of=/tmp/aurora-logger-release
python3 tests/integration/logger_lifecycle_probe.py /tmp/aurora-logger-release
```

Each build checks 50 separate processes per mode: unused, implicit teardown, explicit shutdown, and synchronized concurrent first access from eight threads. It checks actual exit status and final/worker output counts, not just in-process assertions. This does not cover abrupt termination, daemon application producers or concurrent reconfiguration/shutdown.
