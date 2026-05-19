# zeemo

A Zig HTTP/1.1 server framework built on Linux `io_uring`.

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

## What you get

- **`io_uring` event loop** — multishot accept and recv, fork-workers pinned
  to CPUs via `sched_setaffinity`, `SO_REUSEPORT` for kernel-side load
  balancing. Shared-nothing, no per-request synchronization.
- **Hand-written HTTP/1.1 parser** — `Content-Length` and chunked bodies,
  keep-alive, pipelining, robust to TCP fragmentation.
- **Pipelined response batching** — multiple responses concatenated into
  a single `send()` syscall when the client pipelines.
- **Middleware pipeline** — `server.use(mw)` with `chain.next()` chaining;
  short-circuit by returning without calling next.
- **Body parsing** — `req.jsonBody(T, alloc)` (typed JSON), `req.formGet`
  (URL-encoded form), with percent-decoding.
- **Generic JSON serializer** — `res.json(value)` walks the value's type
  at comptime; no `derive(Serialize)` macro needed.
- **Static file serving** — pre-bakes the full HTTP response for each
  encoding variant (plain / `.br` / `.gz`) at startup; the request-time
  handler picks based on `Accept-Encoding` and sends pre-baked bytes.
- **Error handling** — `server.onError` catches handler/middleware
  errors; default is RFC 7807 problem+json.
- **Graceful shutdown** — SIGTERM / SIGINT drains in-flight ops and
  closes connections cleanly; `PR_SET_PDEATHSIG` keeps child workers in
  sync with the parent.
- **Configurable buffers** — parser header buffer, body buffer, write
  buffer all sized via `Server.Config` so you can tune for upload-heavy
  vs small-response workloads.

## Status

Powers two HttpArena leaderboard entries:

- **zeemo** (engine category) — currently #1 on `baseline-4096` and
  `json-4096` (composite-with-mem). Uses raw socket dispatch.
- **zeemo-tuned** (tuned category, PR #739) — same io_uring core, but
  through this library's public API.

Linux-only. Built and tested against Zig 0.16.

## Install

```sh
zig fetch --save 'https://github.com/skylightis666/zeemo/archive/main.tar.gz'
```

In `build.zig`:

```zig
const zeemo_dep = b.dependency("zeemo", .{ .target = target });
exe_mod.addImport("zeemo", zeemo_dep.module("zeemo"));
```

## Documentation

- [Getting started](docs/getting-started.md) — first endpoint in 5 minutes
- [Architecture](docs/architecture.md) — io_uring loop, fork-workers, lifecycle
- [API reference](docs/api-reference.md) — every public symbol
- [Deployment](docs/deployment.md) — Docker, systemd, tuning
- [Cookbook](docs/cookbook.md) — auth, validation, CORS, CRUD patterns

## Examples

- [`examples/hello_world/`](examples/hello_world/) — 3-endpoint demo
- [`examples/fhir-patient/`](examples/fhir-patient/) — partial FHIR R4
  Patient resource with GET/POST/PUT/DELETE, search, OperationOutcome
  error envelopes — a real shape of what you'd ship in a healthcare
  backend.
- [`examples/httparena-tuned/`](examples/httparena-tuned/) — the
  HttpArena tuned-category submission

## Tests

```sh
zig build test --summary all
```

33+ unit tests covering the parser, JSON serializer, router, request/
response builders, middleware chain, and the server dispatch pipeline.
