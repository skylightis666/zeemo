# Getting Started

A 5-minute walkthrough from "empty directory" to a running HTTP server.

## Prerequisites

- Linux (x86_64 or aarch64) — `io_uring` is a Linux-only kernel feature
- Zig 0.16+ — install from https://ziglang.org/download/

zeemo works on Docker / containers / VMs as long as the host kernel
allows the `io_uring_setup` syscall. Docker's default seccomp profile
disables io_uring on some distros — see [deployment](deployment.md) for
the override.

## Create a project

```sh
mkdir my-api && cd my-api
zig init
```

Add zeemo to `build.zig.zon`:

```sh
zig fetch --save 'https://github.com/skylightis666/zeemo/archive/main.tar.gz'
```

Wire it into `build.zig`:

```zig
const zeemo_dep = b.dependency("zeemo", .{ .target = target });
exe_mod.addImport("zeemo", zeemo_dep.module("zeemo"));
```

## Your first endpoint

`src/main.zig`:

```zig
const std = @import("std");
const zeemo = @import("zeemo");

pub fn main() !void {
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();

    var server = zeemo.Server.init(dba.allocator(), .{ .port = 8080 });
    defer server.deinit();

    try server.use(zeemo.mw.requestLogger);
    try server.get("/hello", hello);
    try server.run();
}

fn hello(_: *const zeemo.Request, res: *zeemo.Response) !void {
    try res.text("Hello, World!");
}
```

Build and run:

```sh
zig build run
# in another terminal:
curl http://localhost:8080/hello
# → Hello, World!
```

## Path parameters

```zig
try server.get("/echo/:name", echo);

fn echo(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const name = req.paramStr("name") orelse "stranger";
    try res.printText("hi {s}", .{name});
}
```

`/echo/alice` → `hi alice`.

## JSON in / JSON out

```zig
try server.post("/items", createItem);

const Item = struct { name: []const u8, qty: i32 };

fn createItem(req: *const zeemo.Request, res: *zeemo.Response) !void {
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();
    var parsed = try req.jsonBody(Item, dba.allocator());
    defer parsed.deinit();

    res.status(201);
    try res.json(.{ .ok = true, .received = parsed.value });
}
```

`req.jsonBody(T, allocator)` is `std.json.parseFromSlice(T, ...)` plus
zeemo defaults (ignore unknown fields, always-alloc). `res.json(value)`
walks `value` via comptime reflection — no `serde`-style derive needed.

## Middleware

A middleware sees the request, optionally mutates the response, and
either passes control downstream by calling `chain.next` or
short-circuits by returning:

```zig
fn authMw(req: *const zeemo.Request, res: *zeemo.Response, chain: *zeemo.Chain) !void {
    const auth = req.query("token") orelse {
        res.status(401);
        try res.text("missing token");
        return; // short-circuit — handler is never called
    };
    if (!std.mem.eql(u8, auth, "secret")) {
        res.status(403);
        try res.text("invalid token");
        return;
    }
    try chain.next(req, res); // pass to next mw / handler
}

try server.use(authMw);
```

`zeemo.mw.requestLogger` is provided out of the box and writes one
`std.log.info` line per request. Application code customizes the
destination via `std.options.logFn`.

## Error handling

A handler that returns `error.X` triggers `server.onError`. The default
is a 500 `application/problem+json`; override for a custom envelope:

```zig
server.onError(myErrorHandler);

fn myErrorHandler(_: *const zeemo.Request, res: *zeemo.Response, err: anyerror) !void {
    var buf: [128]u8 = undefined;
    const detail = std.fmt.bufPrint(&buf, "{t}", .{err}) catch "?";
    try res.problemJson(500, "Service Error", detail);
}
```

Inside a handler you can also signal validation failures directly:

```zig
if (parsed.value.name.len == 0) {
    res.status(400);
    try res.problemJson(400, "Invalid input", "name is required");
    return;
}
```

## Static files

```zig
const static_dir = try zeemo.static.Dir.init(allocator, "/var/www");
try static_dir.add("index.html", "text/html; charset=utf-8", .{ .compressible = true });
try static_dir.add("style.css", "text/css", .{ .compressible = true });
zeemo.static.setDir(&static_dir);
try server.staticMount("/static/", "/var/www", zeemo.static.registerHandler());
```

zeemo reads each file at startup and pre-bakes the full HTTP response
for every variant (uncompressed, `.br`, `.gz` if present on disk next
to the original). At request time it picks the matching variant based
on the client's `Accept-Encoding` and sends the pre-baked bytes — zero
copy on the hot path.

## Next

- [Architecture](architecture.md) — io_uring loop, fork-workers, lifecycle
- [API reference](api-reference.md) — every public symbol
- [Deployment](deployment.md) — Docker, systemd, tuning knobs
- [Examples](../examples/) — `hello_world` and the FHIR Patient API
