#!/usr/bin/env dub
/+ dub.sdl:
    name "aurora_validation_cost"
    dependency "aurora" path="../.."
+/
module app;
import aurora.http : HTTPRequest, HTTPResponse;
import aurora.web.context : Context;
import mw = aurora.web.middleware.validation;
import core.memory : GC;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.stdio : writefln;
struct Input { string name; }
void main() {
    auto validator = new mw.ValidationMiddleware!Input;
    validator.onValidated = (Input input) { if(input.name != "Ada") throw new Exception("wrong value"); };
    enum size_t n = 10_000, warm = 1_000;
    foreach(caseNo, body; [`{"name":"Ada"}`, `{"name":1}`]) {
        import std.conv : to;
        auto raw = cast(ubyte[]) ("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: " ~ body.length.to!string ~ "\r\n\r\n" ~ body).dup;
        void dispatch() {
            auto req = HTTPRequest.parse(raw);
            if (!req.isComplete()) throw new Exception("incomplete HTTP request");
            HTTPResponse resp; Context ctx; ctx.request = &req; ctx.response = &resp;
            void endpoint() { ctx.send("accepted"); }
            validator.handle(ctx, &endpoint);
            if (caseNo == 0) {
                if(resp.getStatus()!=200 || resp.getBody()!="accepted") throw new Exception("unexpected success response");
            } else if(resp.getStatus()!=400 || resp.getBody()!=`{"error":"Field 'name' must be string","status":400}` ||
                      resp.getHeaders.get("Content-Type","")!="application/json") throw new Exception("unexpected validation response: "~resp.getBody());
        }
        foreach(i;0..warm) dispatch();
        GC.collect();
        auto count=GC.profileStats.numCollections;
        auto allocated=GC.allocatedInCurrentThread();
        auto timer=StopWatch(AutoStart.yes);
        foreach(i;0..n) dispatch();
        timer.stop();
        auto bytes=GC.allocatedInCurrentThread()-allocated;
        auto collections=GC.profileStats.numCollections-count;
        writefln("%s,%s,%s,%s,%s,%s",caseNo==0?"valid":"wrong-type",n,warm,timer.peek.total!"nsecs",bytes,collections);
    }
}
