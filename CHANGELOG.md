# Change history

## Unreleased

- Graceful shutdown parks while existing connections finish or its deadline expires.

- A stopped HTTP listener no longer dispatches late keep-alive requests, including when the same Server starts again. Work admitted before a graceful drain can still finish. No application changes are required.

- Declare related routes in `group(prefix, policy, define)` and register a method-specific rule as `put(path, policy, handler)`. Plain routes still take just path and handler. Standalone routers and precomposed handlers remain supported; stored verb references require an explicit delegate type. No extra match or hierarchy walk during requests. Keep App middleware on fallback/OPTIONS. Mount snapshots the child's effective routes without changing its prefix, and an incomplete static branch permits a parameter match. **Breaking configuration/continuation changes:** duplicate routes and conflicting capture names now throw at setup; router prefixes are read-only, the exposed child graph is removed, and `next` is synchronous, scoped and single-use. [Migration and ordering](docs/API.md#middleware-and-policies).

- Make `App.use` middleware wrap every request admitted to App dispatch, including the 404 fallback and unmatched `OPTIONS`, while preserving matched route parameters and deterministic `next()` order. Parser/framing failures and admission rejections remain outside this boundary. Remove the inert `Router.use` / `Router.middlewares` surface; migrate application-wide registrations to `App.use`. Add debug/release socket coverage for match, miss, preflight, short-circuit, subrouter and exception behavior.

- Validate WebSocket upgrades against the real HTTP method and version, and pin Aurora-WebSocket's 16-byte opening key validation. Non-GET, HTTP/1.0 and malformed keys no longer get a 101 response. The synchronous socket test runs in debug and release.
- Make `HTTPResponse` the authoritative buffered response contract. Preserve application fields end to end, derive framing from final state, enforce HEAD/1xx/204/205/304 body rules and reject response-splitting field syntax.
- Make `getHeaders()` read-only; callers mutating its map must use `setHeader` or `Context.header` so field validation cannot be bypassed.
- Remove duplicated default/framing fields from the per-request hash map. The minimal response lifecycle and routed no-I/O profile now measure 0 D-GC B/op in their stated preallocated scope; this is not an end-to-end zero-allocation claim.
- Extend the socket probe, unit suite and allocation/microbenchmark fixtures to exercise the response path actually used by the runtime.

- Select Wire `6c5965eb71dbe81a9abc74832bf7a8020835ae5b`, whose exclusive parser leases keep overlapping live `HTTPRequest` values independent while preserving sequential parser reuse. Add a consumer-level lifetime regression and document the remaining borrowed input-buffer contract.
- Hold Server-wide request admission through dispatch and response writing; roll back rejection before writing 503. Previously the configured limit was ineffective. Applications must size it as a total Server budget, not per-worker. Add debug/release socket regression coverage.
- Expose canonical benchmark worker/admission settings and collect controlled A/A–A/B evidence with process CPU, output checks and raw errors.

- Own the process-wide logger mutex and normal shutdown at module scope; join/drain the daemon before runtime finalization. Add debug/release process-exit and concurrent-first-access checks.

- Return immediately when `buildResponseInto` capacity is exhausted to prevent integer-wrap writes before an undersized output slice. Document partial-output semantics; test capacity, framing and ownership in debug/release.
- Run the bounded-response contract in release in CI, using the configured `DUB_HOME` directly.

- Consolidate product direction, explicit semantics and progressive control in `docs/NORTH_STAR.md`.
- Establish one current architecture, public-contract guide, validation guide and engineering state.
- Replace inaccurate readiness, package, API and performance claims with revision-qualified evidence and limitations.
- Retire the old linear plan/roadmap as current instructions; preserve their immutable Git history.
- Provide an executable single-file DUB recipe for the minimal example and build it in CI.
- Keep dependency selections during `make clean` and align `make test` with CI selection.

This is not a release announcement. No Aurora GitHub release/tag or supported semantic-version package is established by this change. The previous changelog used release labels and coverage/performance claims that were not backed by corresponding publication metadata.

The full earlier history is preserved [at the inspected baseline](https://github.com/federikowsky/Aurora/blob/3416660672229179b947e54bf4bfb650309aa38e/CHANGELOG.md). It records historical intent and claims, not current normative contracts. New release entries must link an actual tag/commit, tests, compatibility/migration information and evidence.
