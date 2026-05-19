//! Middleware pipeline. Each middleware sees the request, may inspect or
//! mutate the response, and either short-circuits (returns without calling
//! `chain.next`) or hands control downstream.
//!
//! ```zig
//! fn logger(req: *const zeemo.Request, res: *zeemo.Response, chain: *zeemo.Chain) !void {
//!     const t = std.time.milliTimestamp();
//!     try chain.next(req, res);
//!     std.log.info("{t} {s} -> {d} ({d}ms)", .{
//!         req.method, req.path, res.status_code, std.time.milliTimestamp() - t,
//!     });
//! }
//!
//! try server.use(logger);
//! try server.get("/hello", helloHandler);
//! ```
//!
//! Execution order: middleware in registration order, then the route handler.
//! A short-circuiting middleware (one that doesn't call `chain.next`) emits the
//! response built so far and skips the rest of the chain.

const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;

pub const HandlerFn = *const fn (req: *const Request, res: *Response) anyerror!void;
pub const MiddlewareFn = *const fn (req: *const Request, res: *Response, chain: *Chain) anyerror!void;
/// Server-level catch-all for handler and middleware errors. The default
/// implementation writes a 500 problem+json. Override via
/// `Server.onError`.
pub const ErrorHandlerFn = *const fn (req: *const Request, res: *Response, err: anyerror) anyerror!void;

pub fn defaultErrorHandler(_: *const Request, res: *Response, err: anyerror) anyerror!void {
    var detail_buf: [128]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, "{t}", .{err}) catch "error";
    try res.problemJson(500, "Internal Server Error", detail);
}

/// Ready-made middleware: writes one `std.log.info` line per request with
/// method, path, and the response status. Plug into `server.use(...)`.
///
/// Routing through `std.log` lets the application customize destination
/// and formatting via `std.options.logFn`, the Zig-idiomatic way:
///
/// ```zig
/// pub const std_options: std.Options = .{ .logFn = myLogFn };
/// ```
pub fn requestLogger(req: *const Request, res: *Response, chain: *Chain) anyerror!void {
    try chain.next(req, res);
    std.log.info("{t} {s} -> {d}", .{ req.method, req.path, res.status_code });
}

/// Per-request iterator over the middleware chain. The server stack-
/// allocates a Chain for each request and passes its pointer to each
/// middleware; calling `next()` advances to the next middleware (or to
/// the handler when the chain is exhausted).
pub const Chain = struct {
    middlewares: []const MiddlewareFn,
    handler: HandlerFn,
    index: u8 = 0,

    pub fn next(self: *Chain, req: *const Request, res: *Response) anyerror!void {
        if (self.index < self.middlewares.len) {
            const mw = self.middlewares[self.index];
            self.index += 1;
            try mw(req, res, self);
        } else {
            try self.handler(req, res);
        }
    }
};

test "chain runs middlewares in order then handler" {
    const Counter = struct {
        var calls: std.ArrayList(u8) = .empty;
        fn mwA(_: *const Request, _: *Response, ch: *Chain) !void {
            try calls.append(std.testing.allocator, 'A');
            try ch.next(undefined, undefined);
            try calls.append(std.testing.allocator, 'a');
        }
        fn mwB(_: *const Request, _: *Response, ch: *Chain) !void {
            try calls.append(std.testing.allocator, 'B');
            try ch.next(undefined, undefined);
            try calls.append(std.testing.allocator, 'b');
        }
        fn handler(_: *const Request, _: *Response) !void {
            try calls.append(std.testing.allocator, 'H');
        }
    };
    defer Counter.calls.deinit(std.testing.allocator);
    var chain: Chain = .{
        .middlewares = &.{ Counter.mwA, Counter.mwB },
        .handler = Counter.handler,
    };
    try chain.next(undefined, undefined);
    try std.testing.expectEqualStrings("ABHba", Counter.calls.items);
}

test "short-circuit middleware skips downstream" {
    const Counter = struct {
        var calls: std.ArrayList(u8) = .empty;
        fn gate(_: *const Request, _: *Response, _: *Chain) !void {
            try calls.append(std.testing.allocator, 'G');
            // does not call chain.next — short-circuits
        }
        fn handler(_: *const Request, _: *Response) !void {
            try calls.append(std.testing.allocator, 'H');
        }
    };
    defer Counter.calls.deinit(std.testing.allocator);
    var chain: Chain = .{
        .middlewares = &.{Counter.gate},
        .handler = Counter.handler,
    };
    try chain.next(undefined, undefined);
    try std.testing.expectEqualStrings("G", Counter.calls.items);
}
