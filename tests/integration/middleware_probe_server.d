#!/usr/bin/env dub
/+ dub.sdl:
    name "aurora_middleware_probe_server"
    dependency "aurora" path="../.."
+/
module tests.integration.middleware_probe_server;

import aurora;
import WebMiddleware = aurora.web.middleware;
import core.time : msecs, seconds;
import std.conv : to;
import std.file : exists, write;
import std.path : buildPath;
import vibe.core.core : runTask, sleep;

final class ProbeError : Exception
{
    this() { super("probe failure"); }
}

private final class Trace { string value = "G"; }
private struct Input { string name; int count = 7; }

void main(string[] args)
{
    auto config = ServerConfig.defaults();
    config.host = "127.0.0.1";
    config.port = to!ushort(args[1]);
    config.numWorkers = args.length > 3 ? to!uint(args[3]) : 1;
    config.maxConnections = 0;
    config.maxInFlightRequests = 0;
    config.readTimeout = 3.seconds;
    auto directory = args[2];

    auto app = new App(config);
    app.get("/request-count", (ref Context ctx) { ctx.send(app.totalRequests().to!string); });

    app.use((ref Context ctx, WebMiddleware.NextFunction next) {
        ctx.storage.set("order", ctx.storage.get!int("order") + 1);
        ctx.header("X-Global-Policy", "executed");
        next();
        ctx.storage.set("order", ctx.storage.get!int("order") + 1);
        ctx.header("X-Execution-Order", ctx.storage.get!int("order").to!string);
    });

    app.use((ref Context ctx, WebMiddleware.NextFunction next) {
        ctx.storage.set("order", ctx.storage.get!int("order") + 1);

        auto method = cast(string) ctx.request.methodRaw();
        auto path = cast(string) ctx.request.pathRaw();
        if (method == "OPTIONS" && ctx.request.hasHeader("Origin"))
        {
            ctx.status(204).header("X-Preflight-Policy", "handled");
        }
        else if (path == "/blocked")
        {
            ctx.status(401).send("blocked");
        }
        else
        {
            next();
        }

        ctx.storage.set("order", ctx.storage.get!int("order") + 1);
    });

    // A cheap observable trace from each scope, independent of URI or verb.
    WebMiddleware.Middleware mark(string name) {
        return (ref Context ctx, scope WebMiddleware.NextFunction next) {
            ctx.storage.get!Trace("trace").value ~= name;
            next();
            ctx.storage.get!Trace("trace").value ~= "/" ~ name;
        };
    }
    app.use((ref Context ctx, scope WebMiddleware.NextFunction next) {
        ctx.storage.set("trace", new Trace);
        scope(exit) ctx.header("X-Scopes", ctx.storage.get!Trace("trace").value);
        next();
    });
    WebMiddleware.Middleware requireRole = (ref Context ctx, scope WebMiddleware.NextFunction next) {
        if (ctx.request.getHeader("X-Probe-Role") != "admin") {
            ctx.storage.get!Trace("trace").value ~= "D";
            ctx.status(403).send("role required");
            return;
        }
        next();
    };
    void endpoint(ref Context ctx) {
        ctx.storage.get!Trace("trace").value ~= "H";
        ctx.send("item:" ~ ctx.params["id"]);
    }
    WebMiddleware.Middleware inspectId = (ref Context ctx, scope WebMiddleware.NextFunction next) {
        ctx.header("X-Local-Id", ctx.params["id"]);
        next();
    };
    app.group("/api", mark("A"), (area) {
        area.group("/admin", [requireRole, mark("B")], (admin) {
            admin.get("/items/:id", [mark("R"), inspectId], &endpoint);
            admin.post("/items/:id", &endpoint);
            admin.get("/items/fixed/detail", (ref Context ctx) { ctx.send("fixed detail"); });
            admin.addRoute("OPTIONS", "/items/:id", &endpoint);
            admin.get("/error", mark("E"), (ref Context ctx) { throw new ProbeError; });
        });
    });
    app.route("PATCH", "/direct/:id", mark("P"), &endpoint);
    app.get("/api/public", (ref Context ctx) { ctx.send("public"); });

    app.get("/ok", (ref Context ctx) {
        ctx.storage.set("order", ctx.storage.get!int("order") + 1);
        ctx.send("ok");
    });

    app.get("/blocked", (ref Context ctx) {
        ctx.send("handler must not execute");
    });

    app.get("/users/:id", (ref Context ctx) {
        ctx.storage.set("order", ctx.storage.get!int("order") + 1);
        ctx.header("X-Route-Id", ctx.params["id"]);
        ctx.send("user");
    });

    auto nested = new Router("/api");
    nested.get("/nested", (ref Context ctx) {
        ctx.storage.set("order", ctx.storage.get!int("order") + 1);
        ctx.send("nested");
    });
    app.includeRouter(nested);

    app.get("/boom", (ref Context ctx) {
        throw new ProbeError();
    });
    app.post("/readings", (ref Context ctx) {
        import aurora.schema.json : parseRaw;
        import fastjsond : Value;
        auto doc = parseRaw(ctx.request.body);
        Value first;
        long total;
        foreach (size_t i, Value reading; doc.root) {
            if (i == 0) first = reading;
            total += reading.getInt;
        }
        ctx.send(first.getInt.to!string ~ ":" ~ total.to!string);
    });
    app.post("/typed-readings", (ref Context ctx) {
        import aurora.schema.json : fromJSON;
        import aurora.schema.exceptions : ParseException;
        try {
            auto values = fromJSON!(int[])(ctx.request.body);
            long total;
            foreach (i, v; values) total += (cast(long)i + 1) * v;
            ctx.send(values.length.to!string ~ ":" ~ total.to!string);
        } catch (ParseException e) {
            ctx.status(422).send(e.msg);
        }
    });
    app.post("/mapped", (ref Context ctx) {
        import aurora.schema.json : fromJSON;
        import aurora.schema.exceptions : ParseException;
        try {
            auto value = fromJSON!Input(ctx.request.body);
            ctx.send(value.count.to!string);
        } catch (ParseException e) {
            ctx.status(422).send(e.msg);
        }
    });
    auto input = new WebMiddleware.ValidationMiddleware!Input;
    input.onValidated = (Input value) {
        if (value.name == "reserved")
            throw new WebMiddleware.ValidationException("reserved by the application");
    };
    app.post("/validated/:outcome",
        (ref Context ctx, scope WebMiddleware.NextFunction next) { input.handle(ctx, next); },
        (ref Context ctx) {
            ctx.header("X-Endpoint", "ran");
            if (ctx.params["outcome"] == "handled") throw new ProbeError;
            if (ctx.params["outcome"] == "unexpected") throw new Exception("endpoint failure");
            ctx.send("accepted");
        });
    app.addExceptionHandler!(WebMiddleware.ValidationException)(
        (ref Context ctx, WebMiddleware.ValidationException error) { ctx.status(409).send("reserved"); });
    app.addExceptionHandler!ProbeError((ref Context ctx, ProbeError error) {
        ctx.status(418).send("handled");
    });

    app.onStart(() {
        runTask(() nothrow {
            try
            {
                while (!exists(buildPath(directory, "stop"))) sleep(2.msecs);
                app.stop();
            }
            catch (Exception) {}
        });
    });

    app.listen();
    write(buildPath(directory, "stopped"), "listen returned");
}
