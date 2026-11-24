//! Tainted (cache_persist=false) and salted prompt states: never learned to disk; a salted one only under its salt.
const std = @import("std");
const pc = @import("prompt_cache.zig");
const imprint = @import("prompt_imprint.zig");
const rmTree = @import("prompt_imprint_test.zig").rmTree;
const base = @import("prompt_cache_test.zig");
const Fake = base.Fake;
const fresh = base.fresh;
const Store = pc.Store;

test "a shared cut kept by a cache_persist=false pass is never learned to disk, and a later pass resuming it still finds it" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/tf-taint-test-{d}", .{std.c.getpid()});
    const rules: pc.Rules = .{ .lookahead = 1, .min_prompt = 0, .min_gap = 1 };
    const harness = [_]u32{ 7, 7, 7, 7, 7, 7 };
    const key = imprint.Imprint.keyOf(&harness);
    defer rmTree(root);
    var im = try imprint.Imprint.open(gpa, root, 3, 1 << 30);
    defer im.deinit();
    {
        var f: Fake = .{ .gpa = gpa, .tainted = true };
        var s = Store.init(gpa, f.learned(), rules, 1 << 20);
        defer s.deinit();
        s.imprint = &im;
        const first = harness ++ [_]u32{ 1, 2, 9 };
        try std.testing.expectEqual(fresh(&first), f.pass(&s, &first, try s.begin(a, &first, 8, &.{5}, &.{}, null)));
        try std.testing.expect(!im.has(key));
        try std.testing.expect(s.entries.items.len > 0);
        for (s.entries.items) |e| try std.testing.expect(e.tainted);
        // a second conversation resumes the tainted cut in RAM (the lane host then keeps its pass off disk too)
        const second = harness ++ [_]u32{ 3, 4, 9 };
        const l = try s.lookup(a, &second, &.{}, 8, &.{5}, &.{});
        try std.testing.expectEqual(@as(u32, 5), l.entry.?.at);
        try std.testing.expect(l.entry.?.tainted);
        try std.testing.expect(!im.has(key));
    }
    var f: Fake = .{ .gpa = gpa };
    var s = Store.init(gpa, f.learned(), rules, 1 << 20);
    defer s.deinit();
    s.imprint = &im;
    const third = harness ++ [_]u32{ 5, 6, 9 };
    _ = f.pass(&s, &third, try s.begin(a, &third, 8, &.{5}, &.{}, null));
    try std.testing.expect(im.has(key)); // the same cut from a persist-eligible pass is learned as before
    for (s.entries.items) |e| try std.testing.expect(!e.tainted);
}

test "a salted state is resumed only under its own salt, never learned, and an unsalted prompt never reads a learned state into it" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/tf-salt-test-{d}", .{std.c.getpid()});
    defer rmTree(root);
    var im = try imprint.Imprint.open(gpa, root, 3, 1 << 30);
    defer im.deinit();
    const rules: pc.Rules = .{ .lookahead = 1, .min_prompt = 0, .min_gap = 1 };
    const harness = [_]u32{ 7, 7, 7, 7, 7, 7 };
    const salt_a: pc.Salt = @splat(0xa1);
    const salt_b: pc.Salt = @splat(0xb2);
    var f: Fake = .{ .gpa = gpa, .salt = salt_a };
    var s = Store.init(gpa, f.learned(), rules, 1 << 20);
    defer s.deinit();
    s.imprint = &im;
    const first = harness ++ [_]u32{ 1, 2, 9 };
    const l = try s.lookupAs(a, &first, 8, &.{5}, &.{}, &salt_a);
    try std.testing.expectEqual(@as(?*pc.Entry, null), l.entry);
    _ = f.pass(&s, &first, .{ .marks = l.marks });
    try std.testing.expect(s.entries.items.len > 0);
    try std.testing.expect(!im.has(imprint.Imprint.keyOf(&harness))); // a salted shared cut is never learned
    const second = harness ++ [_]u32{ 3, 4, 9 };
    try std.testing.expectEqual(@as(u32, 5), (try s.lookupAs(a, &second, 8, &.{5}, &.{}, &salt_a)).entry.?.at);
    try std.testing.expectEqual(@as(?*pc.Entry, null), (try s.lookupAs(a, &second, 8, &.{5}, &.{}, &salt_b)).entry);
    try std.testing.expectEqual(@as(?*pc.Entry, null), (try s.lookup(a, &second, &.{}, 8, &.{5}, &.{})).entry);
    try std.testing.expectEqual(@as(?*pc.Entry, null), s.find(&second, &.{}));
    for (s.entries.items) |e| try std.testing.expectEqualSlices(u8, &salt_a, &e.salt);
}

test "a state sealed with a picture resumes only under its own salt (find and peek); its taint stays" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const img: u32 = 99;
    const ids = [_]u32{ 1, 2, img, img, img, 3, 4, 5, 9 };
    const sp = [_]pc.KeySpan{.{ .at = 2, .len = 3, .digest = pc.imageDigest("picture A") }};
    const k = try pc.keyIds(a, &ids, &sp);
    var f: Fake = .{ .gpa = gpa };
    var s = Store.init(gpa, f.learned(), .{ .min_prompt = 0, .min_gap = 1 }, 1 << 20);
    defer s.deinit();
    f.at = 7;
    f.sum = fresh(k[0..7]);
    const salt_a: pc.Salt = @splat(3);
    const salt_b: pc.Salt = @splat(4);
    try std.testing.expect(s.keepFull(k, &sp, 7, null, &.{}, .{ .tainted = true, .salt = salt_a }));
    const next = ids ++ [_]u32{ 6, 6 };
    const kn = try pc.keyIds(a, &next, &sp);
    try std.testing.expectEqual(@as(u32, 7), s.findFull(kn, &sp, &.{}, &salt_a).?.at);
    try std.testing.expect(s.findFull(kn, &sp, &.{}, &salt_a).?.tainted);
    try std.testing.expect(s.findFull(kn, &sp, &.{}, &salt_b) == null);
    try std.testing.expect(s.findSealed(kn, &sp, &.{}) == null); // an unsalted request
    try std.testing.expectEqual(@as(u32, 7), s.peekFull(kn, &sp, &.{}, &salt_a));
    try std.testing.expectEqual(@as(u32, 0), s.peekSealed(kn, &sp, &.{}));
}
