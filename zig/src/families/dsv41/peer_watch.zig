//! Rank 0's watch on its control link between primitives: rank 1 gone (the socket hung up) ends the pair at once.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;

pub const Stop = std.atomic.Value(bool);
/// Linux's POLLRDHUP (include/uapi/asm-generic/poll.h): the peer shut its side; std's POLL omits it.
const RDHUP: u16 = 0x2000;

/// A thread that waits for `fd` to hang up, reading nothing, then calls `gone` once; `stop` set first: it just ends.
pub fn start(fd: c.fd_t, stop: *const Stop, gone: *const fn () void) !void {
    const t = try std.Thread.spawn(.{}, run, .{ fd, stop, gone });
    t.detach();
}

/// Whether poll's events say the peer hung up (POLLNVAL is this rank's own close: not the peer).
pub fn hungUp(revents: i16) bool {
    const r: u16 = @bitCast(revents);
    if (r & linux.POLL.NVAL != 0) return false;
    return r & (RDHUP | linux.POLL.HUP | linux.POLL.ERR) != 0;
}

fn run(fd: c.fd_t, stop: *const Stop, gone: *const fn () void) void {
    var pfd = [1]c.pollfd{.{ .fd = fd, .events = @bitCast(RDHUP), .revents = 0 }};
    while (!stop.load(.acquire)) {
        pfd[0].revents = 0;
        const n = c.poll(&pfd, 1, 500);
        if (n < 0 and std.posix.errno(n) == .INTR) continue; // a signal: watch on
        if (n < 0 or stop.load(.acquire)) return;
        if (n == 0) continue;
        if (@as(u16, @bitCast(pfd[0].revents)) & linux.POLL.NVAL != 0) return;
        if (hungUp(pfd[0].revents)) return gone();
    }
}

var fired: std.atomic.Value(u32) = .init(0);

fn count() void {
    _ = fired.fetchAdd(1, .acq_rel);
}

fn waitFired(want: u32, ms: u32) bool {
    var waited: u32 = 0;
    while (waited < ms) : (waited += 5) {
        if (fired.load(.acquire) == want) return true;
        const ts: c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
        _ = c.nanosleep(&ts, null);
    }
    return fired.load(.acquire) == want;
}

fn pair() ![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    return fds;
}

test "the peer closing its end is seen once; bytes in flight are left unread" {
    fired.store(0, .release);
    const fds = try pair();
    defer _ = c.close(fds[0]);
    var stop: Stop = .init(false);
    try start(fds[0], &stop, count);
    try std.testing.expectEqual(@as(isize, 3), c.write(fds[1], "abc", 3));
    _ = c.close(fds[1]);
    try std.testing.expect(waitFired(1, 3000));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 3), c.read(fds[0], &buf, buf.len)); // the watch read nothing
}

test "a stop before the peer closes, and data from a live peer, call nothing" {
    fired.store(0, .release);
    const fds = try pair();
    defer _ = c.close(fds[0]);
    var stop: Stop = .init(false);
    try start(fds[0], &stop, count);
    try std.testing.expectEqual(@as(isize, 1), c.write(fds[1], "x", 1));
    try std.testing.expect(!waitFired(1, 200)); // readable is not hung up
    stop.store(true, .release);
    const ts: c.timespec = .{ .sec = 0, .nsec = 700 * std.time.ns_per_ms }; // past one poll timeout
    _ = c.nanosleep(&ts, null);
    _ = c.close(fds[1]);
    try std.testing.expect(!waitFired(1, 300));
}

fn ev(bits: u16) i16 {
    return @bitCast(bits);
}

test "hungUp: hang-up, read hang-up and error are the peer; an invalid fd is this rank's own close" {
    try std.testing.expect(hungUp(ev(RDHUP)));
    try std.testing.expect(hungUp(ev(linux.POLL.HUP)));
    try std.testing.expect(hungUp(ev(linux.POLL.ERR)));
    try std.testing.expect(!hungUp(ev(linux.POLL.IN)));
    try std.testing.expect(!hungUp(ev(linux.POLL.NVAL | linux.POLL.HUP)));
}
