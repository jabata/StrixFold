//! LaneHost's admit_short: a queued request with at most that many tokens to read is admitted before the others.
const std = @import("std");
const lanes = @import("lanes");
const api = @import("engine_api.zig");
const pc = @import("prompt_cache.zig");
const LaneHost = @import("lane_host.zig").LaneHost;
const Id = api.Id;
const Event = api.Event;
const Request = api.Request;
const Reason = api.Reason;

const blocker = [_]u32{ 2, 7, 1, 8 }; // its pass is running while the others arrive
const long = [_]u32{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 };
const short = [_]u32{ 9, 7, 9, 3, 2 };
const mid = [_]u32{ 4, 6, 2, 6, 4, 3, 3, 8, 3, 2 }; // 10 tokens: shorter than long, still over the tests' limit
const doc = [_]u32{ 6, 2, 8, 3, 1, 8, 5, 3, 0, 7 }; // kept up to 8 by an earlier request
const doc_more = doc ++ [_]u32{ 4, 4, 1, 2 }; // 14 tokens, 6 to read past the kept 8
const fresh = [_]u32{ 5, 5, 6, 1, 1, 9, 9 }; // 7 tokens, nothing kept

/// The prompt lengths in the order their passes began, and the requests the blocker's pass submits.
const Seen = struct {
    mutex: std.Io.Mutex = .init,
    e: api.Engine = undefined,
    sends: [2]*const Request = undefined,
    order: [4]usize = @splat(0),
    began: usize = 0,
    sent: bool = false,
    done: [6]?Reason = @splat(null),

    fn hook(ctx: *anyopaque, s: *lanes.stream.Stream, chunk: usize) void {
        const q: *Seen = @ptrCast(@alignCast(ctx));
        if (chunk != 0) return;
        q.mutex.lockUncancelable(std.testing.io);
        if (q.began < q.order.len) q.order[q.began] = s.prompt_len;
        q.began += 1;
        const send = s.prompt_len == blocker.len and !q.sent;
        if (send) q.sent = true;
        q.mutex.unlock(std.testing.io);
        if (!send) return;
        for (q.sends, 2..) |r, id| q.e.submit(@intCast(id), r, .{ .ctx = q, .event = event }) catch unreachable;
    }

    fn event(ctx: *anyopaque, id: Id, e: *const Event) void {
        const q: *Seen = @ptrCast(@alignCast(ctx));
        q.mutex.lockUncancelable(std.testing.io);
        defer q.mutex.unlock(std.testing.io);
        switch (e.*) {
            .finished => |f| q.done[@intCast(id)] = f.reason,
            else => {},
        }
    }

    fn wait(q: *Seen, id: usize) ?Reason {
        for (0..10000) |_| {
            q.mutex.lockUncancelable(std.testing.io);
            const d = q.done[id];
            q.mutex.unlock(std.testing.io);
            if (d) |r| return r;
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        return null;
    }
};

const Snaps = struct {
    fn bytes(_: *anyopaque, at: u32) u64 {
        return 64 + 4 * @as(u64, at);
    }
    fn save(ptr: *anyopaque, owner: ?*anyopaque, at: u32) anyerror!pc.Saved {
        const f: *lanes.fake.Fake = @ptrCast(@alignCast(ptr));
        return f.save(@ptrCast(@alignCast(owner.?)), at);
    }
    fn restore(_: *anyopaque, _: ?*anyopaque, _: pc.Saved) anyerror!void {
        return error.BackendRestores;
    }
    fn drop(ptr: *anyopaque, saved: pc.Saved) void {
        const f: *lanes.fake.Fake = @ptrCast(@alignCast(ptr));
        f.drop(saved);
    }
};

/// The prompt lengths of the two passes after the blocker's, which submits `first` then `second` (`kept`: doc at 8).
var wait_ns: u64 = std.time.ns_per_hour; // admit_short_wait_ns of the next order() call

fn order(admit_short: u32, kept: bool, first: *const Request, second: *const Request) ![2]usize {
    const gpa = std.testing.allocator;
    var cfg = try lanes.Config.init(gpa, .{ .exact_width = 8, .gpu_tokens = true, .hidden_rows = true }, 8, 7);
    defer cfg.deinit(gpa);
    var target: lanes.fake.Fake = .{ .gpa = gpa };
    defer target.deinit();
    var clock: lanes.fake.FixedClock = .{};
    var core = lanes.Engine.init(gpa, &cfg, target.backend(), clock.clock());
    defer core.deinit();
    var seen: Seen = .{ .sends = .{ first, second } };
    var store = pc.Store.init(gpa, .{ .ptr = &target, .vtable = &.{ .bytes = Snaps.bytes, .save = Snaps.save, .restore = Snaps.restore, .drop = Snaps.drop } }, .{ .min_gap = 4, .min_prompt = 0 }, 1 << 20);
    defer store.deinit();
    var host = LaneHost.init(gpa, std.testing.io, &core, .{ .lanes = 3, .admit_short = admit_short, .admit_short_wait_ns = wait_ns });
    if (kept) host.cache = &store;
    try host.start();
    defer host.stop();
    seen.e = host.engine();
    const sink: api.Sink = .{ .ctx = &seen, .event = Seen.event };
    if (kept) {
        try seen.e.submit(5, &.{ .prompt = &doc, .max_tokens = 2, .history_len = 8 }, sink);
        try std.testing.expectEqual(@as(?Reason, .length), seen.wait(5));
        try std.testing.expectEqual(@as(usize, 1), store.entries.items.len);
    }
    target.prefill_hook = Seen.hook;
    target.prefill_hook_ctx = &seen;
    try seen.e.submit(1, &.{ .prompt = &blocker, .max_tokens = 2 }, sink);
    for (1..4) |id| try std.testing.expectEqual(@as(?Reason, .length), seen.wait(id));
    try std.testing.expectEqual(@as(usize, blocker.len), seen.order[0]);
    return .{ seen.order[1], seen.order[2] };
}

const long_r: Request = .{ .prompt = &long, .max_tokens = 2 };
const short_r: Request = .{ .prompt = &short, .max_tokens = 2 };
const mid_r: Request = .{ .prompt = &mid, .max_tokens = 2 };

test "without admit_short, requests are admitted in arrival order" {
    try std.testing.expectEqual([2]usize{ long.len, short.len }, try order(0, false, &long_r, &short_r));
}

test "with admit_short, a later request with at most that many tokens to read is admitted first" {
    try std.testing.expectEqual([2]usize{ short.len, long.len }, try order(8, false, &long_r, &short_r));
}

test "with admit_short, requests over the limit keep arrival order, even a shorter one" {
    try std.testing.expectEqual([2]usize{ long.len, mid.len }, try order(8, false, &long_r, &mid_r));
}

test "with admit_short, tokens to read count past the kept state: a longer prompt mostly kept goes first" {
    const fresh_r: Request = .{ .prompt = &fresh, .max_tokens = 2 };
    const more_r: Request = .{ .prompt = &doc_more, .max_tokens = 2 };
    try std.testing.expectEqual([2]usize{ fresh.len, doc_more.len }, try order(0, true, &fresh_r, &more_r));
    try std.testing.expectEqual([2]usize{ doc_more.len, fresh.len }, try order(6, true, &fresh_r, &more_r));
}

test "with admit_short, the first request is admitted first once it waited admit_short_wait_ns" {
    wait_ns = 1;
    defer wait_ns = std.time.ns_per_hour;
    try std.testing.expectEqual([2]usize{ long.len, short.len }, try order(8, false, &long_r, &short_r));
}
