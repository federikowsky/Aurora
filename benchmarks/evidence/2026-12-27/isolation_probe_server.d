/+ dub.sdl:
    name "aurora_isolation_probe"
    dependency "aurora" path="../.."
+/
module tests.integration.isolation_probe_server;

import aurora;
import core.thread : Thread;
import core.time : msecs, seconds;
import std.conv : to;
import std.file : exists, write;
import std.path : buildPath;
import std.stdio : writeln;
import vibe.core.core : setupWorkerThreads, runWorkerTaskH, workerThreadCount;
extern(C) int gettid() nothrow @nogc;
private void ping(shared(int)* seen) nothrow {
    import core.atomic : atomicStore;
    atomicStore(*seen, gettid());
}

void main(string[] args)
{
    import core.atomic : atomicLoad;
    string dir = args[3];
    setupWorkerThreads(1);
    shared int before, after;
    runWorkerTaskH(&ping, &before).joinUninterruptible();
    void serve(ushort port, uint workers, string label)
    {
        auto cfg = ServerConfig.defaults();
        cfg.host = "127.0.0.1"; cfg.port = port; cfg.numWorkers = workers;
        cfg.keepAliveTimeout = 12.seconds;
        auto app = new App(cfg);
        app.get("/", (ref Context ctx) { ctx.send(label ~ ":" ~ to!string(gettid())); });
        app.get("/stop", (ref Context ctx) {
            app.stop();
        });
        if (label == "A" && args.length > 4) {
            try { app.listen(); }
            catch (Exception e) { write(buildPath(dir,"bind-error"), e.msg); }
            if (!exists(buildPath(dir,"bind-error"))) throw new Exception("occupied port accepted");
            while (!exists(buildPath(dir, "retry"))) Thread.sleep(2.msecs);
        }
        app.listen();
        write(buildPath(dir,label), "returned");
    }
    auto ta = new Thread(() { serve(to!ushort(args[1]), 2, "A"); });
    auto tb = new Thread(() { serve(to!ushort(args[2]), 1, "B"); });
    ta.start(); tb.start(); ta.join(); tb.join();
    runWorkerTaskH(&ping, &after).joinUninterruptible();
    if (workerThreadCount != 1 || atomicLoad(before) != atomicLoad(after))
        throw new Exception("existing worker pool changed");
    writeln("OK global-worker=", atomicLoad(after));
}
