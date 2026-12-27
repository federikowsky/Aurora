module retirement_allocation;
import aurora;
import core.memory : GC;
import std.conv : to;
import std.stdio : writefln;
extern(C) int gettid() nothrow @nogc;
void main(string[] args)
{
    enum warm = 256, operations = 4096;
    auto config = ServerConfig.defaults();
    config.host = "127.0.0.1"; config.port=to!ushort(args[1]); config.numWorkers=1;
    config.maxRequestsPerConnection=0;
    auto app = new App(config);
    uint serial; int tid; ulong start, used; size_t collections, delta;
    app.get("/sample", (ref Context ctx) {
        ++serial;
        if (serial == warm + 1) {
            tid = gettid(); start = GC.allocatedInCurrentThread;
            collections = GC.profileStats.numCollections;
        }
        if (serial == warm + operations + 1) {
            used = GC.allocatedInCurrentThread - start;
            delta = GC.profileStats.numCollections - collections;
            if (gettid() != tid) throw new Exception("serving thread changed");
        }
        ctx.send("ok");
    });
    const ownerStart = GC.allocatedInCurrentThread;
    app.listen();
    const ownerBytes = GC.allocatedInCurrentThread - ownerStart;
    if (serial != warm + operations + 1 || tid == 0) throw new Exception("incomplete sample");
    writefln("RESULT %s %s %s %s %s %s", serial, operations, used, delta, ownerBytes, tid);
}
