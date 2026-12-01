//! Source-selected InputBox create form. This build-only evidence never enters
//! the record: readers receive the existing typed GET/editor-navigation control.
const std = @import("std");
const types = @import("blob_encoder").presentation_types;
const missing = @import("missing_dependency");
const Namespace = @import("namespace_registry").Registry;

pub const title = "መበገሲ ገጽ";
pub const token = "<inputbox>type=create</inputbox>";
const counter = "{{NUMBEROFARTICLES}}";
pub const control: types.InputBoxCreate = .{
    .action_url = "https://ti.wiktionary.org/w/index.php",
    .button_label = "ገጽ ፍጠር",
    .size_chars = 50,
    .title_label = null,
    .placeholder = "",
    .background = null,
    .required = true,
    .direction = "ltr",
};

// Reviewed current re-render of this frozen article, not a claim about the
// deployment at the dump date. See testdata/ti-inputbox-create/source-custody.json for the
// original HTTP/source operands and independent historic Web fixture identity.
// InputBox::getCreateForm + getEditActionArgs prove GET action=edit; the core
// Script and API message prove the URL/label. No edit/save permission is inferred.
pub const authority = .{
    .core = "254d63631a948d3b0cdc0cb4646fe1e886703410",
    .extension = "9b088c52a224add90c86f60d37130e2c9f27c97a",
    .html_sha256 = "e049f2498bd535c11a21fafb4edd68380258fb608b0991e29151ed91bcf02f8a",
    .message_sha256 = "e1c103ee78b2cd85e8c7c1cdbe8d1dd2ad14fc3c91ee694fe9f798f28cd79b1b",
    .article_sha256 = "f40916f5bcbe4ef0dcebbad10777a8a6337976e0c87c9b94b80caedf1687fb1c",
    .namespace_sha256 = "6c11b2e1915001bdec98888f5cc135033994c5aad74090ed76abe61de1025d29",
};

fn hashMatches(bytes: []const u8, hex: []const u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), hex);
}

fn edition(ns: ?*const Namespace, page_title: []const u8) bool {
    const value = ns orelse return false;
    return std.mem.eql(u8, value.wiki, "tiwiktionary") and
        std.mem.eql(u8, value.content_language, "ti") and
        std.mem.eql(u8, value.dump_date, "20261001") and
        std.mem.eql(u8, &std.fmt.bytesToHex(value.source_sha256, .lower), authority.namespace_sha256) and
        std.mem.eql(u8, page_title, title) and types.validInputBoxCreate(control);
}

// Do not blanket-taint a clean control because the statistics expansion has a
// separate missing occurrence. Malformed/unknown coordinates still refuse.
pub fn cleanRange(source: missing.Text, start: usize, end: usize) bool {
    if (source.unknown or source.lost_missing_range or start >= end or end > source.bytes.len) return false;
    if (source.generated_source) |root| if (root.ptr != source.bytes.ptr or root.len != source.bytes.len) return false;
    var previous: usize = 0;
    for (source.ranges) |range| {
        if (range.start < previous or range.start >= range.end or range.end > source.bytes.len or
            range.occurrence == 0 or (range.start < end and range.end > start)) return false;
        previous = range.end;
    }
    previous = 0;
    for (source.literal_curly_ranges) |range| {
        if (range.start < previous or range.start >= range.end or range.end > source.bytes.len or
            (range.start < end and range.end > start)) return false;
        previous = range.end;
    }
    missing.generated_link.validateRanges(source.bytes, source.generated_source, source.generated_links) catch return false;
    for (source.generated_links) |range| if (range.start < end and range.end > start) return false;
    return true;
}

pub const Bound = struct {
    root: missing.Text,
    start: usize,

    pub fn source(self: Bound) []const u8 { return self.root.bytes[self.start..][0..token.len]; }

    // The caller supplies a complete ordinary preparation/copy projection.
    // Merely finding equal text in another fragment cannot call current().
    pub fn projected(self: Bound, prepared: missing.Text, start: usize) ?Bound {
        if (self.start > self.root.bytes.len or token.len > self.root.bytes.len - self.start or
            start > prepared.bytes.len or token.len > prepared.bytes.len - start or
            !cleanRange(self.root, self.start, self.start + token.len) or
            !cleanRange(prepared, start, start + token.len) or
            !std.mem.eql(u8, self.source(), token) or
            !std.mem.eql(u8, prepared.bytes[start..][0..token.len], token)) return null;
        return .{ .root = prepared, .start = start };
    }

    pub fn current(self: Bound, ns: ?*const Namespace, page_title: []const u8,
        occurrence: []const u8) ?types.InputBoxCreate
    {
        if (!edition(ns, page_title) or self.start > self.root.bytes.len or token.len > self.root.bytes.len - self.start or
            !cleanRange(self.root, self.start, self.start + token.len)) return null;
        const owned = self.source();
        if (occurrence.ptr != owned.ptr or occurrence.len != owned.len or
            !std.mem.eql(u8, occurrence, token)) return null;
        return control;
    }
};

pub fn bind(ns: ?*const Namespace, page_title: []const u8, original: ?[]const u8,
    expanded: missing.Text) ?Bound
{
    if (@import("builtin").is_test) if (Qualification.withheld) return null;
    if (!edition(ns, page_title)) return null;
    const raw = original orelse return null;
    if (raw.len != 11291 or !hashMatches(raw, authority.article_sha256)) return null;
    const raw_start = std.mem.indexOf(u8, raw, token) orelse return null;
    if (std.mem.count(u8, raw, token) != 1 or std.mem.count(u8, raw, counter) != 1) return null;
    const counter_start = std.mem.indexOf(u8, raw, counter) orelse return null;
    const tail_start = counter_start + counter.len;
    if (tail_start > raw_start) return null;
    // This article has one earlier template. Preserve its actual Worker result
    // and metadata; accept only the complete unchanged suffix containing the
    // form and all 40 table rows. No expansion is manufactured here.
    // The indexed Worker escapes the template namespace with a leading colon
    // and removes three trailing HTML comments. Its complete frozen output and
    // missing-counter range bind the one physical form in this representation.
    if (expanded.bytes.len == 11185 and hashMatches(expanded.bytes,
        "3ebdc40eef82545b1304cca9f5232182d9a9625cb9a8f4cf793eeb17b44e17ab"))
    {
        const label = "[[:ሞደል:NUMBEROFARTICLES]]";
        if (expanded.ranges.len != 1) return null;
        const occurrence = expanded.ranges[0];
        if (occurrence.start != counter_start or occurrence.end != counter_start + label.len or
            occurrence.occurrence != 1) return null;
        const start = raw_start - counter.len + label.len;
        if (!std.mem.eql(u8, expanded.bytes[start..][0..token.len], token) or
            !cleanRange(expanded, start, start + token.len)) return null;
        return .{ .root = expanded, .start = start };
    }
    const tail = raw[tail_start..];
    if (expanded.bytes.len < counter_start + tail.len or
        !std.mem.startsWith(u8, expanded.bytes, raw[0..counter_start]) or
        !std.mem.endsWith(u8, expanded.bytes, tail) or
        std.mem.count(u8, expanded.bytes, token) != 1) return null;
    const counter_result = expanded.bytes[counter_start .. expanded.bytes.len - tail.len];
    // Unknown expansion cannot open a scope around the later form. Preserve
    // the independently missing statistic or a plain formatted count; never
    // manufacture that expansion or erase its missing-dependency metadata.
    if (!std.mem.eql(u8, counter_result, counter) and
        !std.mem.eql(u8, counter_result, "[[ሞደል:NUMBEROFARTICLES]]"))
    {
        if (counter_result.len == 0) return null;
        for (counter_result, 0..) |byte, at| {
            if (std.ascii.isDigit(byte)) continue;
            if (byte != ',' or at == 0 or at + 1 == counter_result.len or
                !std.ascii.isDigit(counter_result[at - 1]) or !std.ascii.isDigit(counter_result[at + 1])) return null;
        }
    }
    const start = expanded.bytes.len - tail.len + raw_start - tail_start;
    if (!cleanRange(expanded, start, start + token.len)) return null;
    return .{ .root = expanded, .start = start };
}

// Candidate-only withholding for the ordinary PreparedPage conservation test.
// It does not change templates, other extension dispatch or language evidence.
pub const Qualification = if (@import("builtin").is_test) struct {
    pub threadlocal var withheld: bool = false;
} else struct {};
