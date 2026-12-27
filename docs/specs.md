# Current architecture and ownership

Descriptive, not a future specification. Middleware scope and routing were checked on 24–25 November 2026; Wire parser leases remain selected at `6c5965eb71dbe81a9abc74832bf7a8020835ae5b`. Exact Aurora revisions, candidates and evidence boundaries are in [ENGINEERING_STATUS](ENGINEERING_STATUS.md). Code and selected dependencies at the checkout revision win over this map. Principles belong to [NORTH_STAR](NORTH_STAR.md); public behavior and caveats to [API](API.md).

## Request journey

1. [App](../source/aurora/app.d) collects routes, a global middleware pipeline, configuration, hooks and exception handlers. `listen()` constructs/configures `Server` and enters its runtime.
2. [Server](../source/aurora/runtime/server.d) uses vibe-core networking and tasks; [WorkerPool](../source/aurora/runtime/worker.d) manages the multi-listener worker path. Linux/FreeBSD code uses SO_REUSEPORT. A configured worker is a listener task: it does not reserve a dedicated OS thread. On Linux two live listeners have been observed on one epoll set and on two different sets. Other paths exist but are not a tested support promise.
3. Aurora retains a receive buffer, incrementally frames a complete HTTP message, checks framing/size boundaries and passes it to [Wire via HTTPRequest](../source/aurora/http/package.d). Residual pipelined bytes are retained. Framing and field parsing are distinct current responsibilities; duplication cost has not justified replacing either.
4. [Router](../source/aurora/web/router.d) matches method/path and extracts parameters. `handleWithRouter` creates a per-request `Context` and `HTTPResponse`, invokes request hooks, matches once, then runs the global App pipeline around either the selected handler or the 404 fallback. Parameters are available to middleware for matched routes.
5. [Context](../source/aurora/web/context.d) exposes borrowed request/response pointers, parameters, small storage and response/upgrade helpers. Domain work remains in the handler. JSON decoding, validation and serialization are explicit calls today, not an automatic typed-input pipeline.
6. `HTTPResponse` accumulates application output and is the authoritative buffered response representation. The runtime serializes it directly, preserving application fields while deriving framing and body suppression from status, request method and connection lifecycle.
7. The writer applies write deadlines; connection code decides keep-alive/retirement, compacts remaining input and cleans up. An admitted request holds its Server-wide reservation through dispatch and writing, releasing at iteration exit. Hijack has a separate ownership defect described in the state register.

Inline group definitions use a router with local paths, including explicit HTTP methods. After its callback succeeds the completed group is mounted under its prefix. Standalone routers still support explicit inclusion. Both use the same import of effective method/path leaves without retaining a graph of live routers. At configuration, a router binds its own policy outside each incoming handler; a bare router preserves delegate identity. On dispatch a hit already contains the final handler, with no scope lookup or per-request list merge. App and local policies use the same synchronous continuation executor. Configured scopes add wrapper calls and stack frames; stateful middleware and the work it requests can allocate. [Middleware contracts and migration](API.md#middleware-and-policies).

## Responsibility map

| Owner | Actual responsibility / boundary | Cost or unresolved contract |
|---|---|---|
| Aurora App/Router | Registration, selection, parameters, one App boundary and registration-time binding of group/leaf policies | Runtime trie child search; each matched leaf still contains a single handler |
| Aurora Server/WorkerPool | Connection lifecycle, message framing, dispatch, deadlines, admission, worker coordination | Server-wide request reservation; Server owns HTTP event counters; worker startup and shutdown remain separate lifecycle concerns |
| Wire | Native HTTP field parser and D request wrapper | Live wrappers own independent parsers; field views still borrow the caller's input buffer |
| Aurora HTTP/Context | Request conveniences, authoritative buffered response representation, per-request application access | Convenience accessors can copy/allocate; repeated response fields are not representable |
| Aurora low-level RequestHandler | Borrowed parsed request and borrowed `ref ResponseBuffer` for a complete immediate response | Legacy compatibility surface; response storage is allocated when written and cannot escape the call |
| FastjsonD | Native JSON document/value parsing used by Aurora's schema mapper | Aurora retains its own template serialization/mapping; separate std.json validation mapper also exists |
| Aurora schema/middleware | UDA validation, JSON mapping, middleware validation | Distinct error/default semantics, silent conversion failures and duplicate exception names |
| Aurora-WebSocket | Opening handshake, nonce validation, WebSocket frames and terminal stream close | Aurora supplies the parsed method and enforces HTTP/1.1 at its transport boundary. Asynchronous post-handler ownership and full protocol validation remain open |
| vibe-core / eventcore | Task/fiber scheduling and network/event services | Aurora adds worker coordination; no demonstrated reason yet to replace this stack |
| Phobos / D runtime | Standard facilities, atomics/threads, D-GC and runtime lifecycle | AOT compilation; GC and native allocation are separate accounting domains |
| C/C++ runtime / OS | Native dependency allocation, socket/kernel I/O | Native bytes, syscall and CPU costs must be included in end-to-end profiles |

No component is declared optimal merely because it exists. No new subsystem split is approved by this map. A future input-processing boundary must be justified by real journeys and explicit semantics, including failures and inspectability.

Workers report their actual bind result before pool startup returns. The final acknowledgment and stop use the same shared vibe-core manual event; listeners check the stop flags after every wake. If any bind fails, the pool stops and joins the tasks it launched, then propagates the first bind error. In steady state the listener-owning fibers stay parked; their event loops continue to serve sockets. A stop request wakes a task on the server's own event loop. A stop during setup does not try to exit a loop that has not started. The existing bounded join for normal shutdown is separate. Graceful drain waits on the pool lifecycle event (single listener: the server stop event). The last connection on a closing worker signals its existing event; observing the generation before the count prevents a lost wake. The deadline bounds the wait. Ordinary keep-alive requests have no new per-request notification.

Each listen attempt binds one callback whose captured retirement flag is shared by its connections. It is sealed before the stop hook; reopening the same Server cannot reopen that flag. A blocking read checks admission on return and every completed request checks it before accounting or dispatch. The current shutdown state covers the drain before the run returns. There is no per-connection shutdown task, socket registry or polling timer.

The receive loop uses vibe-core's timed `waitForDataEx` only when `peek()` has no buffered bytes. New data resumes framing; EOF and timeout are distinct terminal results. `Server` reads its own HTTP counters on both listener paths. The multi-worker pool only supplies listener/connection observations; `Server.getErrors()` includes its listener failures as well as recorded HTTP runtime failures.

## Ownership and data lifetime

The input buffer is retained through synchronous dispatch; raw accessor and route parameter views depend on that storage. A copied `Context` is not an owned request snapshot. Do not retain borrowed pointers/views into asynchronous work after dispatch. Buffer pooling/reuse reduces some repeated allocation; it does not establish zero native allocation or bounded RSS for every workload.

The selected Wire revision gives each live request wrapper an exclusive parser lease. Each thread caches at most one idle parser for sequential reuse; cold or overlapping requests may allocate parser state on the native heap. This prevents a later parse from overwriting an earlier live request, but does not own the input bytes: every `StringView` still borrows the caller's buffer.

`HTTPResponse` stores status, body and only application-supplied fields. The header map remains null for the common response until a field is actually added; `Content-Length`, `Connection` and the default `Server` field are derived during serialization instead of duplicated as mutable state. The runtime passes the response directly to its bounded serializer. Application fields survive, names replace case-insensitively, invalid field syntax is rejected, and HEAD/1xx/204/205/304 body rules are applied at this boundary. The preallocated builder is `@nogc`, keeps capacity exhaustion sticky and returns zero without writing outside its output slice. Partial output on failure must be discarded. Repeated same-name fields remain unsupported because the public map stores one value per name.

`Context.hijack()` marks its local state and returns a connection wrapper, but outer cleanup still closes the connection after dispatch. The selected Aurora-WebSocket revision closes its owned stream after a completed peer Close or terminal protocol failure; that does not transfer an upgrade beyond handler return. Synchronous use inside a callback is not proof of escaped asynchronous ownership. Server, worker and logger lifecycle ownership must be checked at actual exit paths, not inferred from API names.

The selected FastjsonD parser reuses its native workspace while a live Document retains its own DOM tape. The root and child values are two-word views of that tape; retaining a child across later reads needs no extra ownership or per-child allocation. The Aurora typed mapper copies decoded text into its result and rejects incompatible present fields. Mapping a dynamic array traverses it once and preserves order; empty and singleton inputs do not need a cursor. This is separate from zero-copy access to a raw string during its Document lifetime, and from the `std.json` validation middleware.

## Configuration, errors and optional work

`ServerConfig` in [server.d](../source/aurora/runtime/server.d) is the runtime configuration authority; the separate configuration package maps file/environment data. Source is authoritative for fields/defaults. `App` has stored configuration and constructs its private Server in `listen`, which limits composition with helpers requiring an existing Server.

Router dispatch catches exceptions, invokes configured handlers, and falls back to 500. Only the input phase of the validation middleware converts failures into 400. The mapped-value callback and downstream endpoint execute outside that boundary. Some inner I/O paths still suppress exceptions. Error APIs are not yet one consistent model. Status codes alone do not establish correct framing, headers or classification.

Empty global middleware skips pipeline execution, but this is only one optional cost. Hooks, Context/response construction, counters, JSON, tracing, logging, WebSocket code presence, binary/build costs and feature-enabled contention need separate evidence. `Noop` is not proof of zero construction work.

## Test and build boundaries

[dub.json](../dub.json) and [selections](../dub.selections.json) define the build graph. `.github/workflows/ci.yml` defines ordinary CI. Unit configuration excludes realworld/stress; some integration-named D modules assert APIs or skip network checks without a fixture. See [TEST_REGISTRY](TEST_REGISTRY.md). Native bindings require C/C++ compilation; an old compiler-minimum badge is not a compatibility matrix.

The earlier 5,383-line specification mixed design history, proposals and implementation claims. It is preserved in Git history and linked from the state register; it no longer governs architecture.
