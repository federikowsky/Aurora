module array_cost;
import aurora.schema.json : fromJSON;
import core.memory : GC;
import std.range : iota;
import std.algorithm.iteration : map;
import std.array : join;
import std.conv : to;
import std.datetime.stopwatch : StopWatch, AutoStart;
import std.stdio : writefln;

version (CountNew) {
    extern(C) nothrow @nogc ulong countedCalls();
    extern(C) nothrow @nogc ulong countedBytes();
}

int main() {
    immutable sizes=[0,1,4,32,256,2048];
    immutable repeats=[60000,60000,40000,12000,750,28];
    foreach(i,n;sizes) {
        auto body = "[" ~ iota(n).map!(v => (v - 7).to!string).join(",") ~ "]";
        long check(int[] a) {
            if (a.length!=n) throw new Exception("wrong length");
            long sum; foreach(j,x;a) { if (x != cast(int)j - 7) throw new Exception("wrong element"); sum+=x; }
            return sum;
        }
        auto warm = (repeats[i]+9) / 10;
        foreach(_;0..warm) check(fromJSON!(int[])(body));
        GC.collect();
        auto before=GC.allocatedInCurrentThread, coll=GC.profileStats.numCollections;
        version (CountNew) { auto calls=countedCalls(), requested=countedBytes(); }
        long work;
        auto w=StopWatch(AutoStart.yes);
        foreach(_;0..repeats[i]) work+=check(fromJSON!(int[])(body));
        w.stop();
        auto bytes=GC.allocatedInCurrentThread-before, collections=GC.profileStats.numCollections-coll;
        version (CountNew) { long events=countedCalls()-calls, native=countedBytes()-requested; }
        else { long events=-1, native=-1; }
        writefln("%s,%s,%s,%s,%s,%s,%s,%s,%s,%s", n,body.length,warm,repeats[i],
                 w.peek.total!"nsecs",bytes,collections,events,native,work);
    }
    return 0;
}
