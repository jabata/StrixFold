//! Eviction when several requests branch off one kept state (questions on one document): the branch point stays.
const std = @import("std");
const pc = @import("prompt_cache.zig");
const base = @import("prompt_cache_test.zig");
const Fake = base.Fake;
const fresh = base.fresh;
const Store = pc.Store;

/// Where `prompt` would resume (null: nowhere).
fn at(s: *Store, prompt: []const u32) ?u32 {
    return if (s.find(prompt, &.{})) |e| e.at else null;
}

test "a state that questions branch off outlives a full budget when a follow-up resumes one question's own state" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{ .gpa = gpa };
    var s = Store.init(gpa, f.snapshots(), .{ .min_prompt = 0 }, 440); // fake bytes: 100 + at, so four states fit
    defer s.deinit();
    const doc = [_]u32{ 9, 8, 7, 6, 5, 4 };
    const q0 = doc ++ [_]u32{ 0, 0 };
    _ = f.pass(&s, &q0, try s.begin(a, &q0, 6, &.{}, &.{}, null)); // the document's state at 6
    for ([_]u32{ 1, 2, 3 }) |k| {
        const q = doc ++ [_]u32{ k, k, k };
        const p = try s.begin(a, &q, 8, &.{}, &.{}, null);
        try std.testing.expectEqual(@as(u32, 6), p.from); // every question resumes the document
        try std.testing.expectEqual(fresh(&q), f.pass(&s, &q, p)); // and keeps its own state at 8
    }
    const follow = doc ++ [_]u32{ 1, 1, 1, 5, 5 };
    const p = try s.begin(a, &follow, 10, &.{}, &.{}, null);
    try std.testing.expectEqual(@as(u32, 8), p.from); // the first question's thread goes on
    try std.testing.expectEqual(fresh(&follow), f.pass(&s, &follow, p)); // its state at 10 makes room
    try std.testing.expectEqual(@as(u64, 1), s.counts.evicted);
    try std.testing.expectEqual(@as(?u32, 6), at(&s, &(doc ++ [_]u32{ 4, 4, 4 }))); // a new question resumes the document
    try std.testing.expectEqual(@as(?u32, 6), at(&s, &(doc ++ [_]u32{ 2, 2, 2 }))); // the oldest question's state went
    try std.testing.expect(s.held <= s.budget);
}

test "a conversation's turns still supersede their earlier states when nothing branches off them" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{ .gpa = gpa };
    var s = Store.init(gpa, f.snapshots(), .{ .min_prompt = 0 }, 330);
    defer s.deinit();
    const other = [_]u32{ 5, 5, 5, 5 };
    _ = f.pass(&s, &other, try s.begin(a, &other, 3, &.{}, &.{}, null)); // the oldest state: 103 bytes
    const t1 = [_]u32{ 1, 2, 3, 4, 5, 6 };
    _ = f.pass(&s, &t1, try s.begin(a, &t1, 4, &.{}, &.{}, null));
    const t2 = t1 ++ [_]u32{ 7, 8 };
    _ = f.pass(&s, &t2, try s.begin(a, &t2, 6, &.{}, &.{}, null));
    const t3 = t2 ++ [_]u32{ 9, 10 };
    _ = f.pass(&s, &t3, try s.begin(a, &t3, 8, &.{}, &.{}, null)); // t1's state at 4 goes, not the older one
    try std.testing.expect(s.find(&other, &.{}) != null);
    try std.testing.expect(s.find(&.{ 1, 2, 3, 4, 0 }, &.{}) == null);
    try std.testing.expectEqual(@as(?u32, 8), at(&s, &(t2 ++ [_]u32{0})));
}
