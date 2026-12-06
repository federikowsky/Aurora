/+ dub.sdl:
    name "pool_alloc"
    dependency "aurora" path="../.."
+/
module aurora_pool_setup_evidence;
import aurora.runtime.worker : WorkerPool;
import core.memory : GC;
import std.stdio : writefln;
import aurora.runtime.server : Server, ServerConfig, RequestHandler;
import aurora.http : HTTPRequest;
import aurora.runtime.server : ResponseBuffer;
void main()
{
    enum count = 1024;
    foreach (workers; [1u, 2u]) {
        auto held = new WorkerPool[count];
        foreach (i; 0 .. 64) held[i] = new WorkerPool(workers, 0, "127.0.0.1", null);
        GC.collect();
        auto collections = GC.profileStats.numCollections;
        GC.disable();
        auto before = GC.allocatedInCurrentThread;
        foreach (ref slot; held) slot = new WorkerPool(workers, 0, "127.0.0.1", null);
        auto used = GC.allocatedInCurrentThread - before;
        auto during = GC.profileStats.numCollections - collections;
        GC.enable();
        foreach (p; held) if (p is null || p.numWorkers != workers) throw new Exception("incomplete setup");
        writefln("pool,%s,%s,%s,%s",workers,count,used,during);
    }

    ServerConfig cfg=ServerConfig.defaults();
    void normal(scope HTTPRequest* rq, scope ref ResponseBuffer resp) @trusted { resp.write(200,"text/plain","ready"); }
    RequestHandler h=&normal;
    auto held = new Server[count];
    foreach(i;0..64) held[i]=new Server(h,cfg);
    GC.collect();
    auto collections=GC.profileStats.numCollections; GC.disable();
    auto before=GC.allocatedInCurrentThread;
    foreach(ref obj;held) obj=new Server(h,cfg);
    auto used=GC.allocatedInCurrentThread-before;
    auto during=GC.profileStats.numCollections-collections;
    GC.enable();
    foreach(obj;held) if(obj is null || obj.isRunning) throw new Exception("incomplete setup");
    writefln("server,0,%s,%s,%s",count,used,during);
}
