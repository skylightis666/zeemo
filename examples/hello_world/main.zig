const std = @import("std");
const zeemo = @import("zeemo");

pub fn main() !void {
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();
    const allocator = dba.allocator();

    var server = zeemo.Server.init(allocator, .{ .port = 8080 });
    defer server.deinit();

    // Stock request-logger middleware: writes one `std.log.info` line per
    // request via std.log, which the user redirects with `std_options.logFn`.
    try server.use(zeemo.mw.requestLogger);

    try server.get("/hello", helloHandler);
    try server.get("/echo/:name", echoHandler);
    try server.get("/json", jsonHandler);

    try server.run();
}

fn helloHandler(_: *const zeemo.Request, res: *zeemo.Response) !void {
    try res.text("Hello, World!");
}

fn echoHandler(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const name = req.paramStr("name") orelse "stranger";
    try res.printText("hi {s}", .{name});
}

fn jsonHandler(_: *const zeemo.Request, res: *zeemo.Response) !void {
    try res.json(.{ .ok = true, .build = "zeemo-lib", .version = "0.1.0" });
}
