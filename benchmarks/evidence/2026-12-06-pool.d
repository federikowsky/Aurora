/+ dub.sdl:
    name "pool_alloc"
    dependency "aurora" path="../.."
+/
import aurora.runtime.worker : WorkerPool;
import core.memory : GC;
import std.stdio : writefln;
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
        writefln("%s,%s,%s,%s",workers,count,used,during);
    }
}
