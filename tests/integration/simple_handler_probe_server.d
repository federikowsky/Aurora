#!/usr/bin/env dub
/+ dub.sdl:
    name "aurora_simple_handler_probe_server"
    dependency "aurora" path="../.."
+/
module tests.integration.simple_handler_probe_server;

import aurora.http : HTTPRequest;
import aurora.runtime.server : RequestHandler, ResponseBuffer, Server, ServerConfig;
import core.time : msecs;
import std.conv : to;
import std.file : exists, write;
import std.format : format;
import std.path : buildPath;
import vibe.core.core : runTask, sleep;

void main(string[] args)
{
    auto config = ServerConfig.defaults();
    config.host = "127.0.0.1";
    config.port = to!ushort(args[1]);
    config.numWorkers = to!uint(args[3]);
    config.maxHeaderSize = 192;
    config.maxBodySize = 4;
    config.readTimeout = 300.msecs;
    config.keepAliveTimeout = 300.msecs;
    auto directory = args[2];

    Server server;
    void handler(scope HTTPRequest* request, scope ref ResponseBuffer writer) @trusted
    {
        if (request.pathRaw() == "/stats")
            writer.write(200, "text/plain", format("%d %d %d %d %d",
                server.getRequests(), server.getRejectedHeadersTooLarge(),
                server.getRejectedBodyTooLarge(), server.getRejectedTimeout(),
                server.getErrors()));
        else if (request.pathRaw() == "/error")
            writer.write(500, "text/plain", "application response");
        else
            writer.write(200, "text/plain", "simple handler");
    }

    RequestHandler requestHandler = &handler;
    server = new Server(requestHandler, config);
    server.hooks.onStart(() {
        runTask(() nothrow {
            try
            {
                while (!exists(buildPath(directory, "stop"))) sleep(2.msecs);
                server.stop();
            }
            catch (Exception) {}
        });
    });
    server.run();
    write(buildPath(directory, "stopped"), "run returned");
}
