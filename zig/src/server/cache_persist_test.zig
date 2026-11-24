//! cache_persist: parsed and refused like gufo's, passed to the engine, echoed, and kept out of the request log.
const std = @import("std");
const api = @import("engine_api");
const server = @import("root.zig");
const routes = @import("routes.zig");
const Conn = @import("http_conn.zig").Conn;
const RoleText = @import("shared_messages_test.zig").RoleText;

/// Keeps the last request's cache_persist, then finishes at once.
const Capture = struct {
    persist: ?bool = null,

    fn engine(e: *@This()) api.Engine {
        return .{ .ctx = e, .vtable = &.{ .info = info, .submit = submit, .cancel = cancel, .status = status, .memory = memory } };
    }
    fn info(_: *anyopaque) api.Info {
        return .{};
    }
    fn submit(ctx: *anyopaque, id: api.Id, request: *const api.Request, sink: api.Sink) api.SubmitError!void {
        const e: *Capture = @ptrCast(@alignCast(ctx));
        e.persist = request.cache_persist;
        sink.event(sink.ctx, id, &.{ .prefilled = 0 });
        sink.event(sink.ctx, id, &.{ .tokens = &.{ 'o', 'k' } });
        sink.event(sink.ctx, id, &.{ .finished = .{ .reason = .stop } });
    }
    fn cancel(_: *anyopaque, _: api.Id) void {}
    fn status(_: *anyopaque, out: *api.Status, _: []u32) void {
        out.* = .{};
    }
    fn memory(_: *anyopaque, _: bool) ?api.Memory {
        return null;
    }
};

/// The reply to one POST (status line, headers and body, as much as arrives within 500 ms), in `out`.
pub fn post(srv: *server.Server, path: []const u8, body: []const u8, out: []u8) ![]const u8 {
    var pair: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) return error.SocketPair;
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);
    const head = try std.fmt.allocPrint(std.testing.allocator, "POST {s} HTTP/1.1\r\nHost: t\r\nContent-Length: {d}\r\n\r\n", .{ path, body.len });
    defer std.testing.allocator.free(head);
    for ([_][]const u8{ head, body }) |part| {
        var sent: usize = 0;
        while (sent < part.len) {
            const n = std.c.write(pair[0], part[sent..].ptr, part.len - sent);
            if (n <= 0) return error.Closed;
            sent += @intCast(n);
        }
    }
    var conn = try Conn.init(std.testing.allocator, pair[1], "test");
    defer conn.deinit();
    conn.timeouts = .{ .idle_ms = 2000, .read_ms = 2000, .write_ms = 2000 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    if (try conn.readRequest(arena.allocator(), false) != .ready) return error.BadRequest;
    routes.dispatch(srv, &conn, arena.allocator());
    var got: usize = 0;
    while (got < out.len) {
        var pollfd = [_]std.posix.pollfd{.{ .fd = pair[0], .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pollfd, if (got == 0) 500 else 50) == 0) break;
        const n = try std.posix.read(pair[0], out[got..]);
        if (n == 0) break;
        got += n;
    }
    if (got < "HTTP/1.1 200".len) return error.NoReply;
    return out[0..got];
}

pub fn statusOf(reply: []const u8) !u16 {
    return std.fmt.parseInt(u16, reply["HTTP/1.1 ".len..][0..3], 10);
}

pub fn has(reply: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, reply, needle) != null;
}

fn testServer(text: *RoleText, backend: *Capture, log: ?[]const u8) !*server.Server {
    return server.Server.init(std.testing.allocator, std.testing.io, backend.engine(), text.text(), .{
        .served_name = "m",
        .model_ids = &.{"m"},
        .enable_thinking = false,
        .use_drafts = false,
        .request_log = log,
    }, null);
}

fn chatBody(field: []const u8, stream: bool) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "{{\"model\":\"m\",\"max_tokens\":2,\"messages\":[{{\"role\":\"user\",\"content\":\"hi\"}}]{s}{s}}}", .{ field, if (stream) ",\"stream\":true,\"stream_options\":{\"include_usage\":true}" else "" });
}

test "cache_persist: absent, null and true persist, false does not; a reply to a request with the field echoes it" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    const Case = struct { field: []const u8, want: bool };
    for ([_]Case{
        .{ .field = "", .want = true },
        .{ .field = ",\"cache_persist\":null", .want = true },
        .{ .field = ",\"cache_persist\":true", .want = true },
        .{ .field = ",\"cache_persist\":false", .want = false },
    }) |case| for ([_]bool{ false, true }) |stream| {
        const body = try chatBody(case.field, stream);
        defer std.testing.allocator.free(body);
        var buf: [16384]u8 = undefined;
        backend.persist = null;
        const reply = try post(srv, "/v1/chat/completions", body, &buf);
        try std.testing.expectEqual(@as(u16, 200), try statusOf(reply));
        try std.testing.expectEqual(@as(?bool, case.want), backend.persist);
        const echo = if (case.want) "\"cache_persist\": true" else "\"cache_persist\": false";
        const n = std.mem.count(u8, reply, echo);
        // a stream echoes it on the finishing chunk and the usage chunk, never on a content delta; no field, no echo
        const sent = case.field.len > 0;
        try std.testing.expectEqual(@as(usize, if (!sent) 0 else if (stream) 2 else 1), n);
        if (!sent) try std.testing.expect(!has(reply, "cache_persist"));
    };
}

test "cache_persist: any value that is neither a boolean nor null is refused with invalid_cache_persist" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    for ([_][]const u8{ "\"false\"", "0", "1", "\"x\"", "2.5", "{}", "[]", "[false]" }) |v| {
        const field = try std.fmt.allocPrint(std.testing.allocator, ",\"cache_persist\":{s}", .{v});
        defer std.testing.allocator.free(field);
        const body = try chatBody(field, false);
        defer std.testing.allocator.free(body);
        var buf: [16384]u8 = undefined;
        backend.persist = null;
        const reply = try post(srv, "/v1/chat/completions", body, &buf);
        try std.testing.expectEqual(@as(u16, 400), try statusOf(reply));
        try std.testing.expect(has(reply, "invalid_cache_persist"));
        try std.testing.expect(has(reply, "'cache_persist' must be a boolean"));
        try std.testing.expectEqual(@as(?bool, null), backend.persist); // nothing reached the engine
    }
}

test "cache_persist reaches the engine from /v1/messages and /v1/responses; a bad value is refused there too" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    const Case = struct { path: []const u8, body: []const u8, status: u16, want: ?bool };
    const msgs = "{\"model\":\"m\",\"max_tokens\":2,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]";
    const resp = "{\"model\":\"m\",\"max_output_tokens\":2,\"input\":\"hi\"";
    for ([_]Case{
        .{ .path = "/v1/messages", .body = msgs ++ ",\"cache_persist\":false}", .status = 200, .want = false },
        .{ .path = "/v1/messages", .body = msgs ++ "}", .status = 200, .want = true },
        .{ .path = "/v1/messages", .body = msgs ++ ",\"cache_persist\":\"no\"}", .status = 400, .want = null },
        .{ .path = "/v1/responses", .body = resp ++ ",\"cache_persist\":false}", .status = 200, .want = false },
        .{ .path = "/v1/responses", .body = resp ++ "}", .status = 200, .want = true },
        .{ .path = "/v1/responses", .body = resp ++ ",\"cache_persist\":0}", .status = 400, .want = null },
    }) |case| {
        var buf: [16384]u8 = undefined;
        backend.persist = null;
        const reply = try post(srv, case.path, case.body, &buf);
        try std.testing.expectEqual(case.status, try statusOf(reply));
        try std.testing.expectEqual(case.want, backend.persist);
        if (case.status == 400) try std.testing.expect(has(reply, "cache_persist"));
        if (std.mem.eql(u8, case.path, "/v1/responses") and case.want != null) {
            const sent = std.mem.indexOf(u8, case.body, "cache_persist") != null;
            try std.testing.expectEqual(sent, has(reply, if (case.want.?) "\"cache_persist\": true" else "\"cache_persist\": false"));
        }
    }
}

test "a cache_persist=false body is never appended to the request log; a true one is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const log = try std.fmt.bufPrint(&path_buf, "{s}/{s}/requests.jsonl", .{ std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, log);
    defer srv.deinit();
    var buf: [16384]u8 = undefined;
    const off = try chatBody(",\"cache_persist\":false", false);
    defer std.testing.allocator.free(off);
    try std.testing.expectEqual(@as(u16, 200), try statusOf(try post(srv, "/v1/chat/completions", off, &buf)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "requests.jsonl", .{}));
    const on = try chatBody(",\"cache_persist\":true", false);
    defer std.testing.allocator.free(on);
    try std.testing.expectEqual(@as(u16, 200), try statusOf(try post(srv, "/v1/chat/completions", on, &buf)));
    try tmp.dir.access(std.testing.io, "requests.jsonl", .{});
}

test "cache_persist on /v1/completions: false reaches the engine and is echoed; a bad value is refused" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    var buf: [16384]u8 = undefined;
    backend.persist = null;
    const ok = try post(srv, "/v1/completions", "{\"model\":\"m\",\"max_tokens\":2,\"prompt\":\"hi\",\"cache_persist\":false}", &buf);
    try std.testing.expectEqual(@as(u16, 200), try statusOf(ok));
    try std.testing.expectEqual(@as(?bool, false), backend.persist);
    try std.testing.expect(has(ok, "\"cache_persist\": false"));
    backend.persist = null;
    const bad = try post(srv, "/v1/completions", "{\"model\":\"m\",\"max_tokens\":2,\"prompt\":\"hi\",\"cache_persist\":\"no\"}", &buf);
    try std.testing.expectEqual(@as(u16, 400), try statusOf(bad));
    try std.testing.expect(has(bad, "invalid_cache_persist"));
    try std.testing.expectEqual(@as(?bool, null), backend.persist);
}

/// The id of the stored response a /v1/responses reply carries.
fn respId(reply: []const u8) ![]const u8 {
    const key = "\"id\": \"";
    const at = (std.mem.indexOf(u8, reply, key ++ "resp_") orelse return error.NoId) + key.len;
    const end = std.mem.indexOfScalarPos(u8, reply, at, '"') orelse return error.NoId;
    return reply[at..end];
}

test "a response chained on a cache_persist=false response runs with false too, and so does the chain after it" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    const a = std.testing.allocator;
    var buf: [16384]u8 = undefined;
    var ids: [3][64]u8 = undefined;
    var lens: [3]usize = undefined;
    // r0: false; r1 chains on r0 sending true; r2 chains on r1 sending nothing; c1 chains on a true response
    const Case = struct { parent: ?usize, field: []const u8, want: bool, echo: ?[]const u8 };
    for ([_]Case{
        .{ .parent = null, .field = ",\"cache_persist\":false", .want = false, .echo = "\"cache_persist\": false" },
        .{ .parent = 0, .field = ",\"cache_persist\":true", .want = false, .echo = "\"cache_persist\": false" },
        .{ .parent = 1, .field = "", .want = false, .echo = null },
    }, 0..) |case, i| {
        const prev = if (case.parent) |p| try std.fmt.allocPrint(a, ",\"previous_response_id\":\"{s}\"", .{ids[p][0..lens[p]]}) else try a.dupe(u8, "");
        defer a.free(prev);
        const body = try std.fmt.allocPrint(a, "{{\"model\":\"m\",\"max_output_tokens\":2,\"input\":\"hi\"{s}{s}}}", .{ case.field, prev });
        defer a.free(body);
        backend.persist = null;
        const reply = try post(srv, "/v1/responses", body, &buf);
        try std.testing.expectEqual(@as(u16, 200), try statusOf(reply));
        try std.testing.expectEqual(@as(?bool, case.want), backend.persist);
        if (case.echo) |e| try std.testing.expect(has(reply, e)) else try std.testing.expect(!has(reply, "cache_persist"));
        const id = try respId(reply);
        @memcpy(ids[i][0..id.len], id);
        lens[i] = id.len;
    }
    // a chain of persist-eligible responses stays persist-eligible
    backend.persist = null;
    const t0 = try post(srv, "/v1/responses", "{\"model\":\"m\",\"max_output_tokens\":2,\"input\":\"hi\"}", &buf);
    const tid = try a.dupe(u8, try respId(t0));
    defer a.free(tid);
    const next = try std.fmt.allocPrint(a, "{{\"model\":\"m\",\"max_output_tokens\":2,\"input\":\"hi\",\"previous_response_id\":\"{s}\"}}", .{tid});
    defer a.free(next);
    backend.persist = null;
    try std.testing.expectEqual(@as(u16, 200), try statusOf(try post(srv, "/v1/responses", next, &buf)));
    try std.testing.expectEqual(@as(?bool, true), backend.persist);
}
