//! In-memory thread-safe-ish patient store. Backing-store concerns are
//! kept out of the handlers — they only see this store interface. A
//! production deployment would swap this for Postgres without touching
//! the handlers.
//!
//! Note: zeemo currently uses one process per CPU via fork; this store
//! lives entirely in one worker's address space. That's fine for a demo
//! but not for a multi-worker deployment that expects shared state — a
//! production swap to Postgres makes the state proper-shared too.

const std = @import("std");
const patient_mod = @import("patient.zig");
const Patient = patient_mod.Patient;

pub const Store = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    by_id: std.StringHashMap(Patient),
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .by_id = std.StringHashMap(Patient).init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        self.by_id.deinit();
        self.arena.deinit();
    }

    pub fn get(self: *Store, id: []const u8) ?Patient {
        return self.by_id.get(id);
    }

    /// Deep-copy `p` into the arena and insert. If `p.id` is empty we
    /// generate a fresh id; otherwise we honor the caller's id (used for
    /// PUT-create semantics).
    pub fn put(self: *Store, p: Patient) !Patient {
        const aa = self.arena.allocator();
        const id = if (p.id.len > 0)
            try aa.dupe(u8, p.id)
        else blk: {
            const fresh = try std.fmt.allocPrint(aa, "{d}", .{self.next_id});
            self.next_id += 1;
            break :blk fresh;
        };
        const stored = Patient{
            .id = id,
            .name = try copyNames(aa, p.name),
            .gender = if (p.gender) |g| try aa.dupe(u8, g) else null,
            .birthDate = if (p.birthDate) |b| try aa.dupe(u8, b) else null,
            .active = p.active,
        };
        try self.by_id.put(id, stored);
        return stored;
    }

    pub fn delete(self: *Store, id: []const u8) bool {
        return self.by_id.remove(id);
    }

    /// Linear scan with case-insensitive substring match on family name.
    /// For a real backend you'd push the predicate into the DB; here it's
    /// just enough to demonstrate FHIR search-param plumbing.
    pub fn searchByFamily(self: *Store, allocator: std.mem.Allocator, family: []const u8) ![]Patient {
        var out: std.ArrayList(Patient) = .empty;
        errdefer out.deinit(allocator);
        var it = self.by_id.valueIterator();
        while (it.next()) |p| {
            if (matchesFamily(p.*, family)) try out.append(allocator, p.*);
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn count(self: *Store) u32 {
        return @intCast(self.by_id.count());
    }
};

fn matchesFamily(p: Patient, family: []const u8) bool {
    for (p.name) |n| {
        if (n.family) |f| {
            if (eqlIgnoreCaseContains(f, family)) return true;
        }
    }
    return false;
}

fn eqlIgnoreCaseContains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, k| {
            if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

fn copyNames(aa: std.mem.Allocator, names: []const patient_mod.HumanName) ![]patient_mod.HumanName {
    const out = try aa.alloc(patient_mod.HumanName, names.len);
    for (names, 0..) |n, i| {
        out[i] = .{
            .use = if (n.use) |s| try aa.dupe(u8, s) else null,
            .family = if (n.family) |s| try aa.dupe(u8, s) else null,
            .given = if (n.given) |g| try copyStrSlice(aa, g) else null,
        };
    }
    return out;
}

fn copyStrSlice(aa: std.mem.Allocator, s: []const []const u8) ![]const []const u8 {
    const out = try aa.alloc([]const u8, s.len);
    for (s, 0..) |e, i| out[i] = try aa.dupe(u8, e);
    return out;
}
