//! A request's refusal: Python's RequestError family, or another exception's bare message.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    /// RequestError: 400, ``{"message", "type": "invalid_request_error"}``.
    request,
    /// ContextLengthError: as request, plus ``param`` and ``code: context_length_exceeded``.
    context_length,
    /// CapacityError: 503, retry shortly.
    capacity,
    /// The queue cap (queue_cap.zig): 429 with a Retry-After.
    queue_full,
    /// Any other exception (ValueError, KeyError...): 400 with ``{"message"}`` only.
    other,
    /// An exception while the reply runs: 500 with ``{"message"}``, or a stream's server_error event.
    server,
};

pub const context_limit = "This server's maximum context length is"; // OpenAI's wording, which clients match to compact

pub const Refused = error{ Refused, OutOfMemory };

/// The request's allocator and the refusal it ended with.
pub const Cx = struct {
    a: Allocator,
    kind: Kind = .request,
    message: []const u8 = "",
    /// A request error's ``param`` and ``code`` (OpenAI's), for a field clients key on; null: neither is sent.
    code: ?[]const u8 = null,
    param: ?[]const u8 = null,

    pub fn fail(cx: *Cx, kind: Kind, comptime fmt: []const u8, args: anytype) Refused {
        cx.kind = kind;
        cx.message = try std.fmt.allocPrint(cx.a, fmt, args);
        return error.Refused;
    }

    pub fn refuse(cx: *Cx, message: []const u8) Refused {
        cx.kind = .request;
        cx.message = message;
        return error.Refused;
    }

    /// A request error naming the field and its code (``invalid_cache_persist``, say).
    pub fn invalid(cx: *Cx, param: []const u8, code: []const u8, message: []const u8) Refused {
        cx.kind = .request;
        cx.message = message;
        cx.param = param;
        cx.code = code;
        return error.Refused;
    }

    pub fn other(cx: *Cx, message: []const u8) Refused {
        cx.kind = .other;
        cx.message = message;
        return error.Refused;
    }

    pub fn status(cx: *const Cx) u16 {
        return switch (cx.kind) {
            .capacity => 503,
            .queue_full => 429,
            .server => 500,
            else => 400,
        };
    }
};
