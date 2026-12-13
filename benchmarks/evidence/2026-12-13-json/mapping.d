/+ dub.sdl:
    name "aurora_typed_mapping_cost"
    dependency "aurora" path="../../.."
+/
module mapping_profile;
import aurora.schema.json : fromJSON;
import core.memory : GC;
import std.datetime.stopwatch : StopWatch, AutoStart;
import std.stdio : writefln;
struct Counts { int qty; }
struct Named { string name; int qty; }
struct ReadOnly { const(char)[] name; int qty; }
struct Cart { Named customer; uint[] widths; }
size_t number(){auto a=fromJSON!Counts(`{"qty":42}`);return a.qty;}
size_t owned(){auto a=fromJSON!Named(`{"name":"coffee","qty":42}`);return a.name.length+a.qty;}
size_t readOnly(){auto a=fromJSON!ReadOnly(`{"name":"coffee","qty":42}`);return a.name.length+a.qty;}
size_t cart(){auto a=fromJSON!Cart(`{"customer":{"name":"coffee","qty":42},"widths":[1,2,3]}`);return a.customer.qty+a.customer.name.length+a.widths[2];}
void measure(alias work)(string name, size_t expected) {
    foreach(i;0..3000) if(work()!=expected) throw new Exception("warmup value");
    GC.collect();
    const before=GC.allocatedInCurrentThread(), collections=GC.profileStats().numCollections;
    auto w=StopWatch(AutoStart.yes); size_t errors,sum;
    foreach(i;0..30000) {auto v=work(); if(v!=expected) errors++; sum+=v;}
    w.stop();
    const after=GC.allocatedInCurrentThread(), endCollections=GC.profileStats().numCollections;
    writefln("%s,30000,%s,%s,%s,%s,%s",name,w.peek.total!"nsecs",after-before,endCollections-collections,errors,sum);
    if(errors) throw new Exception("incorrect result");
}
void main() {measure!number("integer",42);measure!owned("string",48);measure!readOnly("const-slice",48);measure!cart("nested",51);}
