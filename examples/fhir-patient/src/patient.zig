//! FHIR R4 `Patient` resource — see https://hl7.org/fhir/R4/patient.html.
//! Trimmed to the fields a "partial" implementation actually needs to
//! cover the GET/POST/PUT/DELETE flow without dragging in the full
//! 100-field schema.

const std = @import("std");

pub const HumanName = struct {
    use: ?[]const u8 = null,
    family: ?[]const u8 = null,
    given: ?[]const []const u8 = null,
};

pub const Patient = struct {
    resourceType: []const u8 = "Patient",
    /// Server-assigned on POST; client-provided on PUT (FHIR allows
    /// client-set ids for upsert). Empty on incoming POST bodies.
    id: []const u8 = "",
    name: []const HumanName = &.{},
    gender: ?[]const u8 = null,
    birthDate: ?[]const u8 = null,
    active: ?bool = null,
};

/// Search-result wrapper. FHIR returns search hits in a Bundle of type
/// "searchset" with the total count and one entry per matched resource.
pub const BundleEntry = struct {
    fullUrl: []const u8,
    resource: Patient,
};

pub const Bundle = struct {
    resourceType: []const u8 = "Bundle",
    type: []const u8 = "searchset",
    total: u32,
    entry: []const BundleEntry,
};

/// Error envelope. FHIR uses OperationOutcome where REST APIs use
/// problem+json. Same role, different shape.
pub const Issue = struct {
    severity: []const u8 = "error",
    code: []const u8 = "invalid",
    diagnostics: []const u8,
};

pub const OperationOutcome = struct {
    resourceType: []const u8 = "OperationOutcome",
    issue: []const Issue,
};
