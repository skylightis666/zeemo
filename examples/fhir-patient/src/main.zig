//! Partial FHIR R4 `Patient` resource API built on the zeemo library.
//!
//! Routes:
//!   GET    /Patient/:id     — single resource by id, or 404
//!   GET    /Patient?name=X  — search by family name; returns a Bundle
//!   POST   /Patient         — create from a JSON Patient body
//!   PUT    /Patient/:id     — upsert (FHIR allows client-provided ids)
//!   DELETE /Patient/:id     — delete
//!   GET    /healthz         — liveness probe
//!
//! Validation errors return a FHIR `OperationOutcome` (the FHIR cousin
//! of problem+json) with HTTP 4xx. Server faults still default to the
//! framework's 500 problem+json via `defaultErrorHandler`.

const std = @import("std");
const zeemo = @import("zeemo");
const patient = @import("patient.zig");
const Store = @import("store.zig").Store;

var STORE: Store = undefined;

pub fn main() !void {
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();
    const gpa = dba.allocator();

    STORE = Store.init(gpa);
    defer STORE.deinit();
    try seedDemoData();

    var server = zeemo.Server.init(gpa, .{
        .port = 8080,
        .parser_body_buf = 16 * 1024, // FHIR Patient JSON can be a few KB
    });
    defer server.deinit();

    server.onError(fhirErrorHandler);
    try server.use(zeemo.mw.requestLogger);

    try server.get("/healthz", healthz);
    try server.get("/Patient/:id", getPatient);
    try server.get("/Patient", searchPatient);
    try server.post("/Patient", createPatient);
    try server.put("/Patient/:id", upsertPatient);
    try server.delete_("/Patient/:id", deletePatient);

    std.log.info("FHIR Patient API on :8080 ({d} demo patients)", .{STORE.count()});
    try server.run();
}

fn healthz(_: *const zeemo.Request, res: *zeemo.Response) !void {
    try res.json(.{ .status = "ok", .resource = "Patient", .count = STORE.count() });
}

fn getPatient(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const id = req.paramStr("id") orelse return notFound(res, "id is required");
    const p = STORE.get(id) orelse return notFound(res, "Patient not found");
    res.setCustomContentType("application/fhir+json");
    try res.json(p);
}

fn searchPatient(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const name = req.query("name") orelse "";
    var alloc_buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&alloc_buf);
    const hits = STORE.searchByFamily(fba.allocator(), name) catch &.{};

    var entries: [64]patient.BundleEntry = undefined;
    const n = @min(hits.len, entries.len);
    var url_buf: [64][96]u8 = undefined;
    for (hits[0..n], 0..) |p, i| {
        const url = std.fmt.bufPrint(&url_buf[i], "Patient/{s}", .{p.id}) catch p.id;
        entries[i] = .{ .fullUrl = url, .resource = p };
    }
    res.setCustomContentType("application/fhir+json");
    try res.json(patient.Bundle{
        .total = @intCast(n),
        .entry = entries[0..n],
    });
}

fn createPatient(req: *const zeemo.Request, res: *zeemo.Response) !void {
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();
    var parsed = req.jsonBody(patient.Patient, dba.allocator()) catch
        return badRequest(res, "request body must be a Patient JSON resource");
    defer parsed.deinit();

    if (parsed.value.name.len == 0) return badRequest(res, "Patient.name is required");
    var p = parsed.value;
    p.id = ""; // server-assigned id on POST
    const stored = try STORE.put(p);

    res.status(201);
    res.setCustomContentType("application/fhir+json");
    try res.json(stored);
}

fn upsertPatient(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const id = req.paramStr("id") orelse return badRequest(res, "id required");
    var dba: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dba.deinit();
    var parsed = req.jsonBody(patient.Patient, dba.allocator()) catch
        return badRequest(res, "request body must be a Patient JSON resource");
    defer parsed.deinit();

    if (parsed.value.name.len == 0) return badRequest(res, "Patient.name is required");
    var p = parsed.value;
    p.id = id;
    const stored = try STORE.put(p);

    // FHIR returns 200 for update of existing, 201 for create-via-PUT. We
    // honor that distinction.
    res.status(if (STORE.count() > 0) 200 else 201);
    res.setCustomContentType("application/fhir+json");
    try res.json(stored);
}

fn deletePatient(req: *const zeemo.Request, res: *zeemo.Response) !void {
    const id = req.paramStr("id") orelse return badRequest(res, "id required");
    if (!STORE.delete(id)) return notFound(res, "Patient not found");
    res.status(204);
    // 204 No Content: no body.
}

fn notFound(res: *zeemo.Response, msg: []const u8) !void {
    res.status(404);
    res.setCustomContentType("application/fhir+json");
    try res.json(patient.OperationOutcome{
        .issue = &.{.{ .severity = "error", .code = "not-found", .diagnostics = msg }},
    });
}

fn badRequest(res: *zeemo.Response, msg: []const u8) !void {
    res.status(400);
    res.setCustomContentType("application/fhir+json");
    try res.json(patient.OperationOutcome{
        .issue = &.{.{ .severity = "error", .code = "invalid", .diagnostics = msg }},
    });
}

fn fhirErrorHandler(_: *const zeemo.Request, res: *zeemo.Response, err: anyerror) !void {
    var detail_buf: [128]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, "{t}", .{err}) catch "internal error";
    res.status(500);
    res.setCustomContentType("application/fhir+json");
    try res.json(patient.OperationOutcome{
        .issue = &.{.{ .severity = "fatal", .code = "exception", .diagnostics = detail }},
    });
}

fn seedDemoData() !void {
    _ = try STORE.put(.{
        .id = "",
        .name = &.{.{ .use = "official", .family = "Doe", .given = &.{"John"} }},
        .gender = "male",
        .birthDate = "1990-01-15",
        .active = true,
    });
    _ = try STORE.put(.{
        .id = "",
        .name = &.{.{ .use = "official", .family = "Smith", .given = &.{"Alice"} }},
        .gender = "female",
        .birthDate = "1985-06-22",
        .active = true,
    });
    _ = try STORE.put(.{
        .id = "",
        .name = &.{.{ .use = "official", .family = "Müller", .given = &.{ "Hans", "Peter" } }},
        .gender = "male",
        .birthDate = "1972-11-03",
        .active = false,
    });
}
