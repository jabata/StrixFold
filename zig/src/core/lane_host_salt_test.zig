//! cache_salt through a lane host: a salted request resumes only its own salt's states, and its stream stays off disk.
const std = @import("std");
const lanes = @import("lanes");
const api = @import("engine_api.zig");
const pc = @import("prompt_cache.zig");
const LaneHost = api.LaneHost;
const Id = api.Id;
const Event = api.Event;
const Request = api.Request;
const Reason = api.Reason;

/// The fake backend's kept states; counts saves of streams that would reach a disk tier, and of salted streams.
const Snaps = struct {
    var disk_writes: u32 = 0;
    var salted_saves: u32 = 0;

    fn bytes(_: *anyopaque, at: u32) u64 {
        return 64 + 4 * @as(u64, at);
    }
    fn save(ptr: *anyopaque, owner: ?*anyopaque, at: u32) anyerror!pc.Saved {
        const f: *lanes.fake.Fake = @ptrCast(@alignCast(ptr));
        const s: *lanes.Stream = @ptrCast(@alignCast(owner.?));
        if (s.persist) disk_writes += 1;
        if (s.memory_only) salted_saves += 1;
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
    cached: ?u32 = null,
    done: ?Reason = null,
    fn event(ctx: *anyopaque, _: Id, e: *const Event) void {
        const b: *@This() = @ptrCast(@alignCast(ctx));
        b.mutex.lockUncancelable(std.testing.io);
        defer b.mutex.unlock(std.testing.io);
        switch (e.*) {
            .prefilled => |c| b.cached = c,
            .tokens => {},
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

/// The prompt tokens a request resumed.
fn cachedOf(e: api.Engine, id: Id, prompt: []const u32, salt: ?[32]u8) !u32 {
    var b: Box = .{};
    const r: Request = .{ .prompt = prompt, .max_tokens = 4, .history_len = 8, .cache_salt = salt };
    try e.submit(id, &r, .{ .ctx = &b, .event = Box.event });
    try std.testing.expectEqual(Reason.length, b.wait());
    return b.cached orelse 0;
}

test "the same prompt under another salt, or none, resumes nothing; under the same salt it resumes; salted streams stay off disk" {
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
    Snaps.salted_saves = 0;
    const a: [32]u8 = @splat(1);
    const b: [32]u8 = @splat(2);
    const p = [_]u32{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 };
    try std.testing.expectEqual(@as(u32, 0), try cachedOf(e, 1, &p, a));
    try std.testing.expect(Snaps.salted_saves > 0);
    try std.testing.expectEqual(@as(u32, 0), Snaps.disk_writes);
    try std.testing.expectEqual(@as(u32, 0), try cachedOf(e, 2, &p, b));
    try std.testing.expectEqual(@as(u32, 0), try cachedOf(e, 3, &p, null));
    try std.testing.expect(Snaps.disk_writes > 0); // the unsalted request writes as before
    try std.testing.expectEqual(@as(u32, 8), try cachedOf(e, 4, &p, a));
    try std.testing.expectEqual(@as(u32, 8), try cachedOf(e, 5, &p, b));
    try std.testing.expectEqual(@as(u32, 8), try cachedOf(e, 6, &p, null));
}
