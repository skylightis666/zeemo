# Cookbook

Short snippets for things you'll want to do in real code.

## Auth via middleware

```zig
fn requireAuth(req: *const zeemo.Request, res: *zeemo.Response, ch: *zeemo.Chain) !void {
    const token = req.query("token") orelse {
        res.status(401);
        try res.problemJson(401, "Unauthorized", "missing token query param");
        return; // short-circuit; handler is never called
    };
    if (!std.mem.eql(u8, token, "expected-token")) {
        res.status(403);
        try res.problemJson(403, "Forbidden", "invalid token");
        return;
    }
    try ch.next(req, res);
}

try server.use(requireAuth);
```

For Bearer/JWT, swap `req.query("token")` for a header lookup:

```zig
const auth = req.header("Authorization") orelse return res.problemJson(401, "Unauthorized", "missing Authorization header");
if (!std.mem.startsWith(u8, auth, "Bearer ")) return res.problemJson(401, "Unauthorized", "expected Bearer token");
const token = auth["Bearer ".len..];
```

`req.header` is case-insensitive (per RFC 9110) and returns the trimmed
value slice from the parser buffer.

## Validate JSON body

```zig
const NewPatient = struct {
    name: []const u8,
    birthDate: ?[]const u8 = null,
};

fn createPatient(req: *const zeemo.Request, res: *zeemo.Response) !void {
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();
    var parsed = req.jsonBody(NewPatient, dba.allocator()) catch {
        res.status(400);
        try res.problemJson(400, "Invalid input", "body must be JSON matching NewPatient");
        return;
    };
    defer parsed.deinit();
    const p = parsed.value;

    if (p.name.len == 0) {
        res.status(400);
        try res.problemJson(400, "Invalid input", "name is required");
        return;
    }
    if (p.name.len > 256) {
        res.status(413);
        try res.problemJson(413, "Payload too large", "name exceeds 256 chars");
        return;
    }

    // ... do the actual work ...
    res.status(201);
    try res.json(.{ .id = "new-id", .name = p.name });
}
```

## Pagination

```zig
fn listPatients(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const limit = @min(req.queryInt("limit", u32) orelse 50, 200);
    const offset = req.queryInt("offset", u32) orelse 0;

    var items: [200]Patient = undefined;
    const n = store.range(offset, limit, &items);

    try res.json(.{
        .items = items[0..n],
        .total = store.count(),
        .limit = limit,
        .offset = offset,
    });
}
```

## CORS

```zig
fn cors(req: *const zeemo.Request, res: *zeemo.Response, ch: *zeemo.Chain) !void {
    try res.setHeader("Access-Control-Allow-Origin", "*");
    try res.setHeader("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS");
    try res.setHeader("Access-Control-Allow-Headers", "Content-Type, Authorization");
    if (req.method == .OPTIONS) {
        res.status(204);
        return; // short-circuit preflight
    }
    try ch.next(req, res);
}
```

`res.setHeader` writes into a 256-byte per-response scratch buffer; if
you exceed that it returns `error.HeadersTooLarge`. Don't pass
`Content-Type` / `Content-Length` / `Content-Encoding` / `Connection`
through it — the framework writes those itself.

## Health check

```zig
try server.get("/healthz", health);

fn health(_: *const zeemo.Request, res: *zeemo.Response) !void {
    try res.json(.{ .status = "ok", .uptime_sec = process_uptime() });
}
```

Pair with a Kubernetes liveness/readiness probe pointing at `/healthz`.

## Graceful drain on deploy

Already wired in. zeemo drains its io_uring queue and closes active
connections when it receives SIGTERM or SIGINT, then exits. No
configuration needed.

```sh
docker stop -t 10 my-api  # 10-second drain window before SIGKILL
```

## Custom error envelope

Default is RFC 7807 `application/problem+json`. To return a
domain-specific shape (e.g. FHIR `OperationOutcome`):

```zig
server.onError(myErrorHandler);

fn myErrorHandler(_: *const zeemo.Request, res: *zeemo.Response, err: anyerror) !void {
    var detail: [128]u8 = undefined;
    const d = std.fmt.bufPrint(&detail, "{t}", .{err}) catch "error";
    res.status(500);
    res.setCustomContentType("application/fhir+json");
    try res.json(.{
        .resourceType = "OperationOutcome",
        .issue = &.{.{
            .severity = "error",
            .code = "exception",
            .diagnostics = d,
        }},
    });
}
```

## Serve assets from disk

```zig
const allocator = ...;
var dir = zeemo.static.Dir.init(allocator, "/var/www/assets");
defer dir.deinit();

// Add every asset you want served. For each, zeemo reads the file +
// any `.br` / `.gz` siblings and pre-bakes the response.
try dir.add("index.html", "text/html; charset=utf-8", .{ .compressible = true });
try dir.add("style.css",  "text/css",                  .{ .compressible = true });
try dir.add("app.js",     "application/javascript",    .{ .compressible = true });
try dir.add("logo.svg",   "image/svg+xml",             .{ .compressible = true });
try dir.add("hero.webp",  "image/webp",                .{ .compressible = false });
zeemo.static.setDir(&dir);

try server.staticMount("/static/", "/var/www/assets", zeemo.static.registerHandler());
```

Each request to `/static/index.html` etc. is a single `send()` of
pre-rendered bytes. The handler reads `req.accepts_br` /
`req.accepts_gzip` to choose between the plain, `.br`, and `.gz`
variants automatically.

## REST CRUD pattern

The full pattern lives in [`examples/fhir-patient`](../examples/fhir-patient/),
but the shape is:

```zig
try server.get("/things/:id", getThing);
try server.get("/things",     searchThings);
try server.post("/things",    createThing);
try server.put("/things/:id", upsertThing);
try server.delete_("/things/:id", deleteThing);
```

Each handler:

1. Pull params/query (`req.paramStr`, `req.query`).
2. For write verbs: `req.jsonBody(T, alloc)` + validate.
3. Touch storage (in-memory, Postgres — your call).
4. `res.status(...); try res.json(...)` or signal an error via
   `res.problemJson(...)`.

The framework stays out of your data layer.
