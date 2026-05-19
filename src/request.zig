//! Thin user-facing view over a parsed HTTP request, plus helpers for the
//! common parameter-extraction patterns the benchmark profiles need.

const std = @import("std");
const http = @import("http.zig");
const router = @import("router.zig");

pub const Request = struct {
    method: http.Method,
    /// Path without query (e.g. "/json/5").
    path: []const u8,
    /// Query string without leading '?' (e.g. "m=3&x=1"). Empty if none.
    raw_query: []const u8,
    /// Request body bytes. Empty for GET. For chunked or large bodies the
    /// streaming API on the server can yield additional chunks past this.
    body: []const u8,
    /// Set when the client sent `Connection: close`.
    close: bool,
    /// `Accept-Encoding` contained a `br` token.
    accepts_br: bool = false,
    /// `Accept-Encoding` contained a `gzip` token.
    accepts_gzip: bool = false,
    /// Path params captured by the router (`:name` segments).
    params: router.Params,

    pub fn query(self: *const Request, name: []const u8) ?[]const u8 {
        var it = std.mem.tokenizeScalar(u8, self.raw_query, '&');
        while (it.next()) |pair| {
            if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
            }
        }
        return null;
    }

    pub fn queryInt(self: *const Request, name: []const u8, comptime T: type) ?T {
        const v = self.query(name) orelse return null;
        return std.fmt.parseInt(T, v, 10) catch null;
    }

    pub fn param(self: *const Request, name: []const u8, comptime T: type) !T {
        const v = self.params.get(name) orelse return error.MissingParam;
        return std.fmt.parseInt(T, v, 10);
    }

    pub fn paramStr(self: *const Request, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    /// Parse the body as JSON into a typed struct. Caller owns the
    /// returned `Parsed(T)` and must call `.deinit()` when done.
    ///
    /// ```zig
    /// const Patient = struct { name: []const u8, birthdate: []const u8 };
    /// var parsed = try req.jsonBody(Patient, allocator);
    /// defer parsed.deinit();
    /// const p = parsed.value;
    /// ```
    pub fn jsonBody(self: *const Request, comptime T: type, allocator: std.mem.Allocator) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, allocator, self.body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
    }

    /// Look up a value in an `application/x-www-form-urlencoded` body.
    /// Returns a *percent-decoded* copy allocated from `allocator`.
    /// Returns null if the key is absent or the body isn't form-encoded.
    pub fn formGet(self: *const Request, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
        var it = std.mem.tokenizeScalar(u8, self.body, '&');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const k = pair[0..eq];
            // Form key names are themselves percent-encodable; for the
            // workloads we care about they're plain ASCII identifiers, so
            // we compare byte-for-byte and rely on the URL spec disallowing
            // bare special chars there.
            if (!std.mem.eql(u8, k, name)) continue;
            return try urlDecode(allocator, pair[eq + 1 ..]);
        }
        return null;
    }

    /// Parse a form-encoded integer value. Returns null if absent or
    /// the value isn't a valid integer in base 10.
    pub fn formInt(self: *const Request, allocator: std.mem.Allocator, name: []const u8, comptime T: type) !?T {
        const v = try self.formGet(allocator, name) orelse return null;
        defer allocator.free(v);
        return std.fmt.parseInt(T, v, 10) catch null;
    }

    /// Returns the suffix of `path` after the given prefix, or null if the
    /// path doesn't start with that prefix. Useful in static-mount handlers
    /// to recover the filesystem-relative path.
    pub fn pathSuffix(self: *const Request, prefix: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, self.path, prefix)) return null;
        return self.path[prefix.len..];
    }
};

/// Percent-decode an URL-encoded slice, also turning `+` into space (the
/// `x-www-form-urlencoded` convention). Returns an allocator-owned copy.
fn urlDecode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            try out.append(allocator, ' ');
        } else if (c == '%' and i + 2 < s.len) {
            const hi = hexDigit(s[i + 1]) orelse {
                try out.append(allocator, c);
                continue;
            };
            const lo = hexDigit(s[i + 2]) orelse {
                try out.append(allocator, c);
                continue;
            };
            try out.append(allocator, (hi << 4) | lo);
            i += 2;
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

test "query parsing" {
    const req: Request = .{
        .method = .GET,
        .path = "/x",
        .raw_query = "a=13&b=42&m=3",
        .body = "",
        .close = false,
        .params = .{},
    };
    try std.testing.expectEqualStrings("13", req.query("a").?);
    try std.testing.expectEqualStrings("3", req.query("m").?);
    try std.testing.expect(req.query("z") == null);
    try std.testing.expectEqual(@as(?i64, 13), req.queryInt("a", i64));
}

test "jsonBody parses typed struct" {
    const Body = struct { name: []const u8, age: i32 };
    const req: Request = .{
        .method = .POST,
        .path = "/x",
        .raw_query = "",
        .body = "{\"name\":\"alice\",\"age\":30}",
        .close = false,
        .params = .{},
    };
    var parsed = try req.jsonBody(Body, std.testing.allocator);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("alice", parsed.value.name);
    try std.testing.expectEqual(@as(i32, 30), parsed.value.age);
}

test "formGet decodes percent-encoding and +" {
    const req: Request = .{
        .method = .POST,
        .path = "/x",
        .raw_query = "",
        .body = "name=alice+smith&note=hello%20world%21",
        .close = false,
        .params = .{},
    };
    const name = (try req.formGet(std.testing.allocator, "name")).?;
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("alice smith", name);
    const note = (try req.formGet(std.testing.allocator, "note")).?;
    defer std.testing.allocator.free(note);
    try std.testing.expectEqualStrings("hello world!", note);
    try std.testing.expect((try req.formGet(std.testing.allocator, "missing")) == null);
}
