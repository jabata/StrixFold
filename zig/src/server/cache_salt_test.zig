//! cache_salt: checked, handed to the engine only as a digest, on every route, and never in the request log.
const std = @import("std");
const api = @import("engine_api");
const server = @import("root.zig");
const persist_test = @import("cache_persist_test.zig");
const RoleText = @import("shared_messages_test.zig").RoleText;
const post = persist_test.post;
const statusOf = persist_test.statusOf;
const has = persist_test.has;

/// Keeps the last request's salt digest (or that it had none), then finishes at once.
const Capture = struct {
    seen: bool = false,
    salt: ?[32]u8 = null,

    fn engine(e: *@This()) api.Engine {
        return .{ .ctx = e, .vtable = &.{ .info = info, .submit = submit, .cancel = cancel, .status = status, .memory = memory } };
    }
    fn info(_: *anyopaque) api.Info {
        return .{};
    }
    fn submit(ctx: *anyopaque, id: api.Id, request: *const api.Request, sink: api.Sink) api.SubmitError!void {
        const e: *Capture = @ptrCast(@alignCast(ctx));
        e.seen = true;
        e.salt = request.cache_salt;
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

fn testServer(text: *RoleText, backend: *Capture, log: ?[]const u8) !*server.Server {
    return server.Server.init(std.testing.allocator, std.testing.io, backend.engine(), text.text(), .{
        .served_name = "m",
        .model_ids = &.{"m"},
        .enable_thinking = false,
        .use_drafts = false,
        .request_log = log,
    }, null);
}

/// The digest one request with `field` hands the engine (null: none), after a 200.
fn digestOf(srv: *server.Server, backend: *Capture, path: []const u8, body: []const u8) !?[32]u8 {
    var buf: [16384]u8 = undefined;
    backend.* = .{};
    const reply = try post(srv, path, body, &buf);
    try std.testing.expectEqual(@as(u16, 200), try statusOf(reply));
    try std.testing.expect(backend.seen);
    return backend.salt;
}

const chat_head = "{\"model\":\"m\",\"max_tokens\":2,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]";

test "cache_salt: none without it; the same salt gives the same digest, another salt another, and the salt is not in it" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    const path = "/v1/chat/completions";
    try std.testing.expectEqual(@as(?[32]u8, null), try digestOf(srv, &backend, path, chat_head ++ "}"));
    try std.testing.expectEqual(@as(?[32]u8, null), try digestOf(srv, &backend, path, chat_head ++ ",\"cache_salt\":null}"));
    const a1 = (try digestOf(srv, &backend, path, chat_head ++ ",\"cache_salt\":\"install-a\"}")).?;
    const a2 = (try digestOf(srv, &backend, path, chat_head ++ ",\"cache_salt\":\"install-a\"}")).?;
    const b = (try digestOf(srv, &backend, path, chat_head ++ ",\"cache_salt\":\"install-b\"}")).?;
    try std.testing.expectEqualSlices(u8, &a1, &a2);
    try std.testing.expect(!std.mem.eql(u8, &a1, &b));
    try std.testing.expect(std.mem.indexOf(u8, &a1, "install-a") == null);
    // /v1/messages and /v1/responses pass it on
    const m = (try digestOf(srv, &backend, "/v1/messages", chat_head ++ ",\"cache_salt\":\"install-a\"}")).?;
    try std.testing.expectEqualSlices(u8, &a1, &m);
    const r = (try digestOf(srv, &backend, "/v1/responses", "{\"model\":\"m\",\"max_output_tokens\":2,\"input\":\"hi\",\"cache_salt\":\"install-a\"}")).?;
    try std.testing.expectEqualSlices(u8, &a1, &r);
}

test "cache_salt: an empty string, a string past 1024 bytes or any other type is refused with invalid_cache_salt" {
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, null);
    defer srv.deinit();
    const long = "\"" ++ @as([1025]u8, @splat('s')) ++ "\"";
    for ([_][]const u8{ "\"\"", long, "1", "true", "{}", "[\"a\"]" }) |v| {
        const body = try std.mem.concat(std.testing.allocator, u8, &.{ chat_head, ",\"cache_salt\":", v, "}" });
        defer std.testing.allocator.free(body);
        var buf: [16384]u8 = undefined;
        backend = .{};
        const reply = try post(srv, "/v1/chat/completions", body, &buf);
        try std.testing.expectEqual(@as(u16, 400), try statusOf(reply));
        try std.testing.expect(has(reply, "invalid_cache_salt"));
        try std.testing.expect(!backend.seen);
    }
}

test "the request log keeps a salted body without its salt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const log = try std.fmt.bufPrint(&path_buf, "{s}/{s}/requests.jsonl", .{ std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    var text: RoleText = .{};
    var backend: Capture = .{};
    const srv = try testServer(&text, &backend, log);
    defer srv.deinit();
    _ = try digestOf(srv, &backend, "/v1/chat/completions", chat_head ++ ",\"cache_salt\":\"secret-salt-17\"}");
    var buf: [4096]u8 = undefined;
    const got = try tmp.dir.readFile(std.testing.io, "requests.jsonl", &buf);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"hi\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "secret-salt-17") == null);
    try std.testing.expect(std.mem.indexOf(u8, got, "cache_salt") == null);
}
