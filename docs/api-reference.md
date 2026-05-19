# API reference

Every public symbol in `zeemo`. Examples assume `const zeemo = @import("zeemo")`.

## `zeemo.Server`

The HTTP server. One instance per process; `run()` forks workers.

```zig
const Server = struct {
    pub fn init(allocator: std.mem.Allocator, config: zeemo.Config) Server;
    pub fn deinit(self: *Server) void;

    // Route registration — match against the parsed request line.
    pub fn get(self: *Server, pattern: []const u8, h: HandlerFn) !void;
    pub fn post(self: *Server, pattern: []const u8, h: HandlerFn) !void;
    pub fn put(self: *Server, pattern: []const u8, h: HandlerFn) !void;
    pub fn delete_(self: *Server, pattern: []const u8, h: HandlerFn) !void;
    pub fn patch(self: *Server, pattern: []const u8, h: HandlerFn) !void;

    // Patterns support `:name` segment capture: `/users/:id`.
    // Static mount: any GET under `url_prefix` is forwarded to `handler`.
    pub fn staticMount(self: *Server, url_prefix: []const u8, fs_root: []const u8, h: HandlerFn) !void;

    // Middleware in registration order around the route handler.
    pub fn use(self: *Server, mw: MiddlewareFn) !void;
    // Override the catch-all error renderer. Default = 500 problem+json.
    pub fn onError(self: *Server, h: ErrorHandlerFn) void;

    // Fork-and-run. Returns on SIGTERM / SIGINT after draining.
    pub fn run(self: *Server) !void;
};
```

## `zeemo.Config`

Runtime knobs passed to `Server.init`. All fields have sensible
defaults; tune only what you measure.

```zig
const Config = struct {
    port: u16 = 8080,
    /// Highest fd we'll accept. Sets the size of the fd → Slot lookup table.
    max_fd: u32 = 4096,
    /// Per-worker pool of 16 KiB response buffers used by JSON handlers.
    big_pool_size: u32 = 128,
    /// io_uring submission queue depth.
    ring_entries: u16 = 4096,
    /// `listen(2)` backlog.
    listen_backlog: u32 = 1024,
    /// Restrict workers to this CPU count (defaults to cgroup affinity).
    worker_count: ?u32 = null,
    /// Per-connection header+request-line buffer. Pipelined batches go here.
    parser_header_buf: u32 = 2048,
    /// Per-connection body buffer. Crank for upload-style endpoints.
    parser_body_buf: u32 = 512,
    /// Per-connection inline write buffer for small-response pipelining.
    write_inline_bytes: u32 = 4 * 1024,
    /// Paths starting with this prefix use the per-worker big-buffer pool
    /// (16 KiB each). Default fits HttpArena's `/json/{count}` profile;
    /// set to `""` to disable the detour.
    big_buf_path_prefix: []const u8 = "/json/",
};
```

## `zeemo.Request`

Handler-facing view over a parsed HTTP/1.1 request. Always passed as
`*const Request` — handlers can read but not mutate.

```zig
const Request = struct {
    method: zeemo.Method,
    /// Path without query (e.g. "/json/5").
    path: []const u8,
    /// Query string without the '?' (e.g. "m=3&x=1"). Empty if absent.
    raw_query: []const u8,
    /// Body bytes — empty for GET.
    body: []const u8,
    /// Client sent `Connection: close`.
    close: bool,
    /// `Accept-Encoding` contained `br` / `gzip`.
    accepts_br: bool,
    accepts_gzip: bool,
    /// Path params captured by the router (`:name` segments).
    params: zeemo.Params,

    // Query lookups
    pub fn query(self: *const Request, name: []const u8) ?[]const u8;
    pub fn queryInt(self: *const Request, name: []const u8, comptime T: type) ?T;

    // Path params
    pub fn param(self: *const Request, name: []const u8, comptime T: type) !T;
    pub fn paramStr(self: *const Request, name: []const u8) ?[]const u8;

    // Header lookup — case-insensitive per RFC 9110; returns the trimmed
    // value slice, or null if the header is absent.
    pub fn header(self: *const Request, name: []const u8) ?[]const u8;

    // Body parsing
    pub fn jsonBody(self: *const Request, comptime T: type, allocator: std.mem.Allocator) !std.json.Parsed(T);
    pub fn formGet(self: *const Request, allocator: std.mem.Allocator, name: []const u8) !?[]u8;
    pub fn formInt(self: *const Request, allocator: std.mem.Allocator, name: []const u8, comptime T: type) !?T;

    // Path helpers
    pub fn pathSuffix(self: *const Request, prefix: []const u8) ?[]const u8;
};
```

`jsonBody` ignores unknown fields (lenient for forward-compat) and
always allocates strings (safe to use `parsed.value` across allocator
boundaries). Caller owns the returned `Parsed(T)` and must call
`.deinit()`.

## `zeemo.Response`

Handler-facing builder. Always passed as `*Response`.

```zig
const Response = struct {
    status_code: u16,
    content_type: ContentType,
    close_conn: bool,

    // Set the HTTP status (defaults to 200).
    pub fn status(self: *Response, code: u16) void;

    // Body writers — set content_type appropriately.
    pub fn text(self: *Response, s: []const u8) !void;
    pub fn printText(self: *Response, comptime fmt: []const u8, args: anytype) !void;
    pub fn json(self: *Response, value: anytype) !void;
    pub fn raw(self: *Response, ct: ContentType, bytes: []const u8) !void;

    // RFC 7807 problem details error envelope.
    pub fn problemJson(self: *Response, code: u16, title: []const u8, detail: []const u8) !void;

    // Override Content-Type without changing semantics. `json()` respects
    // a previously set custom Content-Type (e.g. application/fhir+json).
    pub fn setCustomContentType(self: *Response, ct: []const u8) void;
    // `Content-Encoding: br` / `gzip` / etc.
    pub fn setContentEncoding(self: *Response, encoding: []const u8) void;
    // Append a user-defined response header. Combined extras cap at 256 B —
    // beyond that returns error.HeadersTooLarge. Don't pass Content-Type /
    // Content-Length / Content-Encoding / Connection — the framework owns
    // those.
    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void;

    // gzip the JSON body in place. Sets Content-Encoding: gzip. Use when
    // req.accepts_gzip is true.
    pub fn jsonGzipped(self: *Response, value: anytype) !void;

    // Bypass the body builder and hand the server a pre-rendered HTTP
    // response. Used by the static handler for zero-copy serving.
    pub fn sendPreBaked(self: *Response, bytes: []const u8) void;
};
```

`json(value)` walks `value`'s type via `@typeInfo`:

- `bool` → `true` / `false`
- ints, floats → decimal
- `[]const u8` → JSON string (control chars escaped)
- slices and arrays of other types → JSON array
- structs → JSON object (field names → keys, declaration order)
- `?T` → `null` or recurse
- enums → `"<tag-name>"`

No `derive(Serialize)` macro — comptime reflection covers it.

## Middleware

```zig
const HandlerFn      = *const fn (req: *const Request, res: *Response) anyerror!void;
const MiddlewareFn   = *const fn (req: *const Request, res: *Response, chain: *Chain) anyerror!void;
const ErrorHandlerFn = *const fn (req: *const Request, res: *Response, err: anyerror) anyerror!void;

// Stack-allocated per request; passed to each middleware.
pub const Chain = struct {
    pub fn next(self: *Chain, req: *const Request, res: *Response) anyerror!void;
};

// Stock middleware.
pub const mw = struct {
    pub const requestLogger: MiddlewareFn;
};
```

A middleware either:

- Calls `chain.next(req, res)` to pass to the next mw / handler. Code
  after the call runs after the handler returns (good for logging,
  timing, response-shaping).
- Returns without calling `chain.next` to short-circuit. Whatever it
  wrote to `res` is the response.

## `zeemo.json`

Standalone access to the generic JSON serializer used by `Response.json`.

```zig
pub fn write(w: *std.Io.Writer, value: anytype) !void;
```

## `zeemo.static`

```zig
pub const Dir = struct {
    pub fn init(allocator: std.mem.Allocator, fs_root: []const u8) Dir;
    pub fn deinit(self: *Dir) void;

    pub fn add(self: *Dir, name: []const u8, content_type: []const u8, opts: AddOpts) !void;
};

pub const AddOpts = struct {
    /// Look for `<name>.br` and `<name>.gz` siblings on disk and pre-bake
    /// encoded variants. Skip for already-compressed formats (woff2, webp).
    compressible: bool = false,
};

pub fn setDir(d: *const Dir) void;
pub fn registerHandler() HandlerFn; // pass to server.staticMount
```

Once initialized:

1. `Dir.init(allocator, "/var/www")` creates the cache.
2. For each file you want served, call `dir.add(name, content_type, .{ .compressible = ... })`.
   The library reads the file (and its `.br` / `.gz` siblings if
   `compressible`) and pre-bakes the full HTTP response for each
   variant.
3. `setDir(&dir)` binds the cache to the static handler's global
   slot (the handler signature is fixed by the router).
4. `server.staticMount("/static/", "/var/www", zeemo.static.registerHandler())`.

At request time the handler picks the right variant based on
`req.accepts_br` / `req.accepts_gzip` and hands the pre-baked bytes to
`res.sendPreBaked` — zero copy, no rendering.

## Types and enums

```zig
pub const Method = enum { GET, POST, PUT, DELETE, PATCH, HEAD, OPTIONS, OTHER };

pub const ContentType = enum {
    text_plain,
    application_json,
    application_octet_stream,
    text_html,
    custom,
};

pub const Params = struct {
    pub fn get(self: *const Params, name: []const u8) ?[]const u8;
};
```
