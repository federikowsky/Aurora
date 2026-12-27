/**
 * Aurora HTTP Server - Fiber-based Architecture
 *
 * Architecture: vibe-core fiber pool with async I/O
 * 
 * Platform-specific optimizations:
 * - Linux/FreeBSD: SO_REUSEPORT with N listener tasks (kernel load balancing)
 * - macOS/Windows: Single event loop with fiber pool
 *
 * All platforms use non-blocking I/O with fiber scheduling for high concurrency.
 * This provides 10-100x better performance under load compared to blocking I/O.
 */
module aurora.runtime.server;

// ============================================================================
// IMPORTS
// ============================================================================

// vibe-core networking
import vibe.core.net : listenTCP, TCPListener, TCPConnection, TCPConnectionDelegate, TCPListenOptions, WaitForDataStatus;
import vibe.core.sync : ManualEvent, createSharedManualEvent;
import vibe.core.core : runTask, runEventLoop, exitEventLoop,
                        createLeanTimer, Timer;
import vibe.core.task : Task, InterruptException;
import vibe.core.log : logInfo, logWarn, logError, logDebug;

// Aurora modules
import aurora.http : HTTPRequest, HTTPResponse;
import aurora.web.router : Router, Match, PathParams, Handler;
import aurora.web.context : Context;
import aurora.web.middleware : MiddlewarePipeline;
import aurora.http.util : getStatusText, getStatusLine, buildResponseInto;
import aurora.mem.pool : BufferPool, BufferSize;
import aurora.runtime.hooks : ServerHooks, TypeErasedHandler, StartHook, StopHook, 
                               ErrorHook, RequestHook, ResponseHook, ExceptionHandler;

// Worker pool for multi-threaded mode (Linux/FreeBSD only)
version(linux)
{
    import aurora.runtime.worker : WorkerPool;
    private enum USE_WORKER_POOL = true;
}
else version(FreeBSD)
{
    import aurora.runtime.worker : WorkerPool;
    private enum USE_WORKER_POOL = true;
}
else
{
    private enum USE_WORKER_POOL = false;
}

// Standard library
import core.atomic;
import core.time;
import core.stdc.string : memcpy, memmove;
import std.format : format;
import std.stdio : stderr, writeln, writefln;
import std.conv : to;
import std.algorithm : min;

private enum FrameStatus : ubyte
{
    incomplete,
    complete,
    badRequest,
    headerTooLarge,
    bodyTooLarge
}

private struct FrameResult
{
    FrameStatus status;
    size_t messageLength;
}

private enum BodyFraming : ubyte
{
    unknown,
    none,
    contentLength,
    chunked
}

private enum ChunkState : ubyte
{
    sizeLine,
    data,
    dataTerminator,
    trailers
}

/**
 * Incremental HTTP/1 request framer.
 *
 * The framer only identifies the byte range belonging to one request. Wire
 * remains authoritative for HTTP syntax and semantic parsing. Keeping framing
 * separate prevents a second pipelined request from being fed to Wire together
 * with the first one, which would otherwise overwrite the first parse result.
 */
private struct RequestFramer
{
    private size_t maxHeaderSize;
    private size_t maxBodySize;
    private size_t headerScanPos;
    private size_t headerEnd;
    private BodyFraming bodyFraming;
    private size_t contentLength;
    private ChunkState chunkState;
    private size_t chunkCursor;
    private size_t chunkScanPos;
    private size_t decodedBodyBytes;
    private size_t trailerLineStart;

    this(size_t maxHeaderSize, size_t maxBodySize) @safe nothrow
    {
        this.maxHeaderSize = maxHeaderSize;
        this.maxBodySize = maxBodySize;
        reset();
    }

    void reset() @safe nothrow
    {
        headerScanPos = 0;
        headerEnd = 0;
        bodyFraming = BodyFraming.unknown;
        contentLength = 0;
        chunkState = ChunkState.sizeLine;
        chunkCursor = 0;
        chunkScanPos = 0;
        decodedBodyBytes = 0;
        trailerLineStart = 0;
    }

    FrameResult inspect(scope const(ubyte)[] data) @safe nothrow
    {
        if (bodyFraming == BodyFraming.unknown)
        {
            auto headerResult = inspectHeaders(data);
            if (headerResult.status != FrameStatus.complete)
                return headerResult;
        }

        final switch (bodyFraming)
        {
            case BodyFraming.none:
                return FrameResult(FrameStatus.complete, headerEnd);

            case BodyFraming.contentLength:
                if (contentLength > size_t.max - headerEnd)
                    return FrameResult(FrameStatus.bodyTooLarge, 0);

                auto messageLength = headerEnd + contentLength;
                if (data.length < messageLength)
                    return FrameResult(FrameStatus.incomplete, 0);
                return FrameResult(FrameStatus.complete, messageLength);

            case BodyFraming.chunked:
                return inspectChunked(data);

            case BodyFraming.unknown:
                return FrameResult(FrameStatus.incomplete, 0);
        }
    }

    private FrameResult inspectHeaders(scope const(ubyte)[] data) @safe nothrow
    {
        size_t terminator = size_t.max;

        for (size_t i = headerScanPos; i + 3 < data.length; ++i)
        {
            if (data[i] == '\r' && data[i + 1] == '\n' &&
                data[i + 2] == '\r' && data[i + 3] == '\n')
            {
                terminator = i;
                break;
            }
        }

        if (terminator == size_t.max)
        {
            headerScanPos = data.length >= 3 ? data.length - 3 : 0;
            if (data.length >= maxHeaderSize)
                return FrameResult(FrameStatus.headerTooLarge, 0);
            return FrameResult(FrameStatus.incomplete, 0);
        }

        headerEnd = terminator + 4;
        if (headerEnd > maxHeaderSize)
            return FrameResult(FrameStatus.headerTooLarge, 0);

        bool contentLengthSeen;
        bool transferEncodingSeen;
        bool chunkedTransferEncoding;

        auto requestLineEnd = findCRLF(data, 0, headerEnd);
        if (requestLineEnd == size_t.max || requestLineEnd == 0)
            return FrameResult(FrameStatus.badRequest, 0);

        size_t lineStart = requestLineEnd + 2;
        while (lineStart < terminator)
        {
            auto lineEnd = findCRLF(data, lineStart, headerEnd);
            if (lineEnd == size_t.max || lineEnd == lineStart)
                return FrameResult(FrameStatus.badRequest, 0);

            size_t colon = lineStart;
            while (colon < lineEnd && data[colon] != ':')
                ++colon;
            if (colon == lineStart || colon == lineEnd)
                return FrameResult(FrameStatus.badRequest, 0);

            auto name = data[lineStart .. colon];
            auto value = trimOWS(data[colon + 1 .. lineEnd]);

            if (equalsIgnoreCase(name, "content-length"))
            {
                size_t parsedLength;
                if (!parseDecimal(value, parsedLength))
                    return FrameResult(FrameStatus.badRequest, 0);

                // Strictly reject duplicates. This avoids differing
                // intermediary policies becoming a request-smuggling vector.
                if (contentLengthSeen)
                    return FrameResult(FrameStatus.badRequest, 0);

                contentLengthSeen = true;
                contentLength = parsedLength;
            }
            else if (equalsIgnoreCase(name, "transfer-encoding"))
            {
                // Aurora currently decodes only a single `chunked` transfer
                // coding. Reject duplicate or stacked codings explicitly.
                if (transferEncodingSeen)
                    return FrameResult(FrameStatus.badRequest, 0);
                transferEncodingSeen = true;
                chunkedTransferEncoding =
                    equalsIgnoreCase(trimOWS(value), "chunked");
            }

            lineStart = lineEnd + 2;
        }

        if (transferEncodingSeen && contentLengthSeen)
            return FrameResult(FrameStatus.badRequest, 0);

        if (transferEncodingSeen)
        {
            if (!chunkedTransferEncoding)
                return FrameResult(FrameStatus.badRequest, 0);

            bodyFraming = BodyFraming.chunked;
            chunkState = ChunkState.sizeLine;
            chunkCursor = headerEnd;
            chunkScanPos = headerEnd;
            return FrameResult(FrameStatus.complete, 0);
        }

        if (contentLengthSeen)
        {
            if (contentLength > maxBodySize)
                return FrameResult(FrameStatus.bodyTooLarge, 0);
            bodyFraming = BodyFraming.contentLength;
        }
        else
        {
            bodyFraming = BodyFraming.none;
        }

        return FrameResult(FrameStatus.complete, 0);
    }

    private FrameResult inspectChunked(scope const(ubyte)[] data) @safe nothrow
    {
        while (true)
        {
            final switch (chunkState)
            {
                case ChunkState.sizeLine:
                {
                    auto lineEnd = findCRLF(data, chunkScanPos, data.length);
                    if (lineEnd == size_t.max)
                    {
                        if (data.length - chunkCursor > maxHeaderSize)
                            return FrameResult(FrameStatus.headerTooLarge, 0);
                        chunkScanPos = data.length > 0 ? data.length - 1 : 0;
                        return FrameResult(FrameStatus.incomplete, 0);
                    }

                    size_t chunkSize;
                    if (!parseChunkSize(data[chunkCursor .. lineEnd], chunkSize))
                        return FrameResult(FrameStatus.badRequest, 0);

                    chunkCursor = lineEnd + 2;
                    chunkScanPos = chunkCursor;

                    if (chunkSize == 0)
                    {
                        chunkState = ChunkState.trailers;
                        trailerLineStart = chunkCursor;
                        continue;
                    }

                    if (chunkSize > maxBodySize - decodedBodyBytes)
                        return FrameResult(FrameStatus.bodyTooLarge, 0);

                    decodedBodyBytes += chunkSize;
                    contentLength = chunkSize;
                    chunkState = ChunkState.data;
                    continue;
                }

                case ChunkState.data:
                    if (contentLength > size_t.max - chunkCursor)
                        return FrameResult(FrameStatus.bodyTooLarge, 0);
                    if (data.length < chunkCursor + contentLength)
                        return FrameResult(FrameStatus.incomplete, 0);
                    chunkCursor += contentLength;
                    chunkState = ChunkState.dataTerminator;
                    continue;

                case ChunkState.dataTerminator:
                    if (data.length < chunkCursor + 2)
                        return FrameResult(FrameStatus.incomplete, 0);
                    if (data[chunkCursor] != '\r' || data[chunkCursor + 1] != '\n')
                        return FrameResult(FrameStatus.badRequest, 0);
                    chunkCursor += 2;
                    chunkScanPos = chunkCursor;
                    chunkState = ChunkState.sizeLine;
                    continue;

                case ChunkState.trailers:
                {
                    auto lineEnd = findCRLF(data, chunkScanPos, data.length);
                    if (lineEnd == size_t.max)
                    {
                        if (data.length - trailerLineStart > maxHeaderSize)
                            return FrameResult(FrameStatus.headerTooLarge, 0);
                        chunkScanPos = data.length > 0 ? data.length - 1 : 0;
                        return FrameResult(FrameStatus.incomplete, 0);
                    }

                    if (lineEnd == trailerLineStart)
                        return FrameResult(FrameStatus.complete, lineEnd + 2);

                    trailerLineStart = lineEnd + 2;
                    chunkScanPos = trailerLineStart;
                    continue;
                }
            }
        }
    }

    /**
     * Decode an already validated chunked body into the request buffer.
     *
     * Chunk payloads are compacted immediately after the headers. This keeps
     * the public body view contiguous without a GC allocation. Header, method
     * and path views remain at their original addresses.
     */
    ubyte[] decodeChunkedBodyInPlace(
        return scope ubyte[] data
    ) @trusted nothrow @nogc
    {
        if (bodyFraming != BodyFraming.chunked || headerEnd > data.length)
            return null;

        size_t readPosition = headerEnd;
        size_t writePosition = headerEnd;

        while (readPosition < data.length)
        {
            auto lineEnd = findCRLF(data, readPosition, data.length);
            if (lineEnd == size_t.max)
                return null;

            size_t chunkSize;
            if (!parseChunkSize(data[readPosition .. lineEnd], chunkSize))
                return null;

            readPosition = lineEnd + 2;
            if (chunkSize == 0)
                return data[headerEnd .. writePosition];

            if (chunkSize > data.length - readPosition)
                return null;
            if (data.length - readPosition - chunkSize < 2)
                return null;

            if (writePosition != readPosition)
            {
                memmove(
                    data.ptr + writePosition,
                    data.ptr + readPosition,
                    chunkSize
                );
            }
            writePosition += chunkSize;
            readPosition += chunkSize;

            if (data[readPosition] != '\r' || data[readPosition + 1] != '\n')
                return null;
            readPosition += 2;
        }

        return null;
    }

    bool usesChunkedEncoding() const @safe pure nothrow @nogc
    {
        return bodyFraming == BodyFraming.chunked;
    }

    private static size_t findCRLF(
        scope const(ubyte)[] data,
        size_t start,
        size_t limit
    ) @safe pure nothrow @nogc
    {
        auto end = min(limit, data.length);
        for (size_t i = start; i + 1 < end; ++i)
        {
            if (data[i] == '\r' && data[i + 1] == '\n')
                return i;
        }
        return size_t.max;
    }

    private static const(ubyte)[] trimOWS(
        scope return const(ubyte)[] value
    ) @safe pure nothrow @nogc
    {
        size_t start;
        size_t end = value.length;
        while (start < end && (value[start] == ' ' || value[start] == '\t'))
            ++start;
        while (end > start && (value[end - 1] == ' ' || value[end - 1] == '\t'))
            --end;
        return value[start .. end];
    }

    private static bool equalsIgnoreCase(
        scope const(ubyte)[] value,
        scope const(char)[] expected
    ) @safe pure nothrow @nogc
    {
        if (value.length != expected.length)
            return false;

        foreach (i; 0 .. value.length)
        {
            if (toLowerASCII(value[i]) != toLowerASCII(cast(ubyte) expected[i]))
                return false;
        }
        return true;
    }

    private static ubyte toLowerASCII(ubyte value) @safe pure nothrow @nogc
    {
        return value >= 'A' && value <= 'Z'
            ? cast(ubyte)(value + ('a' - 'A'))
            : value;
    }

    private static bool parseDecimal(
        scope const(ubyte)[] raw,
        out size_t value
    ) @safe pure nothrow @nogc
    {
        auto digits = trimOWS(raw);
        if (digits.length == 0)
            return false;

        value = 0;
        foreach (digit; digits)
        {
            if (digit < '0' || digit > '9')
                return false;
            auto numeric = cast(size_t)(digit - '0');
            if (value > (size_t.max - numeric) / 10)
                return false;
            value = value * 10 + numeric;
        }
        return true;
    }

    private static bool parseChunkSize(
        scope const(ubyte)[] raw,
        out size_t value
    ) @safe pure nothrow @nogc
    {
        size_t extension = raw.length;
        foreach (i, current; raw)
        {
            if (current == ';')
            {
                extension = i;
                break;
            }
        }

        auto digits = trimOWS(raw[0 .. extension]);
        if (digits.length == 0)
            return false;

        value = 0;
        foreach (digit; digits)
        {
            size_t numeric;
            if (digit >= '0' && digit <= '9')
                numeric = digit - '0';
            else if (digit >= 'a' && digit <= 'f')
                numeric = digit - 'a' + 10;
            else if (digit >= 'A' && digit <= 'F')
                numeric = digit - 'A' + 10;
            else
                return false;

            if (value > (size_t.max - numeric) / 16)
                return false;
            value = value * 16 + numeric;
        }
        return true;
    }
}

unittest
{
    enum requestHeaders =
        "POST /echo HTTP/1.1\r\n" ~
        "Host: localhost\r\n" ~
        "Content-Length: 5\r\n\r\n";
    enum request = requestHeaders ~ "hello";
    auto bytes = cast(const(ubyte)[]) request;

    RequestFramer framer = RequestFramer(1024, 1024);

    foreach (length; 1 .. request.length)
    {
        auto result = framer.inspect(bytes[0 .. length]);
        assert(result.status == FrameStatus.incomplete);
    }

    auto complete = framer.inspect(bytes);
    assert(complete.status == FrameStatus.complete);
    assert(complete.messageLength == request.length);
}

unittest
{
    enum first = "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n";
    enum second = "GET /second HTTP/1.1\r\nHost: localhost\r\n\r\n";
    enum pipelined = first ~ second;
    auto bytes = cast(const(ubyte)[]) pipelined;

    RequestFramer framer = RequestFramer(1024, 1024);
    auto firstResult = framer.inspect(bytes);

    assert(firstResult.status == FrameStatus.complete);
    assert(firstResult.messageLength == first.length);

    framer.reset();
    auto secondResult = framer.inspect(bytes[firstResult.messageLength .. $]);

    assert(secondResult.status == FrameStatus.complete);
    assert(secondResult.messageLength == second.length);
}

unittest
{
    enum chunked =
        "POST /echo HTTP/1.1\r\n" ~
        "Host: localhost\r\n" ~
        "Transfer-Encoding: chunked\r\n\r\n" ~
        "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n";
    auto bytes = cast(ubyte[]) chunked.dup;
    RequestFramer framer = RequestFramer(1024, 1024);

    foreach (length; 1 .. chunked.length)
    {
        auto result = framer.inspect(bytes[0 .. length]);
        assert(result.status == FrameStatus.incomplete);
    }

    auto complete = framer.inspect(bytes);
    assert(complete.status == FrameStatus.complete);
    assert(complete.messageLength == chunked.length);

    auto request = HTTPRequest.parse(bytes[0 .. complete.messageLength]);
    assert(request.isComplete());

    auto decodedBody = framer.decodeChunkedBodyInPlace(
        bytes[0 .. complete.messageLength]
    );
    request.setBodyView(decodedBody);
    assert(request.body() == "Wikipedia");
}

unittest
{
    enum conflicting =
        "POST /echo HTTP/1.1\r\n" ~
        "Host: localhost\r\n" ~
        "Content-Length: 4\r\n" ~
        "Transfer-Encoding: chunked\r\n\r\n" ~
        "0\r\n\r\n";
    RequestFramer conflictingFramer = RequestFramer(1024, 1024);
    auto conflictingResult =
        conflictingFramer.inspect(cast(const(ubyte)[]) conflicting);
    assert(conflictingResult.status == FrameStatus.badRequest);

    enum oversized =
        "POST /echo HTTP/1.1\r\n" ~
        "Host: localhost\r\n" ~
        "Content-Length: 5\r\n\r\n";
    RequestFramer oversizedFramer = RequestFramer(1024, 4);
    auto oversizedResult = oversizedFramer.inspect(cast(const(ubyte)[]) oversized);
    assert(oversizedResult.status == FrameStatus.bodyTooLarge);

    enum duplicateContentLength =
        "POST /echo HTTP/1.1\r\n" ~
        "Host: localhost\r\n" ~
        "Content-Length: 5\r\n" ~
        "Content-Length: 5\r\n\r\n" ~
        "hello";
    RequestFramer duplicateLengthFramer = RequestFramer(1024, 1024);
    auto duplicateLengthResult = duplicateLengthFramer.inspect(
        cast(const(ubyte)[]) duplicateContentLength
    );
    assert(duplicateLengthResult.status == FrameStatus.badRequest);

    enum unsupportedTransferCoding =
        "POST /echo HTTP/1.1\r\n" ~
        "Host: localhost\r\n" ~
        "Transfer-Encoding: gzip, chunked\r\n\r\n" ~
        "0\r\n\r\n";
    RequestFramer transferCodingFramer = RequestFramer(1024, 1024);
    auto transferCodingResult = transferCodingFramer.inspect(
        cast(const(ubyte)[]) unsupportedTransferCoding
    );
    assert(transferCodingResult.status == FrameStatus.badRequest);
}

// ============================================================================
// PLATFORM DETECTION
// ============================================================================

version(linux) {
    private enum PLATFORM = "linux";
    private enum SUPPORT_REUSEPORT = true;
} else version(FreeBSD) {
    private enum PLATFORM = "freebsd";
    private enum SUPPORT_REUSEPORT = true;
} else version(OSX) {
    private enum PLATFORM = "macos";
    private enum SUPPORT_REUSEPORT = false;  // macOS reuseport doesn't load balance
} else version(Windows) {
    private enum PLATFORM = "windows";
    private enum SUPPORT_REUSEPORT = false;
} else {
    private enum PLATFORM = "other";
    private enum SUPPORT_REUSEPORT = false;
}

// ============================================================================
// SERVER CONFIGURATION
// ============================================================================

/// Behavior when server is overloaded
enum OverloadBehavior
{
    /// Return HTTP 503 Service Unavailable with Retry-After header
    reject503,
    
    /// Close connection immediately without response (faster but less graceful)
    closeConnection,
    
    /// Queue request if possible (bounded, may still reject)
    queueRequest
}

/// Server configuration (unchanged API from blocking version)
struct ServerConfig
{
    string host = "0.0.0.0";
    ushort port = 8080;
    uint numWorkers = 0;  // 0 = auto-detect (used for reusePort mode)
    uint connectionQueueSize = 4096;  // Not directly used in fiber mode
    uint listenBacklog = 1024;
    bool debugMode = false;
    
    // === Security Limits (Production Ready) ===
    
    /// Maximum header size in bytes (default 64KB, prevents header DoS)
    uint maxHeaderSize = 64 * 1024;
    
    /// Maximum body size in bytes (default 10MB, prevents memory exhaustion)
    size_t maxBodySize = 10 * 1024 * 1024;
    
    /// Read timeout - max time to wait for client data (prevents slowloris)
    Duration readTimeout = 30.seconds;
    
    /// Write timeout - max time to send response
    Duration writeTimeout = 30.seconds;
    
    /// Keep-alive timeout - max idle time before closing connection
    Duration keepAliveTimeout = 120.seconds;
    
    /// Maximum requests per connection (0 = unlimited)
    uint maxRequestsPerConnection = 1000;
    
    // === Connection Limits & Backpressure (Enterprise) ===
    
    /// Maximum concurrent connections (0 = unlimited, NOT recommended for production)
    uint maxConnections = 10_000;
    
    /// High water mark - start rejecting new connections when this % of maxConnections is reached
    float connectionHighWater = 0.8;
    
    /// Low water mark - resume accepting connections when below this % of maxConnections
    float connectionLowWater = 0.6;
    
    /// Maximum active requests across this Server, including response writes (0 = unlimited)
    uint maxInFlightRequests = 1000;
    
    /// Behavior when server is overloaded
    OverloadBehavior overloadBehavior = OverloadBehavior.reject503;
    
    /// Retry-After header value in seconds (for 503 responses)
    uint retryAfterSeconds = 5;
    
    static ServerConfig defaults() @safe nothrow
    {
        return ServerConfig.init;
    }
    
    uint effectiveWorkers() const @safe nothrow
    {
        if (numWorkers > 0) return numWorkers;
        try
        {
            import std.parallelism : totalCPUs;
            return totalCPUs > 0 ? totalCPUs : 4;
        }
        catch (Exception) { return 4; }
    }
}

// ============================================================================
// RESPONSE WRITER (Fiber-compatible)
// ============================================================================

private final class SocketWriteTimeoutException : Exception
{
    this() @safe nothrow
    {
        super("Socket write timed out");
    }
}

/**
 * Reusable per-connection write deadline.
 *
 * `TCPConnection.write()` is interruptible but has no timeout property.
 * A lean event-loop timer interrupts the owning task, which in turn makes
 * vibe-core cancel the pending socket write. The timer is created once per
 * connection and rearmed without a D-GC allocation for each response.
 */
private struct WriteDeadline
{
    private static struct InterruptOwner
    {
        bool* expired;
        Task owner;

        void opCall() @safe nothrow
        {
            *expired = true;
            owner.interrupt();
        }
    }

    private Duration timeout = Duration.max;
    private Timer timer;
    private bool expired;

    void initialize(Duration configuredTimeout) @trusted nothrow
    {
        timeout = configuredTimeout;
        if (timeout < Duration.max)
        {
            auto owner = Task.getThis();
            if (owner)
            {
                InterruptOwner callback = { &expired, owner };
                timer = createLeanTimer(callback);
            }
        }
    }

    void write(T)(TCPConnection conn, scope const(T)[] data) @trusted
        if (is(T == ubyte) || is(T == char))
    {
        if (data.length == 0)
            return;

        if (!timer || timeout == Duration.max)
        {
            conn.write(data);
            return;
        }

        expired = false;
        timer.rearm(timeout);
        scope(exit) timer.stop();

        try
        {
            conn.write(data);
        }
        catch (InterruptException interrupt)
        {
            if (expired)
                throw new SocketWriteTimeoutException();
            throw interrupt;
        }
    }
}

/// Response writer that writes directly to TCPConnection
struct ResponseWriter
{
    private TCPConnection conn;
    private bool headersSent;
    private shared(bool)* shutdownFlag;  // Reference to server shutdown flag
    private WriteDeadline* writeDeadline;
    
    @disable this();
    
    this(
        TCPConnection c,
        shared(bool)* shutdown = null,
        WriteDeadline* deadline = null
    ) @safe nothrow
    {
        conn = c;
        headersSent = false;
        shutdownFlag = shutdown;
        writeDeadline = deadline;
    }

    private void writeBytes(scope const(ubyte)[] data) @trusted
    {
        if (writeDeadline !is null)
            writeDeadline.write(conn, data);
        else
            conn.write(data);
    }
    
    /// Write a complete HTTP response
    void write(int statusCode, string contentType, const(ubyte)[] body_, bool keepAlive = true) @trusted
    {
        if (headersSent) return;
        if (shutdownFlag !is null && atomicLoad(*shutdownFlag)) return;
        headersSent = true;
        
        // Stack buffer for small responses
        enum STACK_SIZE = 4096;
        if (body_.length + 256 <= STACK_SIZE)
        {
            ubyte[STACK_SIZE] stackBuf;
            auto len = buildResponseInto(stackBuf[], statusCode, contentType,
                                         cast(string)body_, keepAlive);
            if (len > 0)
            {
                writeBytes(stackBuf[0..len]);
                return;
            }
        }
        
        // Heap fallback for large responses
        auto heapBuf = new ubyte[body_.length + 512];
        auto len = buildResponseInto(heapBuf, statusCode, contentType,
                                     cast(string)body_, keepAlive);
        if (len > 0)
            writeBytes(heapBuf[0..len]);
    }
    
    /// Write a complete HTTP response (string version)
    void write(int statusCode, string contentType, string body_, bool keepAlive = true) @safe
    {
        write(statusCode, contentType, cast(const(ubyte)[])body_, keepAlive);
    }
    
    /// Write JSON response
    void writeJson(int statusCode, string json) @safe
    {
        write(statusCode, "application/json", json);
    }
    
    /// Write error response
    void writeError(int statusCode, string message, bool keepAlive = false) @trusted nothrow
    {
        if (headersSent) return;
        try
        {
            headersSent = true;
            ubyte[512] buf;
            auto body_ = `{"error":"` ~ message ~ `"}`;
            auto len = buildResponseInto(buf[], statusCode, "application/json", body_, keepAlive);
            if (len > 0)
                writeBytes(buf[0..len]);
        }
        catch (Exception) {}
    }
    
    @property bool wasSent() const @safe nothrow { return headersSent; }
}

// ============================================================================
// LEGACY RESPONSE BUFFER (for simple handler mode compatibility)
// ============================================================================

/// Response buffer for simple handler mode (legacy API compatibility)
struct ResponseBuffer
{
    private ubyte[] data;
    private bool built;
    private bool keepAlive = true;

    this(bool keepAlive) @safe nothrow
    {
        this.keepAlive = keepAlive;
    }
    
    void write(int statusCode, string contentType, const(ubyte)[] body_) @trusted
    {
        if (built) return;
        built = true;
        
        auto bufSize = body_.length + 512;
        data = new ubyte[bufSize];
        
        auto len = buildResponseInto(
            data,
            statusCode,
            contentType,
            cast(string)body_,
            keepAlive
        );
        
        if (len > 0)
            data = data[0..len];
        else
            data = null;
    }
    
    void write(int statusCode, string contentType, string body_) @trusted
    {
        write(statusCode, contentType, cast(const(ubyte)[])body_);
    }
    
    void writeJson(int statusCode, string json) @safe
    {
        write(statusCode, "application/json", json);
    }
    
    ubyte[] getData() @safe nothrow
    {
        return data;
    }
}

// ============================================================================
// REQUEST HANDLER TYPES
// ============================================================================

/// Request handler delegate type (legacy compatibility)
alias RequestHandler = void delegate(
    scope HTTPRequest* request,
    scope ref ResponseBuffer writer
) @safe;

// ============================================================================
// MAIN SERVER CLASS
// ============================================================================

/// Fiber-based HTTP Server
final class Server
{
    private
    {
        ServerConfig config;
        Router router;
        MiddlewarePipeline pipeline;
        RequestHandler handler;
        
        // Server hooks for lifecycle events
        ServerHooks _hooks;
        
        // Exception handlers (type hierarchy based)
        TypeErasedHandler[TypeInfo_Class] _exceptionHandlers;
        
        // State
        shared bool running;
        shared bool shuttingDown;
        shared(ManualEvent) stopRequested;
        
        // Single-listener mode (macOS/Windows)
        TCPListener listener;
        
        // Multi-worker mode (Linux/FreeBSD)
        static if (USE_WORKER_POOL)
        {
            WorkerPool workerPool;
        }
        
        // Stats (thread-safe) - used in single-listener mode
        // HTTP events belong to the Server in both listener modes.
        shared ulong totalConnections;
        shared ulong activeConnections;
        shared ulong totalRequests;
        shared ulong totalErrors;
        shared ulong rejectedHeadersTooLarge;
        shared ulong rejectedBodyTooLarge;
        shared ulong rejectedTimeout;
        shared ulong rejectedDuringShutdown;
        
        // Backpressure state (Enterprise)
        shared bool inOverloadState;           // Whether we're in overload mode
        shared ulong rejectedOverload;         // Connections rejected due to overload
        shared ulong rejectedInFlight;         // Requests rejected due to in-flight limit
        shared ulong overloadStateTransitions; // Times we entered overload state
        shared ulong currentInFlightRequests;  // Current in-flight requests (global)
    }
    
    // ========================================
    // CONSTRUCTORS (unchanged API)
    // ========================================
    
    /// Create with router
    this(Router r, ServerConfig cfg = ServerConfig.defaults()) @safe
    {
        this.router = r;
        this.pipeline = null;
        this.handler = null;
        this.config = cfg;
        initStats();
    }
    
    /// Create with router and middleware pipeline
    this(Router r, MiddlewarePipeline p, ServerConfig cfg = ServerConfig.defaults()) @safe
    {
        this.router = r;
        this.pipeline = p;
        this.handler = null;
        this.config = cfg;
        initStats();
    }
    
    /// Create with simple handler
    this(RequestHandler h, ServerConfig cfg = ServerConfig.defaults()) @safe
    {
        this.router = null;
        this.pipeline = null;
        this.handler = h;
        this.config = cfg;
        initStats();
    }
    
    private void initStats() @safe nothrow
    {
        stopRequested = createSharedManualEvent();
        atomicStore(running, false);
        atomicStore(shuttingDown, false);
        atomicStore(totalConnections, 0UL);
        atomicStore(activeConnections, 0UL);
        atomicStore(totalRequests, 0UL);
        atomicStore(totalErrors, 0UL);
        atomicStore(rejectedHeadersTooLarge, 0UL);
        atomicStore(rejectedBodyTooLarge, 0UL);
        atomicStore(rejectedTimeout, 0UL);
        atomicStore(rejectedDuringShutdown, 0UL);
        
        // Backpressure state
        atomicStore(inOverloadState, false);
        atomicStore(rejectedOverload, 0UL);
        atomicStore(rejectedInFlight, 0UL);
        atomicStore(overloadStateTransitions, 0UL);
        atomicStore(currentInFlightRequests, 0UL);
    }
    
    // ========================================
    // HOOKS & EXCEPTION HANDLERS
    // ========================================
    
    /// Access server hooks for lifecycle events
    /// Example: server.hooks.onStart(() => writeln("Server starting!"));
    ref ServerHooks hooks() @safe nothrow
    {
        return _hooks;
    }
    
    /// Register a typed exception handler
    /// Example: server.addExceptionHandler!ValidationError((ctx, e) => ctx.response.json(...));
    void addExceptionHandler(E : Exception)(ExceptionHandler!E handler) @trusted
    {
        if (handler is null)
        {
            throw new Exception("Exception handler cannot be null");
        }
        
        // Wrap typed handler in type-erased form
        TypeErasedHandler wrapped = (ref Context ctx, Exception e) @trusted {
            // Safe downcast - we know the type matches when this is called
            if (auto typed = cast(E) e)
            {
                handler(ctx, typed);
            }
        };
        
        _exceptionHandlers[typeid(E)] = wrapped;
    }
    
    /// Check if an exception handler is registered for a type
    bool hasExceptionHandler(E : Exception)() const @safe nothrow
    {
        return (typeid(E) in _exceptionHandlers) !is null;
    }
    
    /// Get number of registered exception handlers
    size_t exceptionHandlerCount() const @safe nothrow
    {
        return _exceptionHandlers.length;
    }
    
    /// Add a type-erased exception handler directly (used by App)
    /// This is an internal API - prefer addExceptionHandler!E() for type safety
    void addExceptionHandlerDirect(TypeInfo_Class typeInfo, TypeErasedHandler handler) @safe
    {
        if (handler is null)
            throw new Exception("Exception handler cannot be null");
        _exceptionHandlers[typeInfo] = handler;
    }
    
    // ========================================
    // SERVER CONTROL (unchanged API)
    // ========================================
    
    /// Start the server (blocking)
    void run() @trusted
    {
        atomicStore(running, true);
        atomicStore(shuttingDown, false);
        
        auto numWorkers = config.effectiveWorkers();
        
        if (config.debugMode)
        {
            writeln("╔════════════════════════════════════════╗");
            writeln("║      Aurora HTTP Server v0.3.0         ║");
            writeln("╠════════════════════════════════════════╣");
            writefln("║  Host:    %-27s ║", config.host);
            writefln("║  Port:    %-27d ║", config.port);
            writefln("║  Workers: %-27d ║", numWorkers);
            static if (USE_WORKER_POOL) {
                writeln("║  Mode:    Multi-worker (reusePort)     ║");
            } else {
                writeln("║  Mode:    Single-listener (fiber pool) ║");
            }
            writefln("║  Platform: %-26s ║", PLATFORM);
            writeln("║  I/O:     Fiber-based (vibe-core)      ║");
            writeln("╚════════════════════════════════════════╝");
        }
        
        // Execute onStart hooks
        try
        {
            _hooks.executeOnStart();
        }
        catch (Exception e)
        {
            atomicStore(running, false);
            throw new Exception("onStart hook failed: " ~ e.msg);
        }
        
        // Platform-specific startup
        try
        {
            // The listener's delegate owns this flag. A subsequent run may reset
            // Server.shuttingDown, but it cannot revive a previous connection.
            shared bool retired;
            scope(exit) atomicStore(retired, true);
            // A setup hook may stop the server synchronously.
            if (atomicLoad(running))
            {
                auto accept = (TCPConnection conn) @safe nothrow {
                    handleConnection(conn, &retired);
                };
                static if (USE_WORKER_POOL)
                {
                    // Linux/FreeBSD: Multi-worker mode with SO_REUSEPORT
                    // Each task owns a listener; its serving loop is chosen by vibe-core.
                    // Kernel distributes connections across workers
                    runWithWorkerPool(numWorkers, accept);
                }
                else
                {
                    // macOS/Windows: Single event loop with fiber pool
                    runWithSingleListener(accept);
                }
            }
        }
        catch (Exception e)
        {
            atomicStore(running, false);
            // Execute onStop hooks even on failure
            try { _hooks.executeOnStop(); } catch (Exception) {}
            throw new Exception("Failed to start server: " ~ e.msg);
        }
        
        // Execute onStop hooks
        try
        {
            _hooks.executeOnStop();
        }
        catch (Exception) {}  // Don't fail on stop hook errors
        
        // Cleanup
        atomicStore(running, false);
    }
    
    // Platform-specific run implementations
    static if (USE_WORKER_POOL)
    {
        private void runWithWorkerPool(uint numWorkers, TCPConnectionDelegate accept) @trusted
        {
            // Create worker pool
            workerPool = new WorkerPool(
                numWorkers,
                config.port,
                config.host,
                accept
            );
            
            // Start all workers
            workerPool.start();
            
            // Run main thread's event loop (coordinates workers)
            runUntilStopped();
            
            // Cleanup
            if (workerPool !is null)
            {
                workerPool.stop();
                workerPool.join(30.seconds);
            }
        }
    }
    
    private void runWithSingleListener(TCPConnectionDelegate accept) @trusted
    {
        // Create single listener
        listener = listenTCP(
            config.port,
            accept,
            config.host,
            TCPListenOptions.reuseAddress
        );
        
        // Run the event loop (blocking)
        runUntilStopped();
        
        // Cleanup
        if (listener !is TCPListener.init)
        {
            try { listener.stopListening(); }
            catch (Exception) {}
        }
    }
    
    // Only the owner of the event loop may ask it to exit. If stop wins before
    // entry, there is no loop to interrupt; a stop from another worker wakes
    // this owner's task. Also retire the task when SIGINT ends the loop.
    private void runUntilStopped() @trusted
    {
        const generation = stopRequested.emitCount;
        if (!atomicLoad(running)) return;
        bool inLoop;
        auto waiter = runTask(() nothrow {
            int observed = generation;
            try
            {
                while (atomicLoad(running)) observed = stopRequested.wait(observed);
            }
            catch (Exception) { return; }
            if (inLoop) exitEventLoop();
        });
        if (waiter.running)
        {
            inLoop = true;
            runEventLoop();
            inLoop = false;
            waiter.interrupt();
            waiter.joinUninterruptible();
        }
    }

    /// Stop the server immediately
    void stop() @trusted nothrow
    {
        atomicStore(shuttingDown, true);
        atomicStore(running, false);
        
        // Stop based on mode
        static if (USE_WORKER_POOL)
        {
            if (workerPool !is null)
            {
                workerPool.stop();
            }
        }
        
        // A single listener is closed by its owning loop on return.
        stopRequested.emit();
    }
    
    /// Graceful shutdown - stop accepting, wait for in-flight requests
    void gracefulStop(Duration timeout = 30.seconds) @trusted
    {
        import core.time : MonoTime;
        
        // Mark as shutting down
        atomicStore(shuttingDown, true);
        
        // Stop accepting new connections
        static if (USE_WORKER_POOL)
        {
            if (workerPool !is null)
            {
                workerPool.stop();
            }
        }
        
        if (listener !is TCPListener.init)
        {
            try { listener.stopListening(); }
            catch (Exception) {}
        }
        
        // A final connection may close between observing its count and waiting.
        // Read the event generation first, and always recheck the count on wake.
        auto changes = &stopRequested;
        static if (USE_WORKER_POOL)
            if (workerPool !is null) changes = &workerPool.connectionChanges();
        const deadline = MonoTime.currTime + timeout;
        while (true)
        {
            const generation = changes.emitCount;
            if (getActiveConnections() == 0) break;
            const remaining = deadline - MonoTime.currTime;
            if (remaining <= Duration.zero) break;
            changes.waitUninterruptible(remaining, generation);
        }

        // Now fully stop
        atomicStore(running, false);
        
        stopRequested.emit();
    }
    
    // ========================================
    // STATUS (unchanged API)
    // ========================================
    
    /// Check if server is running
    bool isRunning() @safe nothrow { return atomicLoad(running); }
    
    /// Check if server is shutting down
    bool isShuttingDown() @safe nothrow { return atomicLoad(shuttingDown); }
    
    // ========================================
    // STATS (unchanged API)
    // Connection observations can include the worker listeners; HTTP events are server-wide.
    // ========================================
    
    /// Get total connections accepted
    ulong getConnections() @safe nothrow
    {
        static if (USE_WORKER_POOL)
        {
            if (workerPool !is null)
                return workerPool.getTotalConnections();
        }
        return atomicLoad(totalConnections);
    }
    
    /// Get currently active connections
    ulong getActiveConnections() @safe nothrow
    {
        static if (USE_WORKER_POOL)
        {
            if (workerPool !is null)
                return workerPool.getActiveConnections();
        }
        return atomicLoad(activeConnections);
    }
    
    /// Complete requests counted by processConnection, before in-flight admission and dispatch.
    ulong getRequests() @safe nothrow
    {
        return atomicLoad(totalRequests);
    }
    
    /// Recorded HTTP runtime failures plus worker-listener failures; not an HTTP status count.
    ulong getErrors() @safe nothrow
    {
        auto errors = atomicLoad(totalErrors);
        static if (USE_WORKER_POOL)
        {
            if (workerPool !is null)
                errors += workerPool.getTotalErrors();
        }
        return errors;
    }

    /// Requests rejected because their header section exceeded the configured limit.
    ulong getRejectedHeadersTooLarge() @safe nothrow
    {
        return atomicLoad(rejectedHeadersTooLarge);
    }

    /// Requests rejected because their body exceeded the configured limit.
    ulong getRejectedBodyTooLarge() @safe nothrow
    {
        return atomicLoad(rejectedBodyTooLarge);
    }

    /// Incomplete request read deadlines and recorded response write deadlines.
    ulong getRejectedTimeout() @safe nothrow
    {
        return atomicLoad(rejectedTimeout);
    }

    /// Get rejected during shutdown
    ulong getRejectedDuringShutdown() @safe nothrow
    {
        // This is always tracked locally in main thread
        return atomicLoad(rejectedDuringShutdown);
    }
    
    // ========================================
    // BACKPRESSURE METRICS (Enterprise)
    // ========================================
    
    /// Check if server is currently in overload state
    bool isInOverload() @safe nothrow
    {
        return atomicLoad(inOverloadState);
    }
    
    /// Get connections rejected due to overload
    ulong getRejectedOverload() @safe nothrow
    {
        return atomicLoad(rejectedOverload);
    }
    
    /// Get requests rejected due to in-flight limit
    ulong getRejectedInFlight() @safe nothrow
    {
        return atomicLoad(rejectedInFlight);
    }
    
    /// Get number of times server entered overload state
    ulong getOverloadTransitions() @safe nothrow
    {
        return atomicLoad(overloadStateTransitions);
    }
    
    /// Get current in-flight requests count
    ulong getCurrentInFlightRequests() @safe nothrow
    {
        return atomicLoad(currentInFlightRequests);
    }
    
    /// Get connection utilization ratio (0.0 - 1.0)
    float getConnectionUtilization() @safe nothrow
    {
        if (config.maxConnections == 0) return 0.0f;
        auto active = getActiveConnections();
        return cast(float)active / cast(float)config.maxConnections;
    }
    
    /// Get the high water mark threshold (absolute number)
    uint getConnectionHighWaterMark() const @safe nothrow
    {
        return cast(uint)(config.maxConnections * config.connectionHighWater);
    }
    
    /// Get the low water mark threshold (absolute number)
    uint getConnectionLowWaterMark() const @safe nothrow
    {
        return cast(uint)(config.maxConnections * config.connectionLowWater);
    }
    
    // ========================================
    // CONNECTION HANDLING (internal)
    // ========================================
    
    /// Safe close helper (nothrow)
    private static void safeClose(TCPConnection conn) @trusted nothrow
    {
        try { conn.close(); }
        catch (Exception) {}
    }
    
    /**
     * Handle an exception using the registered exception handlers.
     * 
     * Strategy:
     * 1. Execute all onError hooks first (for logging/monitoring)
     * 2. Search for an exact type match handler
     * 3. Walk up the class hierarchy looking for a handler
     * 4. If no handler found, rethrow the exception (like FastAPI/Express)
     *
     * Returns: true if exception was handled, false if it was rethrown
     */
    private bool handleException(ref Context ctx, Exception e) @trusted
    {
        // Step 1: Execute all onError hooks (for logging/monitoring)
        // These run regardless of whether a handler exists
        try
        {
            _hooks.executeOnError(e, ctx);
        }
        catch (Exception hookError)
        {
            // Hook failure should not prevent exception handling
            // But we could log this in debug mode
        }
        
        // Step 2: Find handler by walking up the type hierarchy
        TypeInfo_Class typeInfo = typeid(e);
        
        while (typeInfo !is null)
        {
            if (auto handler = typeInfo in _exceptionHandlers)
            {
                // Found a handler - execute it
                (*handler)(ctx, e);
                return true;
            }
            
            // Walk up to parent class
            typeInfo = typeInfo.base;
        }
        
        // Step 3: No handler found - propagate the exception
        throw e;
    }
    
    private bool acceptsRequest(shared(bool)* retired) @safe nothrow
    {
        return !atomicLoad(shuttingDown) && !atomicLoad(*retired);
    }

    private void handleConnection(TCPConnection conn, shared(bool)* retired) @safe nothrow
    {
        // Check if shutting down
        if (!acceptsRequest(retired))
        {
            atomicOp!"+="(rejectedDuringShutdown, 1);
            safeClose(conn);
            return;
        }
        
        // === BACKPRESSURE CHECK ===
        if (!checkAndUpdateBackpressure(conn))
        {
            return;  // Connection rejected due to overload
        }
        
        atomicOp!"+="(totalConnections, 1);
        atomicOp!"+="(activeConnections, 1);
        
        scope(exit)
        {
            const remaining = atomicOp!"-="(activeConnections, 1);
            safeClose(conn);
            static if (!USE_WORKER_POOL)
                if (remaining == 0 && atomicLoad(shuttingDown)) stopRequested.emit();
            
            // Check if we should exit overload state (hysteresis)
            checkOverloadRecovery();
        }
        
        try
        {
            processConnection(conn, retired);
        }
        catch (Exception e)
        {
            atomicOp!"+="(totalErrors, 1);
        }
    }
    
    /// Check backpressure state and decide whether to accept connection
    /// Returns: true if connection should be accepted, false if rejected
    private bool checkAndUpdateBackpressure(TCPConnection conn) @safe nothrow
    {
        // Skip if maxConnections is 0 (unlimited)
        if (config.maxConnections == 0) return true;
        
        auto currentActive = atomicLoad(activeConnections);
        auto highMark = getConnectionHighWaterMark();
        auto lowMark = getConnectionLowWaterMark();
        
        // Check if we're already in overload state
        if (atomicLoad(inOverloadState))
        {
            // In overload: only accept if we've recovered below low water mark
            if (currentActive < lowMark)
            {
                // Recovery! Exit overload state
                atomicStore(inOverloadState, false);
                // Fall through to accept connection
            }
            else
            {
                // Still overloaded - reject
                rejectConnectionOverload(conn);
                return false;
            }
        }
        
        // Check if we should enter overload state
        if (currentActive >= highMark)
        {
            // Enter overload state
            if (!atomicLoad(inOverloadState))
            {
                atomicStore(inOverloadState, true);
                atomicOp!"+="(overloadStateTransitions, 1);
            }
            
            rejectConnectionOverload(conn);
            return false;
        }
        
        // Check hard limit
        if (currentActive >= config.maxConnections)
        {
            rejectConnectionOverload(conn);
            return false;
        }
        
        return true;
    }
    
    /// Check if we should exit overload state (called on connection close)
    private void checkOverloadRecovery() @safe nothrow
    {
        if (!atomicLoad(inOverloadState)) return;
        
        auto currentActive = atomicLoad(activeConnections);
        auto lowMark = getConnectionLowWaterMark();
        
        if (currentActive < lowMark)
        {
            atomicStore(inOverloadState, false);
        }
    }
    
    /// Reject connection due to overload
    private void rejectConnectionOverload(TCPConnection conn) @safe nothrow
    {
        atomicOp!"+="(rejectedOverload, 1);
        
        final switch (config.overloadBehavior)
        {
            case OverloadBehavior.reject503:
                send503Response(conn);
                safeClose(conn);
                break;
                
            case OverloadBehavior.closeConnection:
                safeClose(conn);
                break;
                
            case OverloadBehavior.queueRequest:
                // TODO: Implement request queuing in future version
                // For now, fall back to 503
                send503Response(conn);
                safeClose(conn);
                break;
        }
    }
    
    /// Send HTTP 503 response with Retry-After header
    private void send503Response(TCPConnection conn) @trusted nothrow
    {
        try
        {
            import std.format : format;
            
            immutable string body503 = `{"error":"Service temporarily unavailable","reason":"server_overloaded"}`;
            auto response = format(
                "HTTP/1.1 503 Service Unavailable\r\n" ~
                "Content-Type: application/json\r\n" ~
                "Retry-After: %d\r\n" ~
                "Connection: close\r\n" ~
                "Content-Length: %d\r\n" ~
                "\r\n%s",
                config.retryAfterSeconds,
                body503.length,
                body503
            );
            WriteDeadline deadline;
            deadline.initialize(config.writeTimeout);
            deadline.write(conn, cast(const(ubyte)[])response);
        }
        catch (Exception) 
        {
            // Ignore write errors on rejection
        }
    }
    
    private void processConnection(TCPConnection conn, shared(bool)* retired) @trusted
    {
        // Set timeouts
        conn.readTimeout = config.readTimeout;
        WriteDeadline writeDeadline;
        writeDeadline.initialize(config.writeTimeout);
        
        auto maxHeader = config.maxHeaderSize;
        auto maxBody = config.maxBodySize;
        auto maxRequests = config.maxRequestsPerConnection;
        
        // Initial buffer for headers (from pool for zero-GC)
        static BufferPool _pool;
        if (_pool is null) _pool = new BufferPool();
        ubyte[] buffer = _pool.acquire(BufferSize.MEDIUM);  // 16KB from pool
        scope(exit) _pool.release(buffer);
        size_t buffered = 0;
        RequestFramer framer = RequestFramer(maxHeader, maxBody);
        uint requestCount = 0;
        
        // Keep-alive loop
        while (acceptsRequest(retired))
        {
            // Check max requests per connection
            if (maxRequests > 0 && requestCount >= maxRequests)
                break;
            
            // Update timeout: first request uses readTimeout, subsequent use keepAliveTimeout
            if (requestCount > 0)
                conn.readTimeout = config.keepAliveTimeout;
            
            FrameResult frame;
            readLoop: while (true)
            {
                frame = framer.inspect(buffer[0 .. buffered]);
                if (frame.status != FrameStatus.incomplete)
                    break readLoop;

                if (buffered >= buffer.length)
                {
                    size_t maxRequestSize = maxHeader;
                    if (maxBody > size_t.max - maxRequestSize)
                        maxRequestSize = size_t.max;
                    else
                        maxRequestSize += maxBody;

                    // Allow bounded chunk metadata and trailers in addition to
                    // the decoded body limit.
                    if (maxRequestSize != size_t.max)
                    {
                        if (maxHeader > size_t.max - maxRequestSize)
                            maxRequestSize = size_t.max;
                        else
                            maxRequestSize += maxHeader;
                    }

                    if (buffer.length >= maxRequestSize)
                    {
                        atomicOp!"+="(rejectedBodyTooLarge, 1);
                        auto writer = ResponseWriter(
                            conn,
                            &shuttingDown,
                            &writeDeadline
                        );
                        writer.writeError(413, "Payload Too Large");
                        return;
                    }

                    auto newSize = buffer.length > maxRequestSize / 2
                        ? maxRequestSize
                        : buffer.length * 2;
                    auto newBuf = _pool.acquire(newSize);
                    if (newBuf.ptr is null)
                    {
                        atomicOp!"+="(totalErrors, 1);
                        auto writer = ResponseWriter(
                            conn,
                            &shuttingDown,
                            &writeDeadline
                        );
                        writer.writeError(500, "Internal Server Error");
                        return;
                    }

                    newBuf[0 .. buffered] = buffer[0 .. buffered];
                    _pool.release(buffer);
                    buffer = newBuf;
                }

                try
                {
                    auto chunk = conn.peek();
                    if (!chunk.length)
                    {
                        const result = conn.waitForDataEx(conn.readTimeout);
                        if (!acceptsRequest(retired)) return;
                        final switch (result)
                        {
                            case WaitForDataStatus.dataAvailable:
                                chunk = conn.peek();
                                break;
                            case WaitForDataStatus.noMoreData:
                                if (buffered) atomicOp!"+="(totalErrors, 1);
                                return;
                            case WaitForDataStatus.timeout:
                                if (buffered) atomicOp!"+="(rejectedTimeout, 1);
                                return;
                        }
                    }

                    auto toCopy = min(chunk.length, buffer.length - buffered);
                    buffer[buffered .. buffered + toCopy] = chunk[0 .. toCopy];
                    conn.skip(toCopy);
                    buffered += toCopy;
                }
                catch (Exception)
                {
                    if (buffered == 0)
                        return;
                    atomicOp!"+="(totalErrors, 1);
                    return;
                }
            }

            final switch (frame.status)
            {
                case FrameStatus.headerTooLarge:
                {
                    atomicOp!"+="(rejectedHeadersTooLarge, 1);
                    auto writer = ResponseWriter(
                        conn,
                        &shuttingDown,
                        &writeDeadline
                    );
                    writer.writeError(431, "Request Header Fields Too Large");
                    return;
                }

                case FrameStatus.bodyTooLarge:
                {
                    atomicOp!"+="(rejectedBodyTooLarge, 1);
                    auto writer = ResponseWriter(
                        conn,
                        &shuttingDown,
                        &writeDeadline
                    );
                    writer.writeError(413, "Payload Too Large");
                    return;
                }

                case FrameStatus.badRequest:
                {
                    auto writer = ResponseWriter(
                        conn,
                        &shuttingDown,
                        &writeDeadline
                    );
                    writer.writeError(400, "Bad Request");
                    return;
                }

                case FrameStatus.complete:
                    break;

                case FrameStatus.incomplete:
                    return;
            }
            
            // Parse HTTP request
            HTTPRequest request;
            try
            {
                request = HTTPRequest.parse(buffer[0 .. frame.messageLength]);
            }
            catch (Exception)
            {
                auto writer = ResponseWriter(
                    conn,
                    &shuttingDown,
                    &writeDeadline
                );
                writer.writeError(400, "Bad Request");
                break;
            }
            
            if (request.hasError() || !request.isComplete())
            {
                auto writer = ResponseWriter(
                    conn,
                    &shuttingDown,
                    &writeDeadline
                );
                writer.writeError(400, "Bad Request");
                break;
            }

            if (framer.usesChunkedEncoding())
            {
                auto decodedBody = framer.decodeChunkedBodyInPlace(
                    buffer[0 .. frame.messageLength]
                );
                if (decodedBody.ptr is null)
                {
                    auto writer = ResponseWriter(
                        conn,
                        &shuttingDown,
                        &writeDeadline
                    );
                    writer.writeError(400, "Bad Request");
                    break;
                }
                request.setBodyView(decodedBody);
            }
            
            // Check Content-Length against maxBodySize
            auto contentLengthStr = request.getHeader("content-length");
            if (contentLengthStr.length > 0)
            {
                try
                {
                    auto contentLength = contentLengthStr.to!size_t;
                    if (contentLength > maxBody)
                    {
                        atomicOp!"+="(rejectedBodyTooLarge, 1);
                        auto writer = ResponseWriter(
                            conn,
                            &shuttingDown,
                            &writeDeadline
                        );
                        writer.writeError(413, "Payload Too Large");
                        return;
                    }
                }
                catch (Exception) {}
            }
            
            // Admit the completed request. A stop during its read cannot hand
            // new work to the application, including on an old keep-alive.
            if (!acceptsRequest(retired)) return;
            requestCount++;
            atomicOp!"+="(totalRequests, 1);

            // Decide connection lifetime before building the response so the
            // wire-level header matches what the server will actually do.
            bool keepAlive = request.shouldKeepAlive();
            if (maxRequests > 0 && requestCount >= maxRequests)
                keepAlive = false;
            
            // === IN-FLIGHT REQUEST LIMIT CHECK ===
            if (config.maxInFlightRequests > 0)
            {
                auto inFlight = atomicOp!"+="(currentInFlightRequests, 1);
                
                if (inFlight > config.maxInFlightRequests)
                {
                    // Rejected work owns no permit while its error is written.
                    atomicOp!"-="(currentInFlightRequests, 1);
                    atomicOp!"+="(rejectedInFlight, 1);
                    auto writer = ResponseWriter(
                        conn,
                        &shuttingDown,
                        &writeDeadline
                    );
                    try
                    {
                        import std.format : format;
                        immutable string body429 = `{"error":"Too many requests in flight"}`;
                        auto response = format(
                            "HTTP/1.1 503 Service Unavailable\r\n" ~
                            "Content-Type: application/json\r\n" ~
                            "Retry-After: %d\r\n" ~
                            "Connection: close\r\n" ~
                            "Content-Length: %d\r\n" ~
                            "\r\n%s",
                            config.retryAfterSeconds,
                            body429.length,
                            body429
                        );
                        writeDeadline.write(
                            conn,
                            cast(const(ubyte)[])response
                        );
                    }
                    catch (SocketWriteTimeoutException)
                    {
                        atomicOp!"+="(rejectedTimeout, 1);
                        atomicOp!"+="(totalErrors, 1);
                    }
                    catch (Exception) {}
                    return;
                }
            }
            
            // The iteration owns the admitted request through dispatch and write.
            // Release on every return/break/exception, and before the next read.
            scope(exit)
            {
                if (config.maxInFlightRequests > 0)
                    atomicOp!"-="(currentInFlightRequests, 1);
            }

            // Handle request
            ubyte[] responseData;
            bool wasHijacked = false;
            
            if (handler !is null)
            {
                // Simple handler mode
                auto respBuffer = ResponseBuffer(keepAlive);
                try
                {
                    handler(&request, respBuffer);
                    responseData = respBuffer.getData();
                }
                catch (Exception)
                {
                    responseData = cast(ubyte[])"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";
                }
            }
            else if (router !is null)
            {
                auto result = handleWithRouter(&request, conn, keepAlive);
                responseData = result.data;
                wasHijacked = result.hijacked;
            }
            else
            {
                responseData = cast(ubyte[])"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";
            }
            
            // Direct transport output suppresses the buffered HTTP response.
            if (wasHijacked)
                return;
            
            // Send response
            if (responseData.length > 0)
            {
                try
                {
                    writeDeadline.write(conn, responseData);
                }
                catch (SocketWriteTimeoutException)
                {
                    atomicOp!"+="(rejectedTimeout, 1);
                    atomicOp!"+="(totalErrors, 1);
                    return;
                }
                catch (Exception)
                {
                    atomicOp!"+="(totalErrors, 1);
                    return;
                }
            }
            
            if (!keepAlive)
                break;

            auto remaining = buffered - frame.messageLength;
            if (remaining > 0)
            {
                memmove(
                    buffer.ptr,
                    buffer.ptr + frame.messageLength,
                    remaining
                );
            }
            buffered = remaining;
            framer.reset();
            
            // Update timeout for keep-alive
            conn.readTimeout = config.keepAliveTimeout;
        }
    }
    
    /// Result from handleWithRouter - includes hijack state
    private struct RouterResult
    {
        ubyte[] data;
        bool hijacked;
    }
    
    private RouterResult handleWithRouter(
        HTTPRequest* request,
        TCPConnection conn,
        bool keepAlive
    ) @trusted
    {
        Context ctx;
        ctx.request = request;
        ctx.setRawConnection(conn);  // Pass connection for hijack support
        
        auto response = HTTPResponse(200, "OK");
        ctx.response = &response;
        
        try
        {
            // Execute onRequest hooks
            _hooks.executeOnRequest(ctx);
            
            // These borrowed views remain valid while the request buffer is
            // retained by processConnection. Router matching is read-only.
            auto result = router.match(
                cast(string)request.methodRaw(),
                cast(string)request.pathRaw()
            );
            
            Handler target = &handleNotFound;
            if (result.found && result.handler !is null)
            {
                ctx.params = result.params;
                target = result.handler;
            }

            // App middleware is global: it wraps the selected route or the
            // framework fallback. Matching happens first so route parameters
            // remain available to policy code.
            if (pipeline !is null && pipeline.length > 0)
                pipeline.execute(ctx, target);
            else
                target(ctx);
            
            // Check if connection was hijacked
            if (ctx.isHijacked())
            {
                // The outer connection scope still accounts and closes it.
                return RouterResult(null, true);
            }
            
            // Execute onResponse hooks
            _hooks.executeOnResponse(ctx);
            
            auto respData = buildResponse(
                response,
                keepAlive,
                isHeadMethod(request.methodRaw())
            );
            return RouterResult(respData, false);
        }
        catch (Exception e)
        {
            // Check if hijacked before trying to send error response
            if (ctx.isHijacked())
            {
                // Cannot send error response on hijacked connection
                // Just log and return
                try { logError("Exception after hijack: " ~ e.msg); } catch (Exception) {}
                return RouterResult(null, true);
            }
            
            // Try to handle with registered exception handlers
            try
            {
                handleException(ctx, e);
                // Handler executed - return the response it set
                _hooks.executeOnResponse(ctx);
                auto respData = buildResponse(
                    response,
                    keepAlive,
                    isHeadMethod(request.methodRaw())
                );
                return RouterResult(respData, false);
            }
            catch (Exception)
            {
                // No handler found or handler failed - return 500
                auto errorResponse = HTTPResponse(500, "Internal Server Error");
                errorResponse.setHeader("Content-Type", "application/json");
                errorResponse.setBody(`{"error":"Internal Server Error"}`);
                return RouterResult(buildResponse(
                    errorResponse,
                    keepAlive,
                    isHeadMethod(request.methodRaw())
                ), false);
            }
        }
    }

    private void handleNotFound(ref Context ctx)
    {
        ctx.status(404);
        ctx.header("Content-Type", "application/json");
        ctx.send(`{"error":"Not Found"}`);
    }

    private static bool isHeadMethod(const(char)[] method) @nogc nothrow pure
    {
        return method.length == 4 &&
            (method[0] == 'H' || method[0] == 'h') &&
            (method[1] == 'E' || method[1] == 'e') &&
            (method[2] == 'A' || method[2] == 'a') &&
            (method[3] == 'D' || method[3] == 'd');
    }

    private ubyte[] buildResponse(
        ref const HTTPResponse response,
        bool keepAlive,
        bool suppressBody
    ) @trusted
    {
        enum STACK_SIZE = 4096;
        auto required = response.estimateSize(keepAlive, suppressBody);

        if (required <= STACK_SIZE)
        {
            ubyte[STACK_SIZE] stackBuf;
            auto len = response.buildInto(stackBuf[], keepAlive, suppressBody);
            if (len == required)
                return stackBuf[0 .. len].dup;
        }

        auto heapBuf = new ubyte[required];
        auto len = response.buildInto(heapBuf, keepAlive, suppressBody);
        if (len == required)
            return heapBuf;

        return cast(ubyte[])"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".dup;
    }
    
    private ubyte[] buildResponse(
        int status,
        string contentType,
        string body_,
        bool keepAlive
    ) @trusted
    {
        enum STACK_SIZE = 4096;
        
        if (body_.length + 256 <= STACK_SIZE)
        {
            ubyte[STACK_SIZE] stackBuf;
            auto len = buildResponseInto(
                stackBuf[],
                status,
                contentType,
                body_,
                keepAlive
            );
            if (len > 0)
                return stackBuf[0..len].dup;
        }
        
        auto heapBuf = new ubyte[body_.length + 512];
        auto len = buildResponseInto(
            heapBuf,
            status,
            contentType,
            body_,
            keepAlive
        );
        if (len > 0)
            return heapBuf[0..len];
        
        return cast(ubyte[])"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n".dup;
    }
}

// ============================================================================
// CONVENIENCE FUNCTIONS
// ============================================================================

/// Simple server runner (runs with default config)
void runServer(Router router, ushort port = 8080)
{
    auto config = ServerConfig.defaults();
    config.port = port;
    auto server = new Server(router, config);
    server.run();
}

/// Server runner with config
void runServer(Router router, ServerConfig config)
{
    auto server = new Server(router, config);
    server.run();
}

/// Server runner with middleware
void runServer(Router router, MiddlewarePipeline pipeline, ushort port = 8080)
{
    auto config = ServerConfig.defaults();
    config.port = port;
    auto server = new Server(router, pipeline, config);
    server.run();
}

/// Server runner with middleware and config
void runServer(Router router, MiddlewarePipeline pipeline, ServerConfig config)
{
    auto server = new Server(router, pipeline, config);
    server.run();
}
