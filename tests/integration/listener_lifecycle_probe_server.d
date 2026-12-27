/+ dub.sdl:
    name "aurora_listener_lifecycle"
    dependency "aurora" path="../.."
+/
module tests.integration.listener_lifecycle_probe_server;

import aurora;
import aurora.runtime.server : RequestHandler, ResponseBuffer;
import core.thread : Thread;
import core.time : msecs, seconds;
import std.conv : to;
import std.file : exists, write;
import std.path : buildPath;
import std.stdio : writeln;
import vibe.core.core : runTask, sleep;

// A stopped App is reused after a real bind failure; no mock listener or driver.
void main(string[] args)
{
    auto cfg = ServerConfig.defaults();
    cfg.host = "127.0.0.1";
    cfg.port = to!ushort(args[1]);
    cfg.numWorkers = to!uint(args[2]);
    auto mode = args[3], dir = args[4];
    if (mode == "retire" || mode == "retire-graceful" || mode == "retire-deadline")
    {
        import core.atomic : atomicLoad, atomicOp;
        Server server;
        shared uint late;
        uint runs;
        void serve(scope HTTPRequest* rq, scope ref ResponseBuffer response) @trusted
        {
            if (rq.pathRaw() == "/late") atomicOp!"+="(late, 1u);
            if (rq.pathRaw() == "/in-flight")
            {
                write(buildPath(dir, "in-flight"), "admitted");
                while (!exists(buildPath(dir, "release"))) sleep(2.msecs);
            }
            response.write(200, "text/plain", "ready");
        }
        RequestHandler handle = &serve;
        server = new Server(handle, cfg);
        server.hooks.onStart(() {
            const pass = ++runs;
            runTask(() nothrow {
                try
                {
                    auto stopFile = buildPath(dir, pass == 1 ? "stop-first" : "stop-second");
                    while (!exists(stopFile)) sleep(2.msecs);
                    if (mode != "retire" && pass == 1)
                    {
                        runTask(() nothrow {
                            try
                            {
                                while (!server.isShuttingDown) sleep(2.msecs);
                                write(buildPath(dir, "draining"), "closed admission");
                            }
                            catch (Exception) {}
                        });
                        import core.time : MonoTime;
                        const before = MonoTime.currTime;
                        server.gracefulStop(mode == "retire-deadline" ? 250.msecs : 4.seconds);
                        if (mode == "retire-deadline")
                            write(buildPath(dir, "elapsed-ms"),
                                  to!string((MonoTime.currTime - before).total!"msecs"));
                    }
                    else server.stop();
                }
                catch (Exception) { server.stop(); }
            });
        });
        server.run();
        write(buildPath(dir, "returned"), "first run stopped");
        // Keep the control thread's event loop available between runs too.
        while (!exists(buildPath(dir, "restart"))) sleep(2.msecs);
        server.run();
        if (atomicLoad(late) != 0) throw new Exception("retired connection called handler");
        writeln("RETIRED ", server.getRequests());
        return;
    }
    if (mode == "drain")
    {
        Server server;
        string drainFailure;
        void serve(scope HTTPRequest* rq, scope ref ResponseBuffer response) @trusted
        {
            if (rq.pathRaw() == "/drain")
            {
                // Begin a graceful shutdown while this valid request is still active.
                runTask(() nothrow {
                    try { server.gracefulStop(2.seconds); }
                    catch (Exception e) { drainFailure = e.msg; server.stop(); }
                });
            }
            response.write(200, "text/plain", "ready");
        }
        RequestHandler handle = &serve;
        server = new Server(handle, cfg);
        server.run();
        if (drainFailure !is null) throw new Exception(drainFailure);
        if (server.isRunning || server.getActiveConnections() != 0)
            throw new Exception("incomplete drain");
        writeln("DRAINED");
        return;
    }
    auto app = new App(cfg);
    uint starts, stops;
    app.onStart(() {
        starts++;
        if (mode == "early") app.stop();
        if (mode == "timer")
            runTask(() nothrow {
                try { sleep(1.msecs); app.stop(); } catch (Exception) {}
            });
    });
    app.onStop(() { stops++; });
    app.get("/", (ref Context ctx) { ctx.send("ready"); });
    app.get("/stop", (ref Context ctx) {
        write(buildPath(dir, "handler"), "entered");
        app.stop();
    });
    if (mode == "retry")
    {
        try { app.listen(); }
        catch (Exception e) {
            if (app.isRunning || starts != 1 || stops != 1)
                throw new Exception("incomplete cleanup after failed bind");
            write(buildPath(dir, "failure"), e.msg);
        }
        if (!exists(buildPath(dir, "failure"))) throw new Exception("bind unexpectedly succeeded");
        while (!exists(buildPath(dir, "retry"))) Thread.sleep(2.msecs);
    }
    app.listen();
    uint wanted = mode == "retry" ? 2 : 1;
    if (app.isRunning || starts != wanted || stops != wanted)
        throw new Exception("unexpected lifecycle on return");
    writeln("RETURNED ", starts, " ", stops);
}
