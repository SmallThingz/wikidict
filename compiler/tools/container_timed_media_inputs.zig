//! Build-only custody of normal-parser quota observations. An observation
//! supplies a page budget proof; each actual file still needs classification.
const std = @import("std");
pub const media = @import("container_timed_media.zig");

pub const schema = "normal-it-timed-media-budget-inputs.v1";
pub const helper_sha256 = "be4daa191f82c90de534a9d2ee861ced1b4de4c63af5e41ce62ced85fb458efd";

pub const Observation = struct {
    title: []const u8,
    page_id: u64,
    revision_id: u64,
    raw_sha256: []const u8,
    expanded_sha256: []const u8,
    response_sha256: []const u8,
    request_sha256: []const u8,
    response: []const u8,
    normal_effect: ?[]const u8 = null,
    normal_effect_v2: ?[]const u8 = null,
};

// This complete issued record commits to the retained HTTP receipt, full
// normal response, actual player range, and the page/source/occurrence tuple.
// A caller cannot self-hash a replacement capture into authority. It proves
// this current-normal occurrence only, including any page-specific exception.
const normal_effect_sha256 = "475fa19d5365a03b0d09e70b45b9b6139cba013acf2861ad7183eceb180e0aef";
const ObservedRecord = struct {
    schema: []const u8,
    title: []const u8,
    page_id: u64,
    revision_id: u64,
    raw_sha256: []const u8,
    expanded_sha256: []const u8,
    normal_request_sha256: []const u8,
    normal_receipt_sha256: []const u8,
    normal_response_sha256: []const u8,
    html_sha256: []const u8,
    player_start: usize,
    player_end: usize,
    player_sha256: []const u8,
    raw_start: usize,
    expanded_start: usize,
    operand: []const u8,
    effect: media.Effect,
};


// Unlike the legacy code-pinned Firenze specimen, this is an externally issued
// observation. The selected immutable Book/profile/issuer and capture election
// MUST be authenticated by the build custodian. Embedded hashes and a matching
// Worker profile establish consistency, not independent HTTP authenticity.
const SelectedObservedRecord = struct {
    occurrence: ObservedRecord,
    provider_row: []const u8,
    raw_operand: []const u8,
    evidence_selection_sha256: []const u8,
    source_form: enum { list, bare } = .list,
};

fn selectedRecord(a: std.mem.Allocator, bytes: []const u8, row: Observation,
    provider: []const u8) !SelectedObservedRecord
{
    const selected = std.json.parseFromSliceLeaky(SelectedObservedRecord, a, bytes,
        .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid(),
    };
    const r = selected.occurrence;
    const version_matches = if (selected.source_form == .bare)
        std.mem.eql(u8, r.schema, "normal-it-observed-timed-occurrence.v3")
    else std.mem.eql(u8, r.schema, "normal-it-observed-timed-occurrence.v2");
    if (!version_matches or
        r.effect != .audio_player or r.page_id != row.page_id or r.revision_id != row.revision_id or
        !std.mem.eql(u8, r.title, row.title) or !std.mem.eql(u8, r.raw_sha256, row.raw_sha256) or
        !std.mem.eql(u8, r.expanded_sha256, row.expanded_sha256) or
        r.player_start >= r.player_end or r.player_end > 512 * 1024 or
        r.raw_start >= 1024 * 1024 or r.expanded_start >= 1024 * 1024 or
        r.operand.len < 12 or r.operand.len > 512 or
        !std.mem.startsWith(u8, r.operand, "[[File:") or !std.mem.endsWith(u8, r.operand, "]]")) return invalid();
    inline for (.{ "normal_request_sha256", "normal_receipt_sha256", "normal_response_sha256",
        "html_sha256", "player_sha256" }) |field| _ = try digest(@field(r, field));
    _ = try digest(selected.evidence_selection_sha256);
    const filename = r.operand[7 .. r.operand.len - 2];
    if (!std.unicode.utf8ValidateSlice(filename) or
        std.mem.indexOfAny(u8, filename, "[]{}<>|&%#~_:\x00\r\n") != null or
        selected.raw_operand.len != "{{Audio|".len + filename.len + "}}".len or
        !std.mem.startsWith(u8, selected.raw_operand, "{{Audio|") or
        !std.mem.endsWith(u8, selected.raw_operand, "}}") or
        !std.mem.eql(u8, selected.raw_operand[8 .. selected.raw_operand.len - 2], filename) or
        selected.provider_row.len > 2048 or std.mem.indexOfAny(u8, selected.provider_row, "\r\n") != null) return invalid();
    var fields = std.mem.splitScalar(u8, selected.provider_row, '\t');
    if (!std.mem.eql(u8, fields.next() orelse return invalid(), r.operand[2 .. r.operand.len - 2])) return invalid();
    for ([_][]const u8{ "1", "0", "0", "AUDIO" }) |expected|
        if (!std.mem.eql(u8, fields.next() orelse return invalid(), expected)) return invalid();
    const canonical = fields.next() orelse return invalid();
    if (canonical.len <= 5 or !std.mem.startsWith(u8, canonical, "File:") or fields.next() != null) return invalid();
    // Catalog.open above authenticates this exact provider. This check binds an
    // alias/type, never an independent bad-file or successful-transform grant.
    var lines = std.mem.splitScalar(u8, provider, '\n');
    var matches: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, selected.provider_row)) matches += 1;
    }
    if (matches != 1) return invalid();
    return selected;
}


// The bare form is a root physical line, not a spelling found inside another
// source operation. This conservative source scanner mirrors the issuer's
// closed-prefix domain; actual contribution still checks live table/HTML state.
fn bareAudioPrefixClosed(prefix: []const u8) bool {
    if (std.mem.indexOfAny(u8, prefix, "<>") != null or
        std.mem.indexOf(u8, prefix, "{|") != null or std.mem.indexOf(u8, prefix, "|}") != null or
        std.mem.indexOf(u8, prefix, "{{{") != null or std.mem.indexOf(u8, prefix, "}}}") != null) return false;
    var stack: [128]u8 = undefined;
    var count: usize = 0;
    var at: usize = 0;
    while (at < prefix.len) {
        const rest = prefix[at..];
        if (std.mem.startsWith(u8, rest, "{{") or std.mem.startsWith(u8, rest, "[[")) {
            if (count == stack.len) return false;
            stack[count] = rest[0]; count += 1; at += 2;
        } else if (std.mem.startsWith(u8, rest, "}}") or std.mem.startsWith(u8, rest, "]]")) {
            if (count == 0 or stack[count - 1] != (if (rest[0] == '}') @as(u8, '{') else '[')) return false;
            count -= 1; at += 2;
        } else at += 1;
    }
    return count == 0;
}

pub const Reference = struct {
    schema: []const u8,
    helper_sha256: []const u8,
    source_proof_sha256: []const u8,
    namespace_sha256: []const u8,
    module_selection_sha256: []const u8,
    catalog_sha256: []const u8,
    catalog: []const u8,
    observations: []const Observation,
};

fn invalid() error{InvalidTimedMediaInput} { return error.InvalidTimedMediaInput; }

fn digest(text: []const u8) ![32]u8 {
    if (text.len != 64) return invalid();
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, text) catch return invalid();
    if (std.mem.allEqual(u8, &result, 0) or !std.mem.eql(u8, text, &std.fmt.bytesToHex(result, .lower))) return invalid();
    return result;
}

fn bound(bytes: []const u8, expected: []const u8) !bool {
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    return std.mem.eql(u8, &actual, &(try digest(expected)));
}

pub fn validReference(ref: Reference) !void {
    if (!std.mem.eql(u8, ref.schema, schema) or !std.mem.eql(u8, ref.helper_sha256, helper_sha256) or
        ref.catalog.len == 0 or ref.catalog.len > 16 * 1024 or ref.observations.len > 4096 or
        !try bound(ref.catalog, ref.catalog_sha256)) return invalid();
    _ = try digest(ref.source_proof_sha256);
    _ = try digest(ref.namespace_sha256);
    _ = try digest(ref.module_selection_sha256);
    for (ref.observations, 0..) |row, i| {
        if (row.page_id == 0 or row.revision_id == 0 or row.title.len == 0 or row.title.len > 4096 or
            !std.unicode.utf8ValidateSlice(row.title) or std.mem.indexOfAny(u8, row.title, "\x00\r\n") != null or
            row.response.len == 0 or row.response.len > 128 * 1024 or !try bound(row.response, row.response_sha256)) return invalid();
        if (row.normal_effect_v2) |record| {
            if (row.normal_effect != null or record.len == 0 or record.len > 4096) return invalid();
        }
        if (row.normal_effect) |record| {
            if (record.len > 4096 or !try bound(record, normal_effect_sha256)) return invalid();
        }
        _ = try digest(row.raw_sha256);
        _ = try digest(row.expanded_sha256);
        _ = try digest(row.request_sha256);
        for (ref.observations[0..i]) |prior| {
            if (prior.page_id == row.page_id or std.mem.eql(u8, prior.title, row.title)) return invalid();
        }
    }
}

pub const Page = struct { catalog: *const media.Catalog, proof: media.Page };

pub const Book = struct {
    catalog: media.Catalog,
    observations: []const Observation,
    observed: []const ?media.ObservedEffect,
    selected: []const ?SelectedObservedRecord,

    pub fn prepare(a: std.mem.Allocator, ref: Reference, provider: []const u8,
        namespace: [32]u8, selection: [32]u8) !Book
    {
        try validReference(ref);
        if (!std.mem.eql(u8, &namespace, &(try digest(ref.namespace_sha256))) or
            !std.mem.eql(u8, &selection, &(try digest(ref.module_selection_sha256)))) return invalid();
        const catalog_bytes = try a.dupe(u8, ref.catalog);
        const catalog = try media.Catalog.open(catalog_bytes, provider, namespace, selection);
        // No later caller buffer or provider-map mutation can substitute a
        // quota response, identity or source binding for this Book.
        const observations = try a.alloc(Observation, ref.observations.len);
        const observed = try a.alloc(?media.ObservedEffect, ref.observations.len);
        const selected = try a.alloc(?SelectedObservedRecord, ref.observations.len);
        for (observations, ref.observations, 0..) |*owned, row, i| {
            selected[i] = null;
            observed[i] = null;
            owned.* = row;
            inline for (.{ "title", "raw_sha256", "expanded_sha256", "response_sha256", "request_sha256", "response" }) |field|
                @field(owned, field) = try a.dupe(u8, @field(row, field));
            if (row.normal_effect_v2) |record| {
                owned.normal_effect_v2 = try a.dupe(u8, record);
                selected[i] = try selectedRecord(a, owned.normal_effect_v2.?, row, provider);
                const r = selected[i].?.occurrence;
                observed[i] = .{ .start = r.expanded_start, .operand = r.operand, .effect = r.effect };
            }
            if (row.normal_effect) |record| {
                owned.normal_effect = try a.dupe(u8, record);
                const issued = std.json.parseFromSliceLeaky(ObservedRecord, a, owned.normal_effect.?,
                    .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return invalid(),
                };
                if (!std.mem.eql(u8, issued.schema, "normal-it-observed-timed-occurrence.v1") or
                    issued.page_id != row.page_id or issued.revision_id != row.revision_id or
                    !std.mem.eql(u8, issued.title, row.title) or
                    !std.mem.eql(u8, issued.raw_sha256, row.raw_sha256) or
                    !std.mem.eql(u8, issued.expanded_sha256, row.expanded_sha256)) return invalid();
                // Parsed strings and the serialized proof both belong to a.
                observed[i] = .{ .start = issued.expanded_start, .operand = issued.operand, .effect = issued.effect };
            }
        }
        return .{ .catalog = catalog, .observations = observations, .observed = observed, .selected = selected };
    }

    pub fn forPage(self: *const Book, a: std.mem.Allocator, id: media.PageId,
        raw: []const u8, expanded: []const u8) !?Page
    {
        if (media.Page.fromLiteral(raw, expanded)) |proof| return .{ .catalog = &self.catalog, .proof = proof };
        for (self.observations, 0..) |row, i| {
            const same_title = std.mem.eql(u8, row.title, id.title);
            if (!same_title and row.page_id != id.page_id) continue;
            if (!same_title or row.page_id != id.page_id or row.revision_id != id.revision_id or
                !try bound(raw, row.raw_sha256) or !try bound(expanded, row.expanded_sha256)) return null;
            var proof = (try media.Page.fromNormal(a, id, expanded, .{
                .expected_sha256 = try digest(row.response_sha256), .response = row.response,
            })) orelse return null;
            if (self.selected[i]) |selected| {
                const r = selected.occurrence;
                if (r.raw_start > raw.len or selected.raw_operand.len > raw.len - r.raw_start or
                    !std.mem.eql(u8, raw[r.raw_start..][0..selected.raw_operand.len], selected.raw_operand) or
                    std.mem.count(u8, raw, selected.raw_operand) != 1 or
                    std.mem.count(u8, expanded, r.operand) != 1) return null;
                const begin = if (std.mem.lastIndexOfScalar(u8, raw[0..r.raw_start], '\n')) |n| n + 1 else 0;
                const prefix = raw[begin..r.raw_start];
                const end = r.raw_start + selected.raw_operand.len;
                const form_matches = if (selected.source_form == .bare)
                    prefix.len == 0 and bareAudioPrefixClosed(raw[0..begin])
                else std.mem.eql(u8, prefix, "*") or std.mem.eql(u8, prefix, "* ");
                if (!form_matches or (end != raw.len and raw[end] != '\n')) return null;
                if (selected.source_form == .bare) {
                    if (r.expanded_start > expanded.len or r.operand.len > expanded.len - r.expanded_start) return null;
                    const line_begin = if (std.mem.lastIndexOfScalar(u8, expanded[0..r.expanded_start], '\n')) |n| n + 1 else 0;
                    const line_end = r.expanded_start + r.operand.len;
                    if (!std.mem.eql(u8, expanded[line_begin..r.expanded_start], "Ascolta la pronuncia : ") or
                        (line_end != expanded.len and expanded[line_end] != '\n')) return null;
                }
            }
            if (self.observed[i]) |observed| {
                if (observed.start > expanded.len or observed.operand.len > expanded.len - observed.start or
                    !std.mem.eql(u8, expanded[observed.start..][0..observed.operand.len], observed.operand)) return null;
                proof.observed = observed;
            }
            return .{ .catalog = &self.catalog, .proof = proof };
        }
        return null;
    }
};
