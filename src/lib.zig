//! zeemo — bare-metal Zig HTTP/1.1 server built directly on `io_uring`.
//!
//! Public API:
//!
//! ```zig
//! const zeemo = @import("zeemo");
//!
//! pub fn main() !void {
//!     var gpa: std.heap.smp_allocator = .{};
//!     var server = zeemo.Server.init(gpa.allocator(), .{ .port = 8080 });
//!     defer server.deinit();
//!     try server.get("/hello", helloHandler);
//!     try server.run();
//! }
//!
//! fn helloHandler(_: *const zeemo.Request, res: *zeemo.Response) !void {
//!     try res.text("Hello, World!");
//! }
//! ```

pub const Server = @import("server.zig").Server;
pub const Config = @import("server.zig").Config;
pub const Request = @import("request.zig").Request;
pub const Response = @import("response.zig").Response;
pub const ContentType = @import("response.zig").ContentType;
pub const Method = @import("http.zig").Method;
pub const HandlerFn = @import("router.zig").HandlerFn;
pub const Params = @import("router.zig").Params;
pub const MiddlewareFn = @import("middleware.zig").MiddlewareFn;
pub const ErrorHandlerFn = @import("middleware.zig").ErrorHandlerFn;
pub const Chain = @import("middleware.zig").Chain;
/// Stock middlewares ready to plug into `server.use(...)`.
pub const mw = struct {
    pub const requestLogger = @import("middleware.zig").requestLogger;
};
pub const json = @import("json.zig");
pub const static = @import("static.zig");
/// TLS support (OpenSSL-backed). Set `Config.tls = .{ ... }` to listen for
/// HTTPS on a second port. See [`tls.Config`](tls.zig).
pub const tls = @import("tls.zig");

// Force `zig build test` to walk every module so transitive tests run.
// addTest in Zig 0.16 only discovers `test {...}` blocks declared in the
// root file directly — anonymous `_ = @import(...)` references pull
// each module into compilation and surface its tests.
test {
    _ = @import("server.zig");
    _ = @import("router.zig");
    _ = @import("middleware.zig");
    _ = @import("request.zig");
    _ = @import("response.zig");
    _ = @import("http.zig");
    _ = @import("json.zig");
    _ = @import("static.zig");
}
