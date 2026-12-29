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

fn tigrinyaEdition(ns: ?*const Namespace, page_title: []const u8) bool {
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

const Page = enum {
    tigrinya,
    divehi_old,
    divehi_future,

    fn literal(page: Page) []const u8 {
        return if (page == .tigrinya) token else divehi_token;
    }

    fn value(page: Page) types.InputBoxCreate {
        return if (page == .tigrinya) control else divehi_control;
    }

    fn matches(page: Page, ns: ?*const Namespace, page_title: []const u8) bool {
        if (page == .tigrinya) return tigrinyaEdition(ns, page_title);
        const registry = ns orelse return false;
        const expected = if (page == .divehi_old) "Old Main Page" else "Future Main Page";
        return std.mem.eql(u8, page_title, expected) and
            std.mem.eql(u8, registry.wiki, "dvwiktionary") and
            std.mem.eql(u8, registry.content_language, "dv") and
            std.mem.eql(u8, registry.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(registry.source_sha256, .lower), divehi_namespace) and
            types.validInputBoxCreate(divehi_control);
    }
};

const divehi_namespace = "205dc3bcccdc8cb2a040af07ecc995bd809161555c70efe72c00caf855b62d3a";
const divehi_token = "<inputbox>\nbgcolor=#F0F0FF\ntype=create\n</inputbox>";
const divehi_control: types.InputBoxCreate = .{
    .action_url = "https://dv.wiktionary.org/w/index.php",
    .button_label = "މަޒުމޫނެއް ފައްޓަވާ",
    .size_chars = 50,
    .placeholder = "",
    .background = "#F0F0FF",
    .required = true,
    .direction = "rtl",
};

// The complete literal region between adjacent template calls survives in each
// indexed Worker reply. The old page encloses its form in a table cell. The
// future page expands NUMBEROFARTICLES before the paragraph containing its form.
const DivehiWitness = struct {
    raw_hash: []const u8,
    expanded_hash: []const u8,
    source_start: usize,
    output_start: usize,
    length: usize,
    start: usize,
};

const divehi_old: DivehiWitness = .{
    .raw_hash = "bfbcb17254bc78ad7130de82c2135a1f33bc97fde18b2a1331077ee142b6d8dc",
    .expanded_hash = "06136a95545df724331ce7f8b632442053416c6031c125485cf24d79fd489100",
    .source_start = 573,
    .output_start = 4533,
    .length = 241,
    .start = 4700,
};

const divehi_future: DivehiWitness = .{
    .raw_hash = "c4c26038119e91ba0d996591086b57e7475541c38b7e6fb01dbe0d72c9ffcde8",
    .expanded_hash = "1a83b3d2b474cf08dcc6dc72e37301461c49602dd647a066a67a19c55475adbb",
    .source_start = 1176,
    .output_start = 1159,
    .length = 470,
    .start = 1429,
};

pub const Bound = struct {
    page: Page = .tigrinya,
    root: missing.Text,
    start: usize,

    pub fn source(self: Bound) []const u8 { return self.root.bytes[self.start..][0..self.page.literal().len]; }

    // The caller supplies a complete ordinary preparation/copy projection.
    // Merely finding equal text in another fragment cannot call current().
    pub fn projected(self: Bound, prepared: missing.Text, start: usize) ?Bound {
        const expected = self.page.literal();
        if (self.start > self.root.bytes.len or expected.len > self.root.bytes.len - self.start or
            start > prepared.bytes.len or expected.len > prepared.bytes.len - start or
            !cleanRange(self.root, self.start, self.start + expected.len) or
            !cleanRange(prepared, start, start + expected.len) or
            !std.mem.eql(u8, self.source(), expected) or
            !std.mem.eql(u8, prepared.bytes[start..][0..expected.len], expected)) return null;
        return .{ .page = self.page, .root = prepared, .start = start };
    }

    pub fn current(self: Bound, ns: ?*const Namespace, page_title: []const u8,
        occurrence: []const u8) ?types.InputBoxCreate
    {
        const expected = self.page.literal();
        if (!self.page.matches(ns, page_title) or self.start > self.root.bytes.len or expected.len > self.root.bytes.len - self.start or
            !cleanRange(self.root, self.start, self.start + expected.len)) return null;
        const owned = self.source();
        if (occurrence.ptr != owned.ptr or occurrence.len != owned.len or
            !std.mem.eql(u8, occurrence, expected)) return null;
        return self.page.value();
    }
};

pub fn bind(ns: ?*const Namespace, page_title: []const u8, original: ?[]const u8,
    expanded: missing.Text) ?Bound
{
    if (@import("builtin").is_test) if (Qualification.withheld) return null;
    if (!tigrinyaEdition(ns, page_title)) {
        const page: Page = if (std.mem.eql(u8, page_title, "Old Main Page")) .divehi_old else .divehi_future;
        if (!page.matches(ns, page_title)) return null;
        const raw = original orelse return null;
        const witness = if (page == .divehi_old) divehi_old else divehi_future;
        if (!hashMatches(raw, witness.raw_hash) or !hashMatches(expanded.bytes, witness.expanded_hash) or
            !cleanRange(expanded, witness.start, witness.start + divehi_token.len)) return null;
        const authored_region = raw[witness.source_start..][0..witness.length];
        const copied_region = expanded.bytes[witness.output_start..][0..witness.length];
        if (!std.mem.eql(u8, authored_region, copied_region)) return null;
        const result: Bound = .{ .page = page, .root = expanded, .start = witness.start };
        if (!std.mem.eql(u8, result.source(), divehi_token)) return null;
        return result;
    }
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

test {
    _ = @import("source_inputbox_create_test.zig");
}
