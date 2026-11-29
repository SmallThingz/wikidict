//! Externally elected video occurrence, bound to the actual Writer operands.
//! The ordinary renderer consumes Bound only through the dedicated current
//! video-style issuer, tracked caption compiler and final Figure completion.
const std = @import("std");
const video = @import("blob_encoder").presentation_types.video_figure;
const bad = error.InvalidVideoObservation;
const mismatch = error.VideoSourceMismatch;
const Digest = [32]u8;
const max_bytes = 16 * 1024;
fn digest(s: []const u8) Digest { var d: Digest = undefined; std.crypto.hash.sha2.Sha256.hash(s, &d, .{}); return d; }
pub fn hash(s: []const u8) !Digest {
    if (s.len != 64) return bad;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return bad;
    var d: Digest = undefined; _ = std.fmt.hexToBytes(&d, s) catch return bad; return d;
}
pub const Page = struct { ordinal: u64, index_offset: u64, page_id: u64, revision_id: u64, title: []const u8 };
const Interval = struct {
    bytes: usize, sha256: []const u8, start: usize, end: usize,
    fn bind(self: Interval, source: []const u8, token: []const u8) ![]const u8 {
        if (self.bytes != source.len or self.start >= self.end or self.end > source.len or
            !std.meta.eql(try hash(self.sha256), digest(source))) return mismatch;
        const selected = source[self.start..self.end];
        if (!std.mem.eql(u8, selected, token) or std.mem.count(u8, source, token) != 1 or
            (self.start != 0 and source[self.start - 1] != '\n') or
            (self.end != source.len and source[self.end] != '\n')) return mismatch;
        return selected;
    }
};
const Evidence = struct {
    capture_archive_sha256: []const u8,
    worker_archive_sha256: []const u8,
    request_sha256: []const u8, receipt_sha256: []const u8, response_sha256: []const u8,
    html_sha256: []const u8, player_sha256: []const u8,
    supplied_expanded_sha256: []const u8,
    observation_kind: enum { supplied_expanded },
    historical_deployment_qualified: bool,
    asset_version_qualified: bool,
};
const Packet = struct {
    schema: []const u8, namespace_sha256: []const u8, page: Page,
    raw: Interval, expanded: Interval, token: []const u8, file_action: []const u8,
    caption_source: []const u8, control: video.Control, evidence: Evidence,
};
/// All three digests are external selection operands, not values taken from the
/// candidate Book/record being authenticated. A self-hashed replacement refuses.
pub const Selection = struct { packet: Digest, capture_archive: Digest, worker_archive: Digest };


pub const Observation = struct {
    parsed: std.json.Parsed(Packet),
    pub fn deinit(self: *Observation) void { self.parsed.deinit(); }
    pub fn parse(a: std.mem.Allocator, bytes: []const u8, selected: Selection) !Observation {
        if (bytes.len > max_bytes or !std.meta.eql(digest(bytes), selected.packet)) return bad;
        const parsed = try std.json.parseFromSlice(Packet, a, bytes, .{
            .allocate = .alloc_always, .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error",
        });
        errdefer parsed.deinit();
        const p = parsed.value;
        if (!std.mem.eql(u8, p.schema, "wikidict.selected-video-content.v1") or
            p.page.page_id == 0 or p.page.revision_id == 0 or p.page.title.len == 0 or
            !p.control.valid() or p.evidence.historical_deployment_qualified or p.evidence.asset_version_qualified or
            !std.meta.eql(try hash(p.evidence.capture_archive_sha256), selected.capture_archive) or
            !std.meta.eql(try hash(p.evidence.worker_archive_sha256), selected.worker_archive) or
            !std.mem.eql(u8, p.evidence.supplied_expanded_sha256, p.expanded.sha256)) return bad;
        _ = try hash(p.namespace_sha256); _ = try hash(p.raw.sha256); _ = try hash(p.expanded.sha256);
        inline for (.{"request_sha256", "receipt_sha256", "response_sha256", "html_sha256", "player_sha256"}) |field|
            _ = try hash(@field(p.evidence, field));
        const authored = try parseToken(p.token);
        if (!std.mem.eql(u8, authored.action, p.file_action) or !std.mem.eql(u8, authored.caption, p.caption_source) or
            authored.width != p.control.width_px or !std.meta.eql(authored.clip, p.control.requested) or
            !p.control.matchesFile(p.file_action[5..])) return bad;
        return .{ .parsed = parsed };
    }
    pub fn bind(self: *const Observation, page: Page, namespace: Digest, raw: []const u8,
        expanded: []const u8, completed: *bool, ordinary: bool) !?Bound
    {
        const p = self.parsed.value;
        if (page.ordinal != p.page.ordinal and page.page_id != p.page.page_id) return null;
        if (!ordinary or completed.* or page.ordinal != p.page.ordinal or page.index_offset != p.page.index_offset or
            page.page_id != p.page.page_id or page.revision_id != p.page.revision_id or
            !std.mem.eql(u8, page.title, p.page.title) or !std.meta.eql(namespace, try hash(p.namespace_sha256))) return mismatch;
        _ = try p.raw.bind(raw, p.token);
        const source = try p.expanded.bind(expanded, p.token);
        return .{ .source = source, .file_action = p.file_action,
            .control = p.control, .completed = completed };
    }


};
const Authored = struct { action: []const u8, caption: []const u8, width: u32, clip: video.Clip };
fn digits(s: []const u8) !u32 {
    if (s.len == 0) return bad;
    for (s) |c| if (!std.ascii.isDigit(c)) return bad;
    return std.fmt.parseInt(u32, s, 10) catch bad;
}
/// Initial finite grammar accepts integral/decimal seconds exactly to ms. Other
/// valid upstream spellings remain refused rather than rounded or reinterpreted.
fn milliseconds(s: []const u8) !u32 {
    var parts = std.mem.splitScalar(u8, s, '.');
    const seconds = try digits(parts.next().?);
    var fractional: u32 = 0;
    if (parts.next()) |fraction| {
        if (fraction.len == 0 or fraction.len > 3) return bad;
        fractional = try digits(fraction);
        var n = fraction.len; while (n < 3) : (n += 1) fractional *= 10;
    }
    if (parts.next() != null) return bad;
    const scaled = @mulWithOverflow(seconds, 1000); if (scaled[1] != 0) return bad;
    const value = @addWithOverflow(scaled[0], fractional); if (value[1] != 0) return bad;
    return value[0];
}
fn parseToken(token: []const u8) !Authored {
    if (token.len > 4096 or !std.mem.startsWith(u8, token, "[[File:") or !std.mem.endsWith(u8, token, "]]")) return bad;
    const body = token[2 .. token.len - 2];
    if (std.mem.indexOfAny(u8, body, "[]{}<>\x00\r\n\t") != null) return bad;
    var parts = std.mem.splitScalar(u8, body, '|');
    const action = parts.next() orelse return bad;
    if (action.len <= 5 or !std.mem.endsWith(u8, action, ".webm")) return bad;
    if (!std.mem.eql(u8, parts.next() orelse return bad, "thumb")) return bad;
    const width = parts.next() orelse return bad;
    if (!std.mem.endsWith(u8, width, "px")) return bad;
    const start = parts.next() orelse return bad; const end = parts.next() orelse return bad;
    if (!std.mem.startsWith(u8, start, "start=") or !std.mem.startsWith(u8, end, "end=")) return bad;
    const caption = parts.next() orelse return bad;
    if (caption.len == 0 or parts.next() != null) return bad;
    const clip: video.Clip = .{ .start_ms = try milliseconds(start[6..]), .end_ms = try milliseconds(end[4..]) };
    const pixels = try digits(width[0 .. width.len - 2]);
    if (pixels == 0 or pixels > 65535 or !clip.valid()) return bad;
    return .{ .action = action, .caption = caption, .width = pixels, .clip = clip };
}

test "video source options retain requested range caption and independent File action" {
    const source = "[[File:C dalam BISINDO.webm|thumb|250px|start=1|end=4|Bisindo huruf \"C\" ]]";
    const value = try parseToken(source);
    try std.testing.expectEqualStrings("File:C dalam BISINDO.webm", value.action);
    try std.testing.expectEqualStrings("Bisindo huruf \"C\" ", value.caption);
    try std.testing.expectEqual(@as(u32, 250), value.width);
    try std.testing.expectEqual(@as(u32, 1000), value.clip.start_ms);
    try std.testing.expectEqual(@as(u32, 4000), value.clip.end_ms);
    for ([_][]const u8{"", "-1", "NaN", "1e3", "1.0001", "1:02", "4294967295", "1..2"}) |bad_time|
        try std.testing.expectError(bad, milliseconds(bad_time));
    try std.testing.expectEqual(@as(u32, 1817), try milliseconds("1.817"));
}

/// Issued once from the external selected packet and the current Writer job.
/// Fragment projections may copy only its byte-identical token; all renderer
/// context and current Figure-style checks run again at actual emission.
pub const Bound = struct {
    source: []const u8,
    file_action: []const u8,
    control: video.Control,
    completed: *bool,

    pub fn offsetIn(self: Bound, source: []const u8) ?usize {
        const offset = std.math.sub(usize, @intFromPtr(self.source.ptr), @intFromPtr(source.ptr)) catch return null;
        if (self.source.len == 0 or offset > source.len or self.source.len > source.len - offset) return null;
        return offset;
    }
    pub fn captionIn(self: Bound, token: []const u8) ![]const u8 {
        if (!std.mem.eql(u8, token, self.source)) return mismatch;
        const authored = try parseToken(token);
        if (!std.mem.eql(u8, authored.action, self.file_action) or !self.control.matchesFile(authored.action[5..]) or
            authored.width != self.control.width_px or !std.meta.eql(authored.clip, self.control.requested)) return mismatch;
        return authored.caption;
    }
};
