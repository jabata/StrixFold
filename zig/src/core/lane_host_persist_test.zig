//! cache_persist through a lane host: a pass's states reach the backend's disk only from persist-eligible requests.
const std = @import("std");
const lanes = @import("lanes");
const api = @import("engine_api.zig");
const pc = @import("prompt_cache.zig");
const LaneHost = api.LaneHost;
const Id = api.Id;
const Event = api.Event;
const Request = api.Request;
const Reason = api.Reason;

/// The fake backend's kept states, and a disk tier that writes a kept state as dsv41's: only if its stream persists.
const Snaps = struct {
    var disk_writes: u32 = 0;
    var ram_saves: u32 = 0;
    var memory_only_saves: u32 = 0;

    fn bytes(_: *anyopaque, at: u32) u64 {
        return 64 + 4 * @as(u64, at);
    }
    fn save(ptr: *anyopaque, owner: ?*anyopaque, at: u32) anyerror!pc.Saved {
        const f: *lanes.fake.Fake = @ptrCast(@alignCast(ptr));
        const s: *lanes.Stream = @ptrCast(@alignCast(owner.?));
        ram_saves += 1;
        if (s.persist) disk_writes += 1;
        if (s.memory_only) memory_only_saves += 1;
        return f.save(s, at);
    }
    fn restore(_: *anyopaque, _: ?*anyopaque, _: pc.Saved) anyerror!void {
        return error.BackendRestores;
    }
    fn drop(ptr: *anyopaque, saved: pc.Saved) void {
        const f: *lanes.fake.Fake = @ptrCast(@alignCast(ptr));
        f.drop(saved);
    }
};

const Box = struct {
    mutex: std.Io.Mutex = .init,
    tokens: std.ArrayList(u32) = .empty,
    cached: ?u32 = null,
    done: ?Reason = null,
    fn event(ctx: *anyopaque, _: Id, e: *const Event) void {
        const b: *@This() = @ptrCast(@alignCast(ctx));
        b.mutex.lockUncancelable(std.testing.io);
        defer b.mutex.unlock(std.testing.io);
        switch (e.*) {
            .prefilled => |c| b.cached = c,
            .tokens => |t| b.tokens.appendSlice(std.testing.allocator, t) catch {},
            .finished => |f| b.done = f.reason,
        }
    }
    fn wait(b: *@This()) Reason {
        while (true) {
            b.mutex.lockUncancelable(std.testing.io);
            const d = b.done;
            b.mutex.unlock(std.testing.io);
            if (d) |r| return r;
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
    }
};

/// One request through the host; its reply tokens (gpa) and how many prompt tokens it resumed.
fn ask(e: api.Engine, id: Id, prompt: []const u32, history_len: u32, persist: bool) !struct { tokens: []u32, cached: u32 } {
    var b: Box = .{};
    const r: Request = .{ .prompt = prompt, .max_tokens = 6, .history_len = history_len, .cache_persist = persist };
    try e.submit(id, &r, .{ .ctx = &b, .event = Box.event });
    try std.testing.expectEqual(Reason.length, b.wait());
    return .{ .tokens = try b.tokens.toOwnedSlice(std.testing.allocator), .cached = b.cached orelse 0 };
}

fn allTainted(store: *const pc.Store, want: bool) !void {
    for (store.entries.items) |x| try std.testing.expectEqual(want, x.tainted);
}

test "cache_persist=false: RAM states only, no disk reads; a true turn on one stays off disk; false resumes true" {
    const gpa = std.testing.allocator;
    var cfg = try lanes.Config.init(gpa, .{ .exact_width = 8, .gpu_tokens = true, .hidden_rows = true }, 8, 7);
    defer cfg.deinit(gpa);
    var target: lanes.fake.Fake = .{ .gpa = gpa };
    defer target.deinit();
    var clock: lanes.fake.FixedClock = .{};
    var core = lanes.Engine.init(gpa, &cfg, target.backend(), clock.clock());
    defer core.deinit();
    var store = pc.Store.init(gpa, .{ .ptr = &target, .vtable = &.{ .bytes = Snaps.bytes, .save = Snaps.save, .restore = Snaps.restore, .drop = Snaps.drop } }, .{ .min_gap = 4, .min_prompt = 0 }, 1 << 20);
    defer store.deinit();
    var host = LaneHost.init(gpa, std.testing.io, &core, .{ .lanes = 2 });
    host.cache = &store;
    try host.start();
    defer host.stop();
    const e = host.engine();
    Snaps.disk_writes = 0;
    Snaps.ram_saves = 0;
    Snaps.memory_only_saves = 0;
    // a cache_persist=false conversation: its states stay in RAM, tainted, and nothing is written
    const t1 = [_]u32{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3 };
    const a1 = try ask(e, 1, &t1, 8, false);
    defer gpa.free(a1.tokens);
    try std.testing.expect(Snaps.ram_saves > 0);
    try std.testing.expectEqual(@as(u32, 0), Snaps.disk_writes);
    try std.testing.expectEqual(Snaps.ram_saves, Snaps.memory_only_saves); // (it does not even read the disk tier)
    try allTainted(&store, true);
    // its next turn sent with cache_persist=true resumes the tainted state in RAM, and still writes nothing
    var t2: std.ArrayList(u32) = .empty;
    defer t2.deinit(gpa);
    try t2.appendSlice(gpa, &t1);
    try t2.appendSlice(gpa, a1.tokens[0..4]);
    try t2.appendSlice(gpa, &.{ 7, 7, 5, 3 });
    const saves1 = Snaps.ram_saves;
    const mem1 = Snaps.memory_only_saves;
    const a2 = try ask(e, 2, t2.items, @intCast(t2.items.len - 2), true);
    defer gpa.free(a2.tokens);
    try std.testing.expectEqual(@as(u32, 8), a2.cached);
    try std.testing.expectEqual(mem1, Snaps.memory_only_saves); // (a true turn may read the disk tier)
    try std.testing.expect(Snaps.ram_saves > saves1);
    try std.testing.expectEqual(@as(u32, 0), Snaps.disk_writes);
    try allTainted(&store, true);
    // a persist-eligible conversation from scratch writes its states, untainted
    const c1 = [_]u32{ 8, 2, 8, 1, 8, 2, 8, 4, 5, 9 };
    const b1 = try ask(e, 3, &c1, 8, true);
    defer gpa.free(b1.tokens);
    try std.testing.expectEqual(@as(u32, 0), b1.cached);
    const writes = Snaps.disk_writes;
    try std.testing.expect(writes > 0);
    for (store.entries.items) |x| if (x.tokens[0] == 8) try std.testing.expect(!x.tainted);
    // its next turn sent with cache_persist=false resumes that state, and its own new states are RAM-only and tainted
    var c2: std.ArrayList(u32) = .empty;
    defer c2.deinit(gpa);
    try c2.appendSlice(gpa, &c1);
    try c2.appendSlice(gpa, b1.tokens[0..4]);
    try c2.appendSlice(gpa, &.{ 6, 6, 5, 3 });
    const saves3 = Snaps.ram_saves;
    const mem3 = Snaps.memory_only_saves;
    const b2 = try ask(e, 4, c2.items, @intCast(c2.items.len - 2), false);
    defer gpa.free(b2.tokens);
    try std.testing.expectEqual(@as(u32, 8), b2.cached);
    try std.testing.expectEqual(mem3 + (Snaps.ram_saves - saves3), Snaps.memory_only_saves);
    try std.testing.expect(Snaps.ram_saves > saves3);
    try std.testing.expectEqual(writes, Snaps.disk_writes);
    for (store.entries.items) |x| if (x.tokens[0] == 8 and x.at > 8) try std.testing.expect(x.tainted);
}
