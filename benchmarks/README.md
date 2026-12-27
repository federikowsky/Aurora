# Measuring Aurora

These fixtures expose costs; they do not certify production readiness or competitive rank. Read the [engineering state](../docs/ENGINEERING_STATUS.md) before interpreting results. Exact source revision, dependency selections and correctness checks are required.

## Available commands

From the repository root:

```bash
dub build benchmarks/allocation_profile.d --single --compiler=ldc2 --build=release
./benchmarks/aurora_allocation_profile
dub build benchmarks/microbench.d --single --compiler=ldc2 --build=release
./benchmarks/aurora_microbench
dub build benchmarks/server.d --single --compiler=ldc2 --build=release
./benchmarks/aurora_benchmark
```

With that server running locally, `bash benchmarks/run.sh` uses wrk (4 threads, 100 connections, 10 seconds per path) or a different hey fallback. They are different configurations, not interchangeable scores. `wrk --latency -t4 -c100 -d10s http://localhost:8080/` adds the percentiles exposed by wrk; it does not by itself provide a complete p99.9/SLO assessment.

## Known measurement limits

| Fixture | What it measures | What it does not establish |
|---|---|---|
| allocation_profile.d | Selected D-GC bytes/op; 10,000 warm-up, 100,000 measured operations, GC disabled during measurement; includes the authoritative `HTTPResponse.buildInto` and routed no-I/O path | Native allocation, response-buffer allocation in the real server, total network request cost, ordinary GC pause behavior, error/logging/middleware paths |
| microbench.d | Router, Context, arena, low-level response builder, authoritative response serializer and routed no-I/O timings | Whole-framework efficiency; some loops lack consumed outputs or per-case warm-up, so inspect optimization before trusting tiny timings |
| server.d / run.sh | Plaintext, JSON and a delayed fixture over local HTTP | Default protection overhead (limits disabled); `/delay` uses blocking `Thread.sleep`, not asynchronous I/O |
| comparison/ | Historical competitor fixtures/results | Fair current comparison without frozen equivalent configurations and matching semantics |

Repeated clients against one server are not independent server forks. Restart/warm-up policy, client/server co-location and CPU contention must be recorded. Error responses and timeouts are not useful application throughput. Assertions, payload, route count, worker count and enabled protection/middleware are part of the configuration.

Before claiming a change: freeze command/workload/falsifier; record SHA and patch/dirty state, host/virtualization, OS/CPU/memory, compiler/runtime/build flags, duration/iterations, threads/connections, GC/profiler and raw output; repeat with dispersion; check held-out workloads and correctness. Use CPU/native allocation/RSS/scaling profiles only when their accounting is valid. Label different environments NON-COMPARABLE; retain unfavorable outcomes and failed measurements.

The old README's numbers are retained in [Git history](https://github.com/federikowsky/Aurora/blob/3416660672229179b947e54bf4bfb650309aa38e/benchmarks/README.md). They are not the current baseline. No benchmark exception permits incorrect framing, memory access or disabled security checks in the product.
## Explicit resource controls

The canonical server accepts `--workers=N` and `--in-flight=N`. Defaults remain
auto-detected workers and disabled in-flight admission. Use a worker count matching
the server CPU budget; these are ordinary `ServerConfig` settings, not alternative
benchmark-only dispatch paths. Report them alongside affinity/client resources.
`tests/integration/benchmark_config_probe.py` checks real startup, selected values,
response bytes and process exit; ordinary CI runs it on the release server.

## Admission A/A–A/B experiment (Linux)

`compare_admission.py BASE_BINARY CANDIDATE_BINARY WRK OUTPUT` uses two labels for
the identical baseline executable and one for the candidate, rotating order over
five blocks and three canonical routes. Defaults: disjoint server CPUs 0/1 and
client CPUs 2/3, two workers, two client threads, 100 connections, 2 s warm-up and
5 s measurement; `--limit=1000` exercises enabled admission. Pass explicit CPU
lists when these are unavailable. Both servers must support the resource options.

The script uses Linux affinity and `wait4`, not new framework instrumentation.
Calibrate CPU accounting first. Server CPU/request includes initialization, exact
byte controls, warm-up and shutdown; peak RSS includes all server memory. Neither
is a pure steady-state allocation metric. Errors are retained, not accepted as
useful throughput. Closed-loop latency is not an overload SLO. Compare only the
recorded compatible configurations, retaining A/A dispersion and adverse results.

## Endpoint policy cost

Use two worktrees and the same LDC/DUB and dependency selections. Copy `benchmarks/policy_cost.d` from the candidate into the baseline's `benchmarks/`. In each worktree run `dub build benchmarks/policy_cost.d --single --compiler=ldc2 --build=release`. Compare the resulting **separate** executables from the candidate, for example on Linux:

```sh
python3 benchmarks/compare_policy.py /path/base/benchmarks/aurora_policy_cost /path/candidate/benchmarks/aurora_policy_cost results-component --kind component
python3 benchmarks/compare_policy.py /path/base/benchmarks/aurora_policy_cost /path/candidate/benchmarks/aurora_policy_cost results-tcp --kind tcp
```

Pin disjoint CPU sets where available (e.g. `taskset -c 2-4 python3 ... --server-cpus 1`). A1/A2 run the same baseline binary and manual registration; M uses the candidate with the same manual registration; B uses group and route binding. The component parses identical input, matches routes, validates status, headers and body. Isolated chain rows use request-local integer storage without networking; setup includes 128 extra routes and import. D-GC bytes are from the measured thread, after warm-up and an explicit collection with automatic GC enabled. TCP uses a single worker and four persistent connections in a closed loop. Every response and graceful process exit is checked. Output contains individual component samples, latency observations, configuration and summary rows. Raw loopback time includes the client; do not turn noisy A/A differences into a throughput claim.

### Inline registration

To compare the public declarations in the same executable, apply the [registration fixture diff](evidence/2026-11-25-registration.diff) to a copy of `policy_cost.d`. Both paths use the same policies, endpoints, parser, response checks, executor and GC settings: `explicit` uses a standalone router, a composed handler and explicit inclusion; `inline` uses a group block and policies on the verb. Run from the repository root:

```sh
patch -o benchmarks/registration_cost.d benchmarks/policy_cost.d < benchmarks/evidence/2026-11-25-registration.diff
dub build benchmarks/registration_cost.d --single --compiler=ldc2 --build=release
for order in 'explicit inline' 'inline explicit' 'explicit inline' 'inline explicit' 'explicit inline' 'inline explicit'; do
  for mode in $order; do taskset -c 1 ./benchmarks/aurora_registration_cost "$mode" 60000 || exit 1; done
done
```

[All 96 rows](evidence/2026-11-25-registration.csv) are from six pairs on Linux 6.18.57 x86-64, AMD EPYC 9V74, affinity 0–8, LDC 1.42.0, DUB 1.41.0, release (`-O2 -release -enable-inlining`), one process and one measured thread on CPU 1, no socket or logging. CPU quota and physical isolation unverified. Each normal row has 6,000 warm-up and 60,000 checked operations. Setup has 3 warm-up and 20 measured constructions, each with 128 extra routes. D-GC accounting excludes native and stack memory. This comparison is not an HTTP throughput or tail-latency result.


### JSON validation boundary (29 November 2026)

[Harness](evidence/2026-11-29-validation.d) and [raw paired rows](evidence/2026-11-29-validation.csv). For the 29 November comparison copy the harness unchanged to `benchmarks/evidence/` in both the base `31130b69` and the validation candidate `3a5dec98` first. From each checkout build `dub build benchmarks/evidence/2026-11-29-validation.d --single --compiler=ldc2 --build=release`, verify that the external DUB selections agree, then run `./benchmarks/evidence/aurora_validation_cost` in six alternating base/candidate pairs. The archive also contains the original standalone consumer packaging and command records.

Each new process checks successful and wrong-type JSON with the same HTTP bytes and response. There are 1,000 warm-up and 10,000 measured iterations per row. GC is enabled; the thread allocation counter includes parsing/mapping and the checked in-memory response; native allocations, network, setup and logging are excluded. Nanoseconds are elapsed time for the row, not a latency percentile. Do not compare timings for responses that changed semantics.

### Idle listener CPU

The release canonical server can be checked with `python3 tests/integration/benchmark_config_probe.py ./benchmarks/aurora_benchmark`. The external probe verifies the response before and after the quiet interval and a bounded normal exit, for one and two configured workers. On Linux it reads process user + system ticks (all threads); CPU seconds / wall seconds can exceed one when two CPUs are active. A zero delta is below counter resolution.

The [6 December paired rows](evidence/2026-12-06-idle.csv) isolate listener polling versus waiting on a shared event. Compile both versions with the same LDC/DUB release command as the canonical server. For each of five fresh-process blocks and each worker count, alternate A/B then B/A. Use `taskset -c 0,1 ./benchmarks/aurora_benchmark --workers N --in-flight 0`, check `GET /` (200, `Hello, World!`, connection closed), settle for 0.35 s, sample `/proc/PID/stat` fields 14+15 around 1.5 s with no requests, check the response again, SIGINT, require exit 0. Convert using `getconf CLK_TCK`. This measures process CPU while idle, not power, tail latency, or throughput.

For the startup trade-off, compile the [pool construction fixture](evidence/2026-12-06-pool.d) on each source revision with the same single-file release options, then run each binary in five alternating fresh processes. It measures the constructing thread's D-GC bytes for 1,024 retained pools after 64 warmups, with a preallocated result array and GC disabled during that window. It excludes network, worker launch, native allocations and teardown. At one/two configured workers, polling used 176/224 B per constructed pool, the event version 320/368 B; [all samples](evidence/2026-12-06-pool.csv). This is a setup cost, not per-request allocation.

The Linux A/A–A/B harness also records which epoll sets contain the process's listening socket descriptors, after the byte control and before warm-up. Interpret the count only when `listener_pollsets.complete` is true and the expected number of listeners is present; missing procfs data is unknown. This observes socket registration, not per-request CPU affinity.

The same fixture was extended to include `Server` construction. The [three-revision setup rows](evidence/2026-12-06-runtime-setup.csv) name the source stage (#23, #24, #25), object kind, GC byte totals, collection count and executable SHA-256. Build the final fixture unchanged against all three source revisions; the dependency path alone must refer to the checkout being measured. The original pool-only fixture and output format are preserved [at the #24 merge](https://github.com/federikowsky/Aurora/blob/497c2d03b0b226b0ddea734869577166d7d08f4b/benchmarks/evidence/2026-12-06-pool.d).

The [JSON placement controls](evidence/2026-12-06-listener-placement.csv) were run with the admission harness restricted to `/json`, keeping A1/A2/B, affinity, checks, warm-up and measurement windows. One worker was pinned to CPU 0 (five blocks); two were pinned to CPUs 0,1 (five plus eight blocks). The client used CPUs 2,3. For the two-worker samples, read the listener fds and epoll `tfd` membership outside measured traffic. The current [harness](compare_admission.py) also records that snapshot on every route; absent/incomplete data means unknown. Compare within route and actual placement and keep A/A dispersion and subgroup counts visible.

## Typed JSON input and lifetime (13 December 2026)

The [mapping fixture](evidence/2026-12-13-json/mapping.d), [D-GC/timing rows](evidence/2026-12-13-json/mapping.csv), [verified-response wrk script](evidence/2026-12-13-json/verified.lua) and [socket rows](evidence/2026-12-13-json/socket.csv) cover valid typed **input**. The canonical GET `/json` emits JSON and measures a different workload. Native [FastjsonD controls](https://github.com/federikowsky/Fastjsond/tree/edc162ae372a2e9b78a0ce64e585520cd23d4cb4/benchmarks/evidence/2026-12-13) measure DOM ownership separately.

A1/A2 use `738f89d56a01f2b7952cedf796cd18510ce6d65d` with the candidate's **test fixture only**; B uses tree `0633f907975a5977bc0391e974f56841c9da433e` (PR #26). Copy the same dated driver into both checkouts. Build with LDC 1.42.0 and DUB in release mode. On Linux, run these from each checkout:

```sh
dub build benchmarks/evidence/2026-12-13-json/mapping.d --single --compiler=ldc2 --build=release
taskset -c 1 benchmarks/evidence/2026-12-13-json/aurora_typed_mapping_cost --DRT-gcopt=profile:1
dub build tests/integration/middleware_probe_server.d --single --compiler=ldc2 --build=release
taskset -c 0 tests/integration/aurora_middleware_probe_server 18080 /tmp 1
```

With the test server running, use wrk at `a211dd5a7050b1f9e8a9870b95513060e72ac4a0` on separate CPUs. For example:

```sh
taskset -c 2,3 wrk -t2 -c32 -d3s --latency -s benchmarks/evidence/2026-12-13-json/verified.lua http://127.0.0.1:18080/mapped -- mapped
```

Start a fresh server for each binary/route, check readiness with GET `/ok`, warm the same route for 1 s with the same command, measure for 3 s, then terminate with SIGINT and check its exit. Repeat for GET `/ok` (pass `ok` to Lua) and POST `/mapped` (pass `mapped`). Both the HTTP status and **every completed response body** must match; socket errors, timeouts, wrong bodies or missing callback counts invalidate the sample. Rotate A1/B/A2, B/A2/A1, A2/A1/B: the first series has three blocks, the independent repeat five. No control/candidate equivalence margin is established. Socket CPU and maximum RSS cover the entire server process, including warm-up and shutdown; they are repeated on both phase rows, not additive.

The D mapper uses 3,000 warm-up and 30,000 checked operations per case, five rotated blocks, D-GC enabled, with collection before timing. `allocatedInCurrentThread` excludes native FastjsonD and socket traffic. Read-only text is now owned; the six-byte string in the fixture costs 16 D-GC B/op instead of borrowing the tape. Do not extrapolate to arbitrary payload sizes or to zero end-to-end allocations.

## Typed JSON arrays, 20 December 2026

[Component driver](evidence/2026-12-20-arrays/arrays.d), [rotation](evidence/2026-12-20-arrays/compare.py), [all final rows](evidence/2026-12-20-arrays/component.csv), [loopback driver](evidence/2026-12-20-arrays/http_cost.py), [response checks](evidence/2026-12-20-arrays/verify.lua), [all socket rows](evidence/2026-12-20-arrays/socket.csv). This compares **typed request input**. The admission workflow's canonical GET `/json` serves an output and is a control for a different path.

A1 and A2 are independent runs of the indexed mapper in Aurora `1ac71617b3c160164005e52c8a71c47eee1e275d`, B is the mapper here. Use the same FastjsonD [revision](https://github.com/federikowsky/Fastjsond/commit/3ccb67a279184e8b679e71cb30b53e705628d4ff) for both. The component used the same owner sources (PR head and merge have identical trees), GCC 14.2, LDC 1.42.0 and enabled D-GC on Linux x86-64. `fromJSON!(int[])` parses, converts and releases each document; every returned element and length is checked. Input preparation, warm-up, explicit pre-sample collection, report output and networking are outside the measured interval. The driver records all loop counts, collector counts and checksums. C++ new/new[] counters use [the owner bridge probe](https://github.com/federikowsky/Fastjsond/blob/3ccb67a279184e8b679e71cb30b53e705628d4ff/benchmarks/evidence/2026-12-20/count_new.cpp); use these binaries only for counts.

```sh
# Set FAST, BASE, CAND to absolute checkout paths; run from their shared parent.
DRV="$CAND/benchmarks/evidence/2026-12-20-arrays"
make -C "$FAST" -j2 CXX=c++ lib
c++ -O2 -c "$FAST/benchmarks/evidence/2026-12-20/count_new.cpp" -o count_new.o
for src in "$BASE" "$CAND"; do
  ldc2 -O2 -release -enable-inlining -i -I"$src/source" -I"$FAST/source" "$DRV/arrays.d" "$FAST/build/api.o" "$FAST/build/simdjson.o" -L-lstdc++ -of="$src/arr-cost"
  ldc2 -O2 -release -enable-inlining -d-version=CountNew -i -I"$src/source" -I"$FAST/source" "$DRV/arrays.d" "$FAST/build/api.o" "$FAST/build/simdjson.o" count_new.o -L-lstdc++ -L--wrap=_Znwm -L--wrap=_Znam -of="$src/arr-count"
done
python3 "$DRV/compare.py" "$BASE/arr-cost" "$CAND/arr-cost" "$BASE/arr-count" "$CAND/arr-count" 5
```

For HTTP, use the candidate's `tests/integration/middleware_probe_server.d` and both manifest/lock pins in **both** checkouts; change no mapper code in A. In each, run `dub build tests/integration/middleware_probe_server.d --single --compiler=ldc2 --build=release`. Build upstream wrk at `a211dd5a7050b1f9e8a9870b95513060e72ac4a0` with `make -j2 WITH_OPENSSL=/usr`. Then run:

```sh
python3 "$DRV/http_cost.py" "$BASE/tests/integration/aurora_middleware_probe_server" "$CAND/tests/integration/aurora_middleware_probe_server" /absolute/path/to/wrk out-http
```

The driver rotates three fresh one-worker server processes per block, five blocks; Linux server CPU 4, two wrk threads on CPUs 2,3, 16 keep-alive connections, 1 s warm-up and 2 s measurement per workload. For the control it checks the body of GET `/ok`; for POST `/typed-readings` it checks the status and the ordered weighted sum and length for every completed response. All transport errors and timeouts invalidate the sample. Percentiles are wrk per-window latencies, not a population-wide latency distribution. This short closed-loop experiment does not establish production tail behavior.

## Serving threads and listener placement, 20 December 2026

This Linux diagnostic counts the thread IDs on **correct, completed responses**, not just configured workers, open sockets or runnable threads. A [test-only patch](evidence/2026-12-20-placement/thread-header.patch) keeps the canonical JSON body, binds loopback and adds a header with the Linux TID, cached once per thread. Apply it only to a disposable checkout of Aurora `441080bf782c88b242e5edc75a852258b7d88aac` (same tree as measured head `5a9149394fb6f6718fee5b62fec66f09de75d3aa`). The header, client verification and extra bytes alter the workload. Do not compare its rates to an uninstrumented server or infer a scheduler fix.

The [driver](evidence/2026-12-20-placement/measure.py) reuses the existing listener-fd/epoll observer and teardown checks. The [wrk script](evidence/2026-12-20-placement/thread.lua) counts each TID and validates the exact reference body and status for every response. [18 raw process rows](evidence/2026-12-20-placement/placement.jsonl) include before/after membership, all per-thread CPU tick deltas, per-TID response counts, checked/errors, p50/p95/p99/p99.9 and server exit. Six rotating blocks, 1/2/4 configured workers, same binary and same CPU allowance 3–6; fresh server per setting, clients on 1,2, 32 persistent connections, 1 s warm-up and 2 s measured. Linux clock ticks were 100 Hz. Thread CPU ticks bracket the wrk process, slightly wider than its internal measurement interval.

To reproduce, set `SRC` to an absolute disposable checkout of the product revision above, `EV` to an absolute copy of this dated evidence directory, and `WRK` to wrk at `a211dd5a7050b1f9e8a9870b95513060e72ac4a0`. Use LDC 1.42.0 and DUB 1.41.0. The original build used `dub build benchmarks/server.d --single --compiler=ldc2 --build=release`. A standalone DUB invocation can select new transitive versions over time. The replay manifest and lock below pin the measured graph, including eventcore 0.9.41; its resolved dependency graph and release link were independently checked. The package name and build path can change binary bytes.

```sh
git -C "$SRC" apply --check "$EV/thread-header.patch"
git -C "$SRC" apply "$EV/thread-header.patch"
REPLAY="$SRC/benchmarks/evidence/2026-12-20-placement/replay"
mkdir -p "$REPLAY"
cp "$EV/replay/dub.json" "$EV/replay/dub.selections.json" "$REPLAY/"
cp "$SRC/benchmarks/server.d" "$REPLAY/server.d"
dub build --root="$REPLAY" --compiler=ldc2 --build=release
cp "$REPLAY/placement-replay" "$SRC/benchmarks/aurora_benchmark"
python3 "$EV/measure.py" "$SRC" "$WRK" results-placement
```

Use a new empty output directory and keep port 8080 free. An incomplete listener map is unknown, not zero. Agreement of observed counts does not identify which epoll fd belongs to which TID, new-connection routing by the kernel, or behavior under open-loop load.

## Listener shutdown, connection retirement and placement (27 December 2026)

This is a dated experiment. [Raw observations, binaries' fingerprints and drivers](evidence/2026-12-27/) distinguish three product revisions: baseline `fc353de44cc22348ceadfb3912998dc726b44bef`; admission after #29 `03deb3e4337ebd347c1b6b95de1aef4a0860253d`; event wait after #30 `e49738ecdb501b4b6bba5df2fe367d7b4a9ae70d` (public candidate). The per-instance worker-pool patch is a **rejected experiment**, based on the first revision. Product equivalents are identified by Git tree; drivers are identical within each paired experiment. The checked HTTP binaries for the two experiments were rebuilt independently. Do not compare their stages across studies.

Setup: Linux with procfs, Python 3, taskset, LDC 1.42.0 and DUB 1.41.0, complete standalone dependency lock from [the previous replay](evidence/2026-12-20-placement/replay/dub.selections.json). The original container had AMD EPYC 9V74, CPUs 0–8 in affinity, 100 ticks/s, 10,206,448 KiB visible RAM, Debian 13.7, kernel 6.18.64, glibc 2.41. CPU/memory quotas and physical isolation unknown. wrk was built from `a211dd5a7050b1f9e8a9870b95513060e72ac4a0` with its standard local build. Paths below assume the repository root, an empty temporary directory and a built wrk executable in `WRK`. Use a free loopback port 8080 for the throughput drivers; run them separately.

```bash
E="$PWD/benchmarks/evidence/2026-12-27"
D="$(mktemp -d)"
git worktree add --detach "$D/pre" fc353de44cc22348ceadfb3912998dc726b44bef
git worktree add --detach "$D/admit" 03deb3e4337ebd347c1b6b95de1aef4a0860253d
git worktree add --detach "$D/park" e49738ecdb501b4b6bba5df2fe367d7b4a9ae70d
for s in pre admit park; do
  python3 "$E/replay.py" "$D/$s" "$D/$s/benchmarks/server.d" "$D/bench-$s"
done
python3 "$E/checked-http.py" "$D/pre" "$D/bench-pre/placement-replay" "$D/bench-admit/placement-replay" "$WRK" "$D/throughput"
python3 "$E/checked-http.py" "$D/admit" "$D/bench-admit/placement-replay" "$D/bench-park/placement-replay" "$WRK" "$D/churn" churn

for s in pre admit; do
  python3 "$E/replay.py" "$D/$s" "$E/alloc-http.d" "$D/alloc-$s"
  python3 "$E/replay.py" "$D/$s" "$E/isolation_probe_server.d" "$D/multi-$s"
done
python3 "$E/alloc-http.py" "$D/alloc-pre/placement-replay" "$D/alloc-admit/placement-replay" "$D/alloc"
python3 "$E/isolation.py" "$D/pre" "$D/multi-pre/placement-replay" "$D/multi-admit/placement-replay"
for s in admit park; do
  python3 "$E/replay.py" "$D/$s" "$D/park/tests/integration/listener_lifecycle_probe_server.d" "$D/drain-$s"
done
python3 "$E/drain-window.py" "$D/park" "$D/drain-admit/placement-replay" "$D/drain-park/placement-replay" "$D/drain.jsonl"
```

The two-App diagnostic starts two blocking control threads, with 2 and 1 configured listeners and one pre-initialized process-pool thread. It records actual handler thread IDs on 32 fresh connections per endpoint, maps listener FDs to epoll sets, retries an occupied bind, and stops A with B running and a quiet connection retained. Evaluate peer outcome **and** runtime diagnostics, not only exit code. The optional pool experiment is reproducible in a separate baseline worktree by running `gzip -dc "$E/placement-prototype.patch.gz" | git -C "$D/experimental" apply -` (where `experimental` is a fresh baseline worktree) and building the same two-App probe there. It is not a production patch.

The two useful-throughput experiments each rotate A1/B/A2 across five blocks. Both baseline labels run the same binary. Server: one worker, CPU 3, in-flight cap disabled. wrk: CPU 1,2, 2 threads/32 persistent connections, 1 s warm + 2 s measured; close-after-every-GET uses CPU 1, 1 thread/1 connection. Lua checks every status and body in both phases. Each row includes the six error counters, all four percentiles, CPU seconds and peak RSS for the **whole server lifetime**. The registration/setup observations build the [existing probe](evidence/2026-12-06-pool.d). TCP allocation uses one fresh process per stage, GC on, one retained checked connection; setup/teardown, native heap and client are outside the serving-thread window. The separate shutdown study keeps one legitimate handler suspended; measure the entire process before/during graceful stop (~0.65 s each), release it, require a correct response, restart the same Server, and require exit zero. Raw per-process JSON includes elapsed nanoseconds and OS ticks. The scorecard owns interpretation and open boundaries.
