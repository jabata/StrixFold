//! LaneHost finish hold: a stream near its max_tokens holds admission only while its pace can end it in time.
const std = @import("std");
const lanes = @import("lanes");
const api = @import("engine_api.zig");
const LaneHost = @import("lane_host.zig").LaneHost;
const Id = api.Id;
const Event = api.Event;
const Reason = api.Reason;

const first_p = [_]u32{ 2, 7, 1 }; // a short pass, then decodes slowly while the others arrive
const second_p = [_]u32{ 3, 1, 4, 1 }; // its long pass arms the hold
const third_p = [_]u32{ 5, 9, 2, 6, 5 }; // admitted after that hold

/// When each prompt pass began (by prompt length) and how many tokens each request got.
const Seen = struct {
    mutex: std.Io.Mutex = .init,
    began: [8]?i96 = @splat(null),
    got: [4]usize = @splat(0),
    done: [4]?Reason = @splat(null),
    round_ms: i64 = 0,

    fn now() i96 {
        return std.Io.Clock.awake.now(std.testing.io).toNanoseconds();
    }

    fn pass(ctx: *anyopaque, s: *lanes.stream.Stream, chunk: usize) void {
        const q: *Seen = @ptrCast(@alignCast(ctx));
        if (chunk != 0) return;
        q.mutex.lockUncancelable(std.testing.io);
        if (q.began[s.prompt_len] == null) q.began[s.prompt_len] = now();
        q.mutex.unlock(std.testing.io);
        if (s.prompt_len == first_p.len) return; // a short pass: no hold after it
        // a long pass: the whole of it runs inside its admission
        std.Io.sleep(std.testing.io, .fromMilliseconds(1100), .awake) catch {};
    }

    fn round(ctx: *anyopaque) void {
        const q: *Seen = @ptrCast(@alignCast(ctx));
        std.Io.sleep(std.testing.io, .fromMilliseconds(q.round_ms), .awake) catch {};
    }

    fn event(ctx: *anyopaque, id: Id, e: *const Event) void {
        const q: *Seen = @ptrCast(@alignCast(ctx));
        q.mutex.lockUncancelable(std.testing.io);
        defer q.mutex.unlock(std.testing.io);
        switch (e.*) {
            .tokens => |t| q.got[@intCast(id)] += t.len,
            .finished => |f| q.done[@intCast(id)] = f.reason,
            else => {},
        }
    }

    fn tokens(q: *Seen, id: usize) usize {
        q.mutex.lockUncancelable(std.testing.io);
        defer q.mutex.unlock(std.testing.io);
        return q.got[id];
    }

    fn ended(q: *Seen, id: usize) bool {
        q.mutex.lockUncancelable(std.testing.io);
        defer q.mutex.unlock(std.testing.io);
        return q.done[id] != null;
    }

    fn began_at(q: *Seen, len: usize) ?i96 {
        q.mutex.lockUncancelable(std.testing.io);
        defer q.mutex.unlock(std.testing.io);
        return q.began[len];
    }
};

/// Seconds from the second request's pass to the third's, with the first (max_tokens `first_max`) decoding meanwhile.
fn gap(round_ms: i64, first_max: u32) !f64 {
    const gpa = std.testing.allocator;
    var cfg = try lanes.Config.init(gpa, .{ .exact_width = 8, .gpu_tokens = true, .hidden_rows = true }, 8, 7);
    defer cfg.deinit(gpa);
    var seen: Seen = .{ .round_ms = round_ms };
    var target: lanes.fake.Fake = .{ .gpa = gpa, .prefill_hook = Seen.pass, .prefill_hook_ctx = &seen, .round_hook = Seen.round, .round_hook_ctx = &seen };
    defer target.deinit();
    var clock: lanes.fake.FixedClock = .{};
    var core = lanes.Engine.init(gpa, &cfg, target.backend(), clock.clock());
    defer core.deinit();
    var host = LaneHost.init(gpa, std.testing.io, &core, .{ .lanes = 3 });
    try host.start();
    defer host.stop();
    const e = host.engine();
    const sink: api.Sink = .{ .ctx = &seen, .event = Seen.event };
    try e.submit(1, &.{ .prompt = &first_p, .max_tokens = first_max, .drafts = false }, sink);
    for (0..20000) |_| {
        if (seen.tokens(1) >= 12) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try e.submit(2, &.{ .prompt = &second_p, .max_tokens = 2, .drafts = false }, sink);
    while (seen.began_at(second_p.len) == null) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    try e.submit(3, &.{ .prompt = &third_p, .max_tokens = 2, .drafts = false }, sink);
    for (0..30000) |_| {
        if (seen.ended(1) and seen.ended(2) and seen.ended(3)) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(seen.ended(3));
    const b = seen.began_at(second_p.len).?;
    const c = seen.began_at(third_p.len).?;
    return @as(f64, @floatFromInt(c - b)) / 1e9;
}

test "a stream within finish_left of its max_tokens but too slow to end within the hold does not hold admission" {
    // 100 tokens at ~10 a second: ~88 left after its pace is known, ~9 s, more than the 5 s hold
    const g = try gap(100, 100);
    try std.testing.expect(g < 2.5);
}

test "a stream within finish_left of its max_tokens that can end within the hold still holds admission" {
    // 24 tokens at ~10 a second: 12 left when the second pass ends, so the third waits that pass and the first's end
    const g = try gap(100, 24);
    try std.testing.expect(g >= 1.9);
}
