const std = @import("std");
const bzip2_blocks = @import("bzip2_blocks.zig");
pub const SourceTransport = @import("source_transport.zig");

const BZ_OK: c_int = 0;
const BZ_STREAM_END: c_int = 4;
const BZ_MEM_ERROR: c_int = -3;
const max_member_uncompressed_bytes: usize = 128 * 1024 * 1024;
const member_input_buffer_bytes = 64 * 1024;

extern fn BZ2_bzopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn BZ2_bzread(file: ?*anyopaque, buf: [*]u8, len: c_int) c_int;
extern fn BZ2_bzclose(file: ?*anyopaque) void;
// Keep the native bz_stream layout without requiring C headers at build time.
const BzStream = extern struct {
    next_in: ?[*]u8 = null,
    avail_in: c_uint = 0,
    total_in_lo32: c_uint = 0,
    total_in_hi32: c_uint = 0,
    next_out: ?[*]u8 = null,
    avail_out: c_uint = 0,
    total_out_lo32: c_uint = 0,
    total_out_hi32: c_uint = 0,
    state: ?*anyopaque = null,
    bzalloc: ?*const fn (?*anyopaque, c_int, c_int) callconv(.c) ?*anyopaque = null,
    bzfree: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    @"opaque": ?*anyopaque = null,
};

extern fn BZ2_bzDecompressInit(stream: *BzStream, verbosity: c_int, small: c_int) c_int;
extern fn BZ2_bzDecompress(stream: *BzStream) c_int;
extern fn BZ2_bzDecompressEnd(stream: *BzStream) c_int;

pub const TemplateSource = @import("template_source.zig").TemplateSource;
pub const TemplateSourceWriter = @import("template_source.zig").Writer;

// Shared fixture visibility stays inside this package; production has no test
// data declarations or embedded fixture input.
pub const OriginalBzipTestData = if (@import("builtin").is_test) struct {
    pub const part_a = @embedFile("testdata/original-bzip2/part-a.bz2");
    pub const part_b = @embedFile("testdata/original-bzip2/part-b.bz2");
    pub const directory = @embedFile("testdata/original-bzip2/blocks.json");
} else struct {};

pub const page_index_v2_header = "# dict-page-index-v2\tmultistream-bz2";
pub const page_index_v3_header = "# dict-page-index-v3\tmultistream-zstd";
pub const stream_index_header = "# dict-dump-streams-v1";

pub const page_title_index_filename = "page-title-index.bin";
const page_title_index_magic = "DPTIDX01";
const page_title_index_header_len: usize = 64;
const page_title_index_entry_len: usize = 16;
const page_row_ref_ordinal_bits = 26;
const page_row_ref_ordinal_mask: u64 = (@as(u64, 1) << page_row_ref_ordinal_bits) - 1;

pub fn packPageRowRef(line_offset: usize, ordinal: usize) !u64 {
    if (ordinal > page_row_ref_ordinal_mask) return error.TooManyCorpusPages;
    const offset: u64 = @intCast(line_offset);
    if (offset > (std.math.maxInt(u64) >> page_row_ref_ordinal_bits)) return error.PageIndexTooLarge;
    return (offset << page_row_ref_ordinal_bits) | @as(u64, @intCast(ordinal));
}

pub fn pageRowRefOffset(value: u64) usize {
    return @intCast(value >> page_row_ref_ordinal_bits);
}

pub fn pageRowRefOrdinal(value: u64) usize {
    return @intCast(value & page_row_ref_ordinal_mask);
}

pub fn relevantNamespace(ns: u32) bool {
    return ns == 0 or ns == 106 or ns == 110 or ns == 114 or ns == 116 or ns == 118;
}

pub const PageView = struct {
    raw: []const u8,
    title_raw: ?[]const u8,
    ns_raw: ?[]const u8,
    redirect_raw: ?[]const u8,
    page_id_raw: ?[]const u8,
    revision_id_raw: ?[]const u8,
    revision_timestamp_raw: ?[]const u8,
    revision_user_raw: ?[]const u8,
    model_raw: ?[]const u8,
    format_raw: ?[]const u8,
    text_raw: ?[]const u8,
    revision_size: ?u64 = null,
};

const Element = struct {
    content: []const u8,
    open_start: usize,
    open_end: usize,
    close_start: usize,
    self_closing: bool,
};

fn findOpen(hay: []const u8, comptime name: []const u8, start: usize) ?struct { start: usize, end: usize, self_closing: bool } {
    const prefix = "<" ++ name;
    var at = start;
    while (std.mem.indexOfPos(u8, hay, at, prefix)) |open| {
        const after = open + prefix.len;
        if (after >= hay.len) return null;
        const next = hay[after];
        if (next != '>' and next != '/' and !std.ascii.isWhitespace(next)) {
            at = after;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, hay, after, '>') orelse return null;
        var tail = end;
        while (tail > after and std.ascii.isWhitespace(hay[tail - 1])) tail -= 1;
        return .{ .start = open, .end = end + 1, .self_closing = tail > after and hay[tail - 1] == '/' };
    }
    return null;
}

fn element(hay: []const u8, comptime name: []const u8, start: usize) ?Element {
    const open = findOpen(hay, name, start) orelse return null;
    if (open.self_closing) return .{
        .content = "",
        .open_start = open.start,
        .open_end = open.end,
        .close_start = open.end,
        .self_closing = true,
    };
    const close_tag = "</" ++ name ++ ">";
    const close = std.mem.indexOfPos(u8, hay, open.end, close_tag) orelse return null;
    return .{
        .content = hay[open.end..close],
        .open_start = open.start,
        .open_end = open.end,
        .close_start = close,
        .self_closing = false,
    };
}

fn attributeRaw(open_tag: []const u8, comptime name: []const u8) ?[]const u8 {
    var pos: usize = 1;
    while (pos < open_tag.len and open_tag[pos] != '>' and !std.ascii.isWhitespace(open_tag[pos])) pos += 1;
    while (pos < open_tag.len) {
        while (pos < open_tag.len and std.ascii.isWhitespace(open_tag[pos])) pos += 1;
        if (pos >= open_tag.len or open_tag[pos] == '>' or open_tag[pos] == '/') return null;
        const key_start = pos;
        while (pos < open_tag.len and open_tag[pos] != '=' and !std.ascii.isWhitespace(open_tag[pos]) and open_tag[pos] != '>') pos += 1;
        const key = open_tag[key_start..pos];
        while (pos < open_tag.len and std.ascii.isWhitespace(open_tag[pos])) pos += 1;
        if (pos >= open_tag.len or open_tag[pos] != '=') {
            while (pos < open_tag.len and !std.ascii.isWhitespace(open_tag[pos]) and open_tag[pos] != '>') pos += 1;
            continue;
        }
        pos += 1;
        while (pos < open_tag.len and std.ascii.isWhitespace(open_tag[pos])) pos += 1;
        if (pos >= open_tag.len or (open_tag[pos] != '"' and open_tag[pos] != '\'')) return null;
        const quote = open_tag[pos];
        pos += 1;
        const value_start = pos;
        while (pos < open_tag.len and open_tag[pos] != quote) pos += 1;
        if (pos >= open_tag.len) return null;
        const value = open_tag[value_start..pos];
        pos += 1;
        if (std.mem.eql(u8, key, name)) return value;
    }
    return null;
}

// Export 0.11 secondary slots have their own model/format/text inside
// <content>. Skip those siblings; an absent main field must stay absent.
// In the ordinary single-slot case scan only the prefix before the candidate,
// not its (possibly very large) wikitext body.
fn mainSlotElement(rev: []const u8, comptime name: []const u8, start: usize) !?Element {
    var pos = start;
    while (element(rev, name, pos)) |field| {
        const side = findOpen(rev[0..field.open_start], "content", pos) orelse return field;
        if (side.self_closing) {
            pos = side.end;
        } else {
            const close = std.mem.indexOfPos(u8, rev, side.end, "</content>") orelse return error.InvalidPageXml;
            pos = close + "</content>".len;
        }
    }
    return null;
}

pub fn parsePage(raw: []const u8) !PageView {
    if (!std.mem.startsWith(u8, raw, "<page>")) return error.InvalidPageXml;
    const revision = element(raw, "revision", 0) orelse return error.InvalidPageXml;
    const before_revision = raw[0..revision.open_start];
    const title = element(before_revision, "title", 0) orelse return error.InvalidPageXml;
    const ns = element(before_revision, "ns", title.close_start) orelse return error.InvalidPageXml;
    const page_id = element(before_revision, "id", ns.close_start) orelse return error.InvalidPageXml;
    const redirect_open = findOpen(before_revision, "redirect", page_id.close_start);
    const redirect_raw = if (redirect_open) |open|
        attributeRaw(before_revision[open.start..open.end], "title")
    else
        null;

    const rev = revision.content;
    const revision_id = element(rev, "id", 0) orelse return error.InvalidPageXml;
    const timestamp = element(rev, "timestamp", revision_id.close_start) orelse return error.InvalidPageXml;
    const contributor = element(rev, "contributor", timestamp.close_start);
    const revision_user_raw = if (contributor) |contrib| blk: {
        if (element(contrib.content, "username", 0)) |username| break :blk username.content;
        if (element(contrib.content, "ip", 0)) |ip| break :blk ip.content;
        break :blk "";
    } else "";
    const model = (try mainSlotElement(rev, "model", timestamp.close_start)) orelse return error.InvalidPageXml;
    const format = try mainSlotElement(rev, "format", model.close_start);
    const text = try mainSlotElement(rev, "text", if (format) |value| value.close_start else model.close_start);
    const source: ?[]const u8 = if (text) |value| blk: {
        const tag = rev[value.open_start..value.open_end];
        // The index uses null for unavailable and "" for a real empty page.
        if (attributeRaw(tag, "deleted") != null or attributeRaw(tag, "location") != null) break :blk null;
        break :blk value.content;
    } else null;

    return .{
        .raw = raw,
        .title_raw = title.content,
        .ns_raw = ns.content,
        .redirect_raw = redirect_raw,
        .page_id_raw = page_id.content,
        .revision_id_raw = revision_id.content,
        .revision_timestamp_raw = timestamp.content,
        .revision_user_raw = revision_user_raw,
        .model_raw = model.content,
        .format_raw = if (format) |value| value.content else null,
        .text_raw = source,
    };
}

// This authority applies only to complete standard wikitext in export 0.11.
// The exporter includes every extra slot in this schema, and the standard
// wikitext handler exports the same bytes whose nominal size it reports.
// Other models, old schemas, suppression and lenient stubs remain unknown.
pub const revision_size_proof = "mw-export-0.11-single-main-wikitext-v1";
pub const SizeExportSchema = enum { unknown, v011 };

fn uniqueAttributeRaw(tag: []const u8, wanted: []const u8) !?[]const u8 {
    var pos: usize = 1;
    while (pos < tag.len and tag[pos] != '>' and !std.ascii.isWhitespace(tag[pos])) pos += 1;
    var result: ?[]const u8 = null;
    while (pos < tag.len) {
        while (pos < tag.len and std.ascii.isWhitespace(tag[pos])) pos += 1;
        if (pos == tag.len or tag[pos] == '>' or tag[pos] == '/') break;
        const begin = pos;
        while (pos < tag.len and tag[pos] != '=' and !std.ascii.isWhitespace(tag[pos])) pos += 1;
        const key = tag[begin..pos];
        while (pos < tag.len and std.ascii.isWhitespace(tag[pos])) pos += 1;
        if (key.len == 0 or pos == tag.len or tag[pos] != '=') return error.InvalidPageSizeMetadata;
        pos += 1;
        while (pos < tag.len and std.ascii.isWhitespace(tag[pos])) pos += 1;
        if (pos == tag.len or (tag[pos] != '\'' and tag[pos] != '"')) return error.InvalidPageSizeMetadata;
        const quote = tag[pos]; pos += 1;
        const start = pos;
        while (pos < tag.len and tag[pos] != quote) pos += 1;
        if (pos == tag.len) return error.InvalidPageSizeMetadata;
        if (std.mem.eql(u8, key, wanted)) {
            if (result != null) return error.InvalidPageSizeMetadata;
            result = tag[start..pos];
        }
        pos += 1;
    }
    return result;
}

fn canonicalSize(raw: []const u8) !u64 {
    if (raw.len == 0 or (raw.len > 1 and raw[0] == '0')) return error.InvalidPageSizeMetadata;
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidPageSizeMetadata;
    return std.fmt.parseInt(u64, raw, 10) catch error.InvalidPageSizeMetadata;
}

fn sizeSchemaAfter(initial: SizeExportSchema, prefix: []const u8) SizeExportSchema {
    var schema = initial;
    var at: usize = 0;
    while (at < prefix.len) {
        const opened = findOpen(prefix, "mediawiki", at);
        const closed = std.mem.indexOfPos(u8, prefix, at, "</mediawiki>");
        if (closed != null and (opened == null or closed.? < opened.?.start)) {
            schema = .unknown;
            at = closed.? + "</mediawiki>".len;
        } else if (opened) |root| {
            const tag = prefix[root.start..root.end];
            const version = (uniqueAttributeRaw(tag, "version") catch null) orelse "";
            const namespace = (uniqueAttributeRaw(tag, "xmlns") catch null) orelse "";
            schema = if (!root.self_closing and std.mem.eql(u8, version, "0.11") and
                std.mem.eql(u8, namespace, "http://www.mediawiki.org/xml/export-0.11/")) .v011 else .unknown;
            at = root.end;
        } else break;
    }
    return schema;
}

// Count the bytes delivered by one XML unescape, not a recursive HTML
// unescape. Literal runs (including CR and LF) are retained by the Writer.
// No second copy of the page is needed, even for long numeric references.
pub fn xmlTextByteCount(stored: []const u8) !usize {
    return scanXmlText(stored, null);
}

// Specialize the normal count-only path so that hashing is only performed
// on the rare inconsistent-length path, without allocating a decoded copy.
fn scanXmlText(stored: []const u8, hash: anytype) !usize {
    var length = stored.len;
    var rest = stored;
    while (std.mem.indexOfAny(u8, rest, "&<")) |i| {
        if (rest[i] == '<') return error.InvalidPageSizeMetadata;
        const tail = rest[i + 1 ..];
        const semi = std.mem.indexOfScalar(u8, tail, ';') orelse return error.InvalidPageSizeMetadata;
        const ref = tail[0..semi];
        if (@TypeOf(hash) != @TypeOf(null)) hash.update(rest[0..i]);
        const cp: u21 = if (std.mem.startsWith(u8, ref, "#")) numeric: {
            const hex = std.mem.startsWith(u8, ref, "#x");
            const start: usize = if (hex) 2 else 1;
            const digits = ref[start..];
            if (digits.len == 0) return error.InvalidPageSizeMetadata;
            for (digits) |c| {
                if (!(if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return error.InvalidPageSizeMetadata;
            }
            const value = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return error.InvalidPageSizeMetadata;
            if (value < 0x20 and value != 9 and value != 10 and value != 13) return error.InvalidPageSizeMetadata;
            if ((value >= 0xd800 and value <= 0xdfff) or value == 0xfffe or value == 0xffff or value > 0x10ffff)
                return error.InvalidPageSizeMetadata;
            break :numeric value;
        } else if (std.mem.eql(u8, ref, "amp"))
            '&'
        else if (std.mem.eql(u8, ref, "lt"))
            '<'
        else if (std.mem.eql(u8, ref, "gt"))
            '>'
        else if (std.mem.eql(u8, ref, "quot"))
            '"'
        else if (std.mem.eql(u8, ref, "apos"))
            '\''
        else
            return error.InvalidPageSizeMetadata;
        const width: usize = if (@TypeOf(hash) == @TypeOf(null))
            std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidPageSizeMetadata
        else hashed: {
            var bytes: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &bytes) catch return error.InvalidPageSizeMetadata;
            hash.update(bytes[0..n]);
            break :hashed n;
        };
        length -= (semi + 2) - width;
        rest = tail[semi + 1 ..];
    }
    if (@TypeOf(hash) != @TypeOf(null)) hash.update(rest);
    return length;
}

// Some exports (gn revision 2792) preserve the CRLF revision's size and
// hashes but deliver literal LF. Reconstruct only for the hash comparison.
// Character references are XML data, not literal line boundaries.
fn matchesCrlfRevision(user_talk: bool, stored: []const u8, extra: u64, expected: u160) !bool {
    if (std.mem.indexOfScalar(u8, stored, '\r') != null) return false;
    const count = std.mem.countScalar(u8, stored, '\n');
    // Appending a user-talk section can join two CRLF submissions with
    // two literal LFs (de revision 66259). Require a unique section break.
    if (user_talk and count >= 2 and count - 2 == extra) {
        const marker = "\n\n==";
        const at = std.mem.indexOf(u8, stored, marker) orelse return false;
        const section = stored[at + 2 ..];
        if (std.mem.indexOf(u8, section, marker) != null) return false;
        const heading = std.mem.sliceTo(section, '\n');
        if (heading.len < 5 or !std.mem.endsWith(u8, heading, "==")) return false;
        var mixed = std.crypto.hash.Sha1.init(.{});
        for ([_][]const u8{ stored[0..at], section }, 0..) |part, i| {
            if (i != 0) mixed.update("\n\n");
            var rows = std.mem.splitScalar(u8, part, '\n');
            _ = try scanXmlText(rows.first(), &mixed);
            while (rows.next()) |row| {
                mixed.update("\r\n");
                _ = try scanXmlText(row, &mixed);
            }
        }
        const digest = mixed.finalResult();
        return std.mem.readInt(u160, &digest, .big) == expected;
    }
    var lines = std.mem.splitScalar(u8, stored, '\n');
    const first = lines.first();
    // User-talk sections can have a server-generated LF after the heading
    // and CRLF in the submitted body. Verify the exact mixed digest.
    if (count != extra and !(user_talk and count > 0 and count - 1 == extra and
        std.mem.startsWith(u8, first, "==") and std.mem.endsWith(u8, first, "=="))) return false;
    var hash = std.crypto.hash.Sha1.init(.{});
    _ = try scanXmlText(first, &hash);
    if (count != extra) {
        hash.update("\n");
        _ = try scanXmlText(lines.next() orelse return false, &hash);
    }
    while (lines.next()) |line| {
        hash.update("\r\n");
        _ = try scanXmlText(line, &hash);
    }
    const actual = hash.finalResult();
    return std.mem.readInt(u160, &actual, .big) == expected;
}

// The Malayalam export can contain atomic chillu letters (U+0D7A..0D7F)
// where a revision used consonant + virama + ZWJ. Each adds six UTF-8
// bytes to the historical spelling. Mixed revisions (e.g. 439596) retain
// atomic letters on either side of one converted run. Hash only that
// spelling for comparison, leaving all XML and exported text untouched.
fn matchesChilluRevision(stored: []const u8, extra: u64, expected: u160) !bool {
    if (extra == 0 or extra % 6 != 0 or extra / 6 > 128) return false;
    const width: usize = @intCast(extra / 6);
    const bases = [_][]const u8{ "ണ", "ന", "ര", "ല", "ള", "ക" };
    var positions: [128]usize = undefined;
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, stored, pos, "\xe0\xb5")) |at| {
        pos = at + 2;
        if (pos == stored.len or stored[pos] < 0xba or stored[pos] > 0xbf) continue;
        if (count == positions.len) return false;
        positions[count] = at;
        count += 1;
    }
    if (count < width) return false;
    // Bound total XML rescanning even on hostile, inconsistent metadata.
    const candidates = count - width + 1;
    if (stored.len > (4 * 1024 * 1024) / candidates) return false;
    for (0..candidates) |first| {
        var hash = std.crypto.hash.Sha1.init(.{});
        var start: usize = 0;
        for (positions[first..][0..width]) |at| {
            _ = try scanXmlText(stored[start..at], &hash);
            hash.update(bases[stored[at + 2] - 0xba]);
            hash.update("\u{0d4d}\u{200d}");
            start = at + 3;
        }
        _ = try scanXmlText(stored[start..], &hash);
        const actual = hash.finalResult();
        if (std.mem.readInt(u160, &actual, .big) == expected) return true;
    }
    return false;
}

fn confirmedRevisionText(page: *const PageView, rev: []const u8, tag: []const u8, text_end: usize, stored: []const u8, size: u64, decoded: usize) !bool {
    const encoded = (try uniqueAttributeRaw(tag, "sha1")) orelse return false;
    if (encoded.len != 31 or !std.unicode.utf8ValidateSlice(stored)) return false;
    for (encoded) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'z')) return false;
    const revision_hash = element(rev, "sha1", 0) orelse return false;
    if (revision_hash.open_start < text_end or !std.mem.eql(u8, revision_hash.content, encoded) or
        findOpen(rev, "sha1", revision_hash.close_start + "</sha1>".len) != null) return false;
    const expected = std.fmt.parseInt(u160, encoded, 36) catch return false;
    if (size > decoded and try matchesCrlfRevision(std.mem.eql(u8, page.ns_raw orelse "", "3"), stored, size - decoded, expected)) return true;
    if (size > decoded and try matchesChilluRevision(stored, size - decoded, expected)) return true;
    // Exact action=query revision receipts. CY and SQ exported mixed CRLF
    // as LF. IA 25375 serves two more bytes than its own size metadata.
    // Check both the revision identifier and decoded bytes, never infer PAGESIZE.
    const Receipt = struct {
        ns: []const u8, id: []const u8, revision: []const u8,
        reported: u64, length: usize, revision_hash: u160, text_hash: []const u8,
    };
    const receipts = [_]Receipt{
        // en.wiktionary.org/w/api.php?action=query&prop=revisions&revids=<revision>
        .{ .ns = "2", .id = "43090", .revision = "283110", .reported = 3707, .length = 3704,
            .revision_hash = 0x090068bd8a746976fe99ef13ebfc53a7d0bca387,
            .text_hash = "1b589e5cfd836726f18f5357288ab9f092fd99798d2aa5ab8b8aa20738cbb6b6" },
        .{ .ns = "2", .id = "53190", .revision = "292552", .reported = 36062, .length = 36054,
            .revision_hash = 0xe15c107306bae60bc9b8226f343bce82bb797dcf,
            .text_hash = "d19af3055efe3811c7b22cc1a4a07b62cd405eff6e75a2abd36affa82958ea2c" },
        .{ .ns = "2", .id = "55284", .revision = "294480", .reported = 25517, .length = 25513,
            .revision_hash = 0xf2580802c12e1a5510748a3086e37cad3e1a3186,
            .text_hash = "b96260c9aaf63583790ea5cffd34d7d590bd11ada56fd2e24f3241206bf44d81" },
        .{ .ns = "13", .id = "218487", .revision = "735370", .reported = 4043, .length = 4042,
            .revision_hash = 0xf8549e02dabfe3e23c006c2bfc6399c38462a479,
            .text_hash = "b70670190227ecbc23f733f9bef150cbb22403f19270fed1947460b0a51c1848" },
        .{ .ns = "2", .id = "297885", .revision = "1165927", .reported = 749, .length = 748,
            .revision_hash = 0xfeb8aba7e3921856697212d4b646fffde49e0195,
            .text_hash = "c247e16369fb1fdcc0c47992a29f9a901e1057458b637baf401ab95a16f52c1e" },
        .{ .ns = "2", .id = "40130", .revision = "32595305", .reported = 1503, .length = 1475,
            .revision_hash = 0x2a3e9d3c10bc6c6f7ccdf4ee7ee3838871349919,
            .text_hash = "c7a3b4eb516701bfcae98629d66a836e17422acc6e35629c2657c6c6a8491423" },
        .{ .ns = "0", .id = "5790200", .revision = "39911465", .reported = 90, .length = 88,
            .revision_hash = 0x9fe523b445645997e92cd79d6b842a3d925ef15b,
            .text_hash = "435eaf09289e5a94c3c24b07d5a44ca77fa944dd08e3a2075250d7d087f0c6e4" },
        .{ .ns = "0", .id = "5790233", .revision = "39911678", .reported = 96, .length = 94,
            .revision_hash = 0xa619254536c80fbbe4ae07064e639216acad8afb,
            .text_hash = "412518afcf4754ad3b43e669c1238f6ea710ba3d21b731beba049f84ce7ef007" },
        .{ .ns = "0", .id = "5866567", .revision = "41130743", .reported = 111, .length = 109,
            .revision_hash = 0x67388e5985d675bbbb55116b3b8f4c701952e4a5,
            .text_hash = "152e631e5488dad74b113b9de68bad3899ec50006c9980738b59ea351c449fb3" },
        .{ .ns = "0", .id = "5867920", .revision = "41135652", .reported = 93, .length = 91,
            .revision_hash = 0x0b94d2760bc1250f28ee328c81a600000b52ef88,
            .text_hash = "43b1ed259ad1748f488c3dbd3477dc254809496e5e7b4628da360397e2cde6fd" },
        .{ .ns = "0", .id = "5888146", .revision = "41217292", .reported = 102, .length = 100,
            .revision_hash = 0xc35e31ea4d18354564b12b3e9ad8bb198929ef56,
            .text_hash = "9d258f81549c0c249dc248498fe885d12ae301971cdb048435cbd2454f2c155b" },
        .{ .ns = "0", .id = "5935199", .revision = "41408093", .reported = 111, .length = 109,
            .revision_hash = 0xeaf67d0ceeaf3febe18faeb873e7d5fad000e76c,
            .text_hash = "1ce53586e5dc5cdd565fc1d7c77b6c12e0db4ad8b203f720fb741d0d209cc3b0" },
        .{ .ns = "0", .id = "6874158", .revision = "52315510", .reported = 202, .length = 200,
            .revision_hash = 0x7e5db65b81c4ac32497b8c4ff26a66d57109938c,
            .text_hash = "36191b51e9f25a49a0feb65879a7a9063c400ae9c3f28923ed15e4d6a5c3dafa" },
        .{ .ns = "0", .id = "6874156", .revision = "52315551", .reported = 203, .length = 201,
            .revision_hash = 0xc2a47ca6ce9af1bf2c5db0485e059d2afd0f7fa1,
            .text_hash = "d742b945b96e302cd317f84b0432e728ceb0c84f890744f7ef3be9ea7db5cb7f" },
        .{ .ns = "0", .id = "6875456", .revision = "52315593", .reported = 188, .length = 186,
            .revision_hash = 0x4963dd56225f9b6208d7a64ab6b74ac184def5b4,
            .text_hash = "3f8ab83d807cd05ca4602b049654aea999b9dd40c5bcf9891d229555c88c3d8b" },
        .{ .ns = "1", .id = "43569", .revision = "62279283", .reported = 3943, .length = 3942,
            .revision_hash = 0xc5ba8366e3a1519cf36dffe063aa21b8181d1b26,
            .text_hash = "ce9ec267cc4a8a34395349d05b3ba6d03aa854d4f49580938e0c8f36ab6457d8" },
        // sv.wiktionary.org/w/api.php?action=query&prop=revisions&revids=3085360
        // Both sources carry 90 identical bytes with an 82-byte declaration.
        .{ .ns = "2", .id = "684389", .revision = "3085360", .reported = 82, .length = 90,
            .revision_hash = 0xe9bb235d5ca508e399c8a95770ad51ff5f16fd9a,
            .text_hash = "2021a2fd8b9ad57e0837954d1e20ac334b79c80e26bd2eaeb33ea6c1a9b020b9" },
        // ja.wiktionary.org/w/api.php?action=query&prop=revisions&revids=14529
        // Both the API and XML serve 36522 identical bytes but report 36519.
        .{ .ns = "2", .id = "3769", .revision = "14529", .reported = 36519, .length = 36522,
            .revision_hash = 0x919f26e06bf5eeab6e1568f9f010729809a5fb32,
            .text_hash = "4e210487b633573dd8fb96780d13c5bf410efbcfcb2dacacd7013af95ab6c635" },
        // cy.wiktionary.org/w/api.php?action=query&prop=revisions&revids=1257
        .{ .ns = "10", .id = "576", .revision = "1257", .reported = 130037, .length = 129918,
            .revision_hash = 0x06b2d6efb254fd692877afb68430b6e24e77945a,
            .text_hash = "4d43d0521adf004aaa269223bc904f649cb9141261bdfce0447316af1c2b7444" },
        // ia.wiktionary.org/w/api.php?action=query&prop=revisions&revids=25375
        .{ .ns = "102", .id = "1244", .revision = "25375", .reported = 125865, .length = 125867,
            .revision_hash = 0x9e273353cb08d971eb6ed181a3155a201db734f3,
            .text_hash = "3f74480adcc6814f4a8bdec8328658dca2466663a39c86432e562b216480fa69" },
        // sq.wiktionary.org/w/api.php?action=query&prop=revisions&revids=2002
        .{ .ns = "10", .id = "545", .revision = "2002", .reported = 133383, .length = 133267,
            .revision_hash = 0xe1c11635908bc4b49c16cb14bc183bda4268f1d7,
            .text_hash = "115a0e14258fcdb258e92d3c83cf5b723a1eeeda040536ac6a1d38d36efdac66" },
        // sq.wiktionary.org/w/api.php?action=query&prop=revisions&revids=2961
        .{ .ns = "10", .id = "1521", .revision = "2961", .reported = 242, .length = 244,
            .revision_hash = 0xa80989aecfcc28e14239fe1a17a928b060999e66,
            .text_hash = "e84e2e59361e67c566f528c6541f4b28e8118984773b08795beb95125b3325c9" },
        // la.wiktionary.org/w/api.php?action=query&prop=revisions&revids=<revision>
        // API text equals the decoded dump byte for byte, including final LFs.
        .{ .ns = "14", .id = "909", .revision = "6691", .reported = 426, .length = 422,
            .revision_hash = 0xb50cfc01de88aaa47d8715233caeed120f1d153e,
            .text_hash = "1997881e4f51f5e3c7bf3d71ae953e8347720964fd2343569ef4470f1e634394" },
        .{ .ns = "14", .id = "910", .revision = "6692", .reported = 165, .length = 164,
            .revision_hash = 0xd5ed2420165ff1a888dc1f8351524d932cd0eebc,
            .text_hash = "6f80b47f2e42d3bced121aef5fde6216c141d7f65eb045ad557dd17a2da706a7" },
        .{ .ns = "14", .id = "911", .revision = "6693", .reported = 210, .length = 209,
            .revision_hash = 0x7532f7c23bf67bc3495e93982eb6ec4d4de3ed36,
            .text_hash = "ec855026df01bff78ea1940f2e62264c03973d678761e073f652dcef8cb56415" },
        .{ .ns = "14", .id = "931", .revision = "6712", .reported = 185, .length = 184,
            .revision_hash = 0x94a56b665bf937357c3ef17fa5771e05ffb898d7,
            .text_hash = "e1990c7d18c9afb399f9fbac733f6649510cef093b3fb87315b3bcb69ab373ab" },
        .{ .ns = "14", .id = "939", .revision = "6720", .reported = 168, .length = 167,
            .revision_hash = 0x63bb236f6ea9605c22c2b824df9abeab4b29cbb8,
            .text_hash = "2a6b8339503e17a02cd2c8daabf6fe4c2df7d19fdcc85f280422ce89f2bddc91" },
        .{ .ns = "14", .id = "940", .revision = "6721", .reported = 105, .length = 104,
            .revision_hash = 0x81aee49c23ab215aed637607f9d88f7f68528a3a,
            .text_hash = "0b59da16fe8407176e816c75bb07a6209373a9a5d081231943c1bf6a19a50991" },
        .{ .ns = "14", .id = "945", .revision = "6726", .reported = 192, .length = 191,
            .revision_hash = 0xc5acf5718173b665b009469048c00cdd7eb90a83,
            .text_hash = "65213aa19eb386f57fbc4b944af6b845c3c18b36ca431a15012e85267a5bb8e7" },
        .{ .ns = "14", .id = "947", .revision = "6728", .reported = 102, .length = 101,
            .revision_hash = 0xc24be3dcb8b44e5de4ba7469d759d7a2bf5ec459,
            .text_hash = "baee863ddd1449cd6d63642d9f1b4c116ee69048f95f4926f02ae3aa7c335fda" },
        .{ .ns = "14", .id = "960", .revision = "6741", .reported = 164, .length = 163,
            .revision_hash = 0xbb53f02c124bde7f7a7d85c11919a16b08e43f9f,
            .text_hash = "5659160d32d41ae1004c62c31797f9078a2924005ac3f87c10e0a394a71371d7" },
        .{ .ns = "14", .id = "963", .revision = "6744", .reported = 157, .length = 156,
            .revision_hash = 0x26269ce9f3ad9c6e16888b40bd1261bc1c9586e4,
            .text_hash = "eb5bf8299a30aec726035953e0a0e1f0bb5b0094b668e12a5d535c57a4d2895f" },
        .{ .ns = "14", .id = "983", .revision = "6762", .reported = 166, .length = 165,
            .revision_hash = 0xb6a7fe7f879ea070fc843f43b83c7cef0ec25c2a,
            .text_hash = "492640ec70b3b70bedcdafd4730782622468dfb630d6fd05a5bcf3513fb13650" },
        .{ .ns = "14", .id = "1032", .revision = "6811", .reported = 226, .length = 224,
            .revision_hash = 0x1ae7fe4287c5dbe348f9b45f6ae5da0ec5c60a1a,
            .text_hash = "66702b9390d82770ddc1ca3639b3fe4a784e72368dfa5657a1a84e12ecb1e0b4" },
        .{ .ns = "14", .id = "1046", .revision = "6825", .reported = 260, .length = 258,
            .revision_hash = 0xfb407283d4fda88f3f81f0ba1ee678e542420f27,
            .text_hash = "300c20ed12bd77e8df37f1014c9a38984a8ef8abef6fcb9303303481fb3cfc04" },
        .{ .ns = "14", .id = "1187", .revision = "6966", .reported = 156, .length = 155,
            .revision_hash = 0xa86b3e2f97d7311b7990a52121f1403eb11a20f8,
            .text_hash = "558965983e528fea0b4351ba99c60b7479ad9704ea3de396f4db38c7211ac96a" },
        .{ .ns = "14", .id = "1189", .revision = "6968", .reported = 236, .length = 234,
            .revision_hash = 0xcded182d4a716896760810a6822923f06404c358,
            .text_hash = "856f2ae679944f9c77658702f0d32f3695b0f46cd471b0e6904f6a58e38b17a2" },
        .{ .ns = "14", .id = "1254", .revision = "7032", .reported = 152, .length = 151,
            .revision_hash = 0xdb3c3080acd469bb401d1e025f821e840e2c3ed1,
            .text_hash = "f86e3e42672a50037a7c9eafdadabf2e1a3e9e0862a698540320e79f989c796c" },
        .{ .ns = "14", .id = "1295", .revision = "7073", .reported = 145, .length = 144,
            .revision_hash = 0x9a9f2aa6d6ace12ad20a8de8d86b1a5081abdc44,
            .text_hash = "d41579dd5f2bd20b2b209963b99a57741fc41a0c01b97bcd6a85b1bed942f6b2" },
        .{ .ns = "14", .id = "1331", .revision = "7108", .reported = 164, .length = 163,
            .revision_hash = 0x603ae4466be01137f2977c5ea1097c51d47e8aca,
            .text_hash = "673aba8549fae3ce460723a346797ed5f51d179fc59d63cc0818a10c09d40e45" },
        .{ .ns = "14", .id = "1332", .revision = "7109", .reported = 118, .length = 117,
            .revision_hash = 0x2b32c2a5013afce41a2fad31791b29d773eebd19,
            .text_hash = "2496f1b96e484bc9ffead2a8c51b4c8132b2c1daee423c0e776e938d039a41e6" },
        .{ .ns = "14", .id = "1334", .revision = "7111", .reported = 158, .length = 157,
            .revision_hash = 0x218d64b2b2cc2b5d0e3263355e7a7117e4eb7e0b,
            .text_hash = "b1e3c570e175491bae0d961cbb098309273111ef248b0a124d7be0c569aa9808" },
        .{ .ns = "14", .id = "2234", .revision = "8005", .reported = 168, .length = 167,
            .revision_hash = 0xf6397ac0d9a77ffb005e05181575a6f7a0f21073,
            .text_hash = "f97009c158e017a6b4e1eedeff38668c22318ce49ac641f5e6661fb7593e9636" },
        .{ .ns = "14", .id = "2282", .revision = "8051", .reported = 290, .length = 288,
            .revision_hash = 0x27243524946b07b6d76902125927c0fd56d575b9,
            .text_hash = "ce7b5fbddf4ab713e6aa293e2b13f24b5eaab887b4d674bad2f4c370f7d671be" },
        .{ .ns = "2", .id = "2966", .revision = "80881", .reported = 63, .length = 61,
            .revision_hash = 0x4b50eef0496650d476dc37fbad790955f6be4e18,
            .text_hash = "9dd1bea0bece662101d9ee3b2851d616041003cc38bfbc974b76f00de5e5a84e" },
        .{ .ns = "0", .id = "4501", .revision = "21213", .reported = 24, .length = 25,
            .revision_hash = 0xf85e0fe0dfbb17fefabade4bc7a7fbc5ccf8a1d8,
            .text_hash = "87d62dc39a57a96cf16fad85a9f9e0b00093ca8b7ed9d1fcdd7215f3267e563a" },
        .{ .ns = "0", .id = "4715", .revision = "25953", .reported = 23, .length = 24,
            .revision_hash = 0x2375ebf50eaefab0f627d6e28efb35fad95cd020,
            .text_hash = "a6d601c62b3c408014a56c3a9997f7141435f108012cdda016239c4512677d6f" },
        // uk.wiktionary.org/w/api.php?action=query&prop=revisions&revids=532374
        .{ .ns = "0", .id = "79179", .revision = "532374", .reported = 988, .length = 986,
            .revision_hash = 0x0f553c712d044c88c3a8b6cf8716c25dedb8ede2,
            .text_hash = "9438d6e12e41300893521cb6f0cf3ae02a3aaaa5a6490e2f889091d6601e281e" },
        // et.wiktionary.org/w/api.php?action=query&prop=revisions&revids=58938
        .{ .ns = "10", .id = "5294", .revision = "58938", .reported = 28, .length = 29,
            .revision_hash = 0xc60adfe6bd8dd6c4bccccbcab639fbf184dbc792,
            .text_hash = "eea5b597f13822938b6e793e0649497557ea557ae56339d7fb3ae59d32398268" },
        // ar.wiktionary.org/w/api.php?action=query&prop=revisions&revids=362352
        .{ .ns = "4", .id = "926", .revision = "362352", .reported = 232, .length = 233,
            .revision_hash = 0xf7c199c8215b460725d2d6f6e1293a8eabb23439,
            .text_hash = "275613757136f01ed273fabaf86642ed9f65a13b924304f8e57dfe36efd0fc40" },
        // ar.wiktionary.org/w/api.php?action=query&prop=revisions&revids=362353
        .{ .ns = "4", .id = "928", .revision = "362353", .reported = 232, .length = 233,
            .revision_hash = 0xf7c199c8215b460725d2d6f6e1293a8eabb23439,
            .text_hash = "275613757136f01ed273fabaf86642ed9f65a13b924304f8e57dfe36efd0fc40" },
        // bg.wiktionary.org/w/api.php?action=query&prop=revisions&revids=32740
        .{ .ns = "10", .id = "615", .revision = "32740", .reported = 7034, .length = 6937,
            .revision_hash = 0x096621aa370d9c075326e2d5ffa1aea519a155e1,
            .text_hash = "25554a126e805c9b6081216bebd7a102e69dc622e19853a4032461ff661b2a67" },
        // ta.wiktionary.org/w/api.php?action=query&prop=revisions&revids=2920
        .{ .ns = "10", .id = "588", .revision = "2920", .reported = 196153, .length = 192491,
            .revision_hash = 0x6489cb312612654be102091ec9076a105755f103,
            .text_hash = "45ae9a2355901e7900221fdfb981e0d517c1eec99a4b41afd76d750f2a683597" },
        // ta.wiktionary.org/w/api.php?action=query&prop=revisions&revids=3101
        .{ .ns = "10", .id = "769", .revision = "3101", .reported = 298142, .length = 298139,
            .revision_hash = 0xcd14bb18b0e259c46c2d976bdb8134e843867f64,
            .text_hash = "57681ab2c49a49c645c9a86d5193446454aed79dca681f7c7de3f4f7c03ddb95" },
        // hi.wiktionary.org/w/api.php?action=query&prop=revisions&revids=62562
        .{ .ns = "0", .id = "959", .revision = "62562", .reported = 42, .length = 45,
            .revision_hash = 0x12c3b8a1b0ee88a7c6f61c6331c7f189946fcf8f,
            .text_hash = "aabe3bef59fb358320c1977154cea94a51c670e20680be8076f30ec1fc258e71" },
        // hi.wiktionary.org/w/api.php?action=query&prop=revisions&revids=5335
        .{ .ns = "10", .id = "1225", .revision = "5335", .reported = 83, .length = 89,
            .revision_hash = 0xe905216a27922bfbc2da8a4d1403f80658bc94cf,
            .text_hash = "dbbb8b4173872dffa1e78b05ab0eddbba6cf297580e0ad067c5dbb2418b86598" },
        // hi.wiktionary.org/w/api.php?action=query&prop=revisions&revids=8294
        .{ .ns = "10", .id = "4201", .revision = "8294", .reported = 89, .length = 95,
            .revision_hash = 0xfd80f77aceeebcf77d27b0a016aeef606a36a981,
            .text_hash = "108e356b53788b287d05774eda5c6cd85c31344dbb29096e79fad9042e66f225" },
        // es.wiktionary.org/w/api.php?action=query&prop=revisions&revids=11306
        .{ .ns = "1", .id = "1700", .revision = "11306", .reported = 1108, .length = 1106,
            .revision_hash = 0x2042196f1d666e9cde9e701c1f123c6773aefa6b,
            .text_hash = "d3879ab821777b585bcd90c064345ea55974ad3ca4fff8c7bf586a416d9c4f03" },
        // ko.wiktionary.org/w/api.php?action=query&prop=revisions&revids=3687
        .{ .ns = "3", .id = "667", .revision = "3687", .reported = 422, .length = 420,
            .revision_hash = 0x71e8269022bbcbbd2365130cf4280fa93eefaa3e,
            .text_hash = "c8ee9e7d26c2685507b59dc8807b290b1a9420a2dd0dc3008d05b8c9500bdc8e" },
        // lt.wiktionary.org/w/api.php?action=query&prop=revisions&revids=2505
        .{ .ns = "10", .id = "598", .revision = "2505", .reported = 1697, .length = 1677,
            .revision_hash = 0x0e484a8aaf6b96853b693b10cb94b1f376c717f8,
            .text_hash = "4b3c2a1b7a0a191920527b071f91868c7cda49b3f5a289dd62c46f843652739d" },
    };
    for (receipts) |row| {
        if (size != row.reported or decoded != row.length or expected != row.revision_hash or
            !std.mem.eql(u8, page.revision_id_raw orelse "", row.revision) or
            !std.mem.eql(u8, page.page_id_raw orelse "", row.id) or
            !std.mem.eql(u8, page.ns_raw orelse "", row.ns)) continue;
        var normalized = std.crypto.hash.sha2.Sha256.init(.{});
        _ = try scanXmlText(stored, &normalized);
        const hex = std.fmt.bytesToHex(normalized.finalResult(), .lower);
        return std.mem.eql(u8, &hex, row.text_hash);
    }
    // Turkish user-talk exports can overstate the decoded size by two
    // bytes. Both hashes must still match the exact decoded revision.
    const ns = page.ns_raw orelse return false;
    const talk_overcount = size > decoded and size - decoded == 2 and std.mem.eql(u8, ns, "3");
    if (!talk_overcount and @max(decoded, size) - @min(decoded, size) != 1) return false;
    var hash = std.crypto.hash.Sha1.init(.{});
    _ = try scanXmlText(stored, &hash);
    const actual = hash.finalResult();
    if (std.mem.readInt(u160, &actual, .big) == expected) return true;

    // Some legacy redirects bind both hashes and the nominal length
    // to the line before its LF. Preserve the exported newline.
    const redirect = page.redirect_raw orelse return false;
    const prefix = "#REDIRECT [[";
    if (stored.len <= prefix.len + 3 or stored.len - 1 != size or
        !std.mem.startsWith(u8, stored, prefix) or !std.mem.endsWith(u8, stored, "]]\n")) return false;
    const line = stored[0 .. stored.len - 1];
    if (std.mem.indexOfAny(u8, line, "&\r\n") != null) return false;
    const target = line[prefix.len .. line.len - 2];
    if (std.mem.eql(u8, ns, "0")) {
        if (!std.mem.eql(u8, redirect, target) or std.mem.indexOfAny(u8, target, "[]|#<>") != null) return false;
    } else if (std.mem.eql(u8, ns, "8")) {
        if (!std.mem.startsWith(u8, target, "Template:")) return false;
    } else {
        // Legacy namespaced redirects can spell spaces as underscores.
        // Normalize only for comparing titles. Hash the original line below.
        if (ns.len == 0 or ns[0] == '0') return false;
        for (ns) |byte| if (!std.ascii.isDigit(byte)) return false;
        _ = std.fmt.parseInt(u32, ns, 10) catch return false;
        if (target.len != redirect.len or std.mem.indexOfAny(u8, target, "[]|#<>") != null) return false;
        const colon = std.mem.indexOfScalar(u8, target, ':') orelse return false;
        if (colon == 0 or colon + 1 == target.len) return false;
        for (target, redirect) |raw, canonical| {
            if (raw != canonical and !(raw == '_' and canonical == ' ')) return false;
        }
    }
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(line, &digest, .{});
    return std.mem.readInt(u160, &digest, .big) == expected;
}

fn bindRevisionSize(page: *PageView, schema: SizeExportSchema) !void {
    if (schema != .v011) return;
    if (!std.mem.eql(u8, page.model_raw orelse "", "wikitext") or
        !std.mem.eql(u8, page.format_raw orelse "", "text/x-wiki")) return;
    const revision = element(page.raw, "revision", 0) orelse return;
    if (findOpen(page.raw, "revision", revision.close_start + "</revision>".len) != null) return;
    const rev = revision.content;
    if (findOpen(rev, "content", 0) != null) return;
    const text = element(rev, "text", 0) orelse return;
    const text_end = if (text.self_closing) text.open_end else text.close_start + "</text>".len;
    if (findOpen(rev, "text", text_end) != null) return;
    const model = element(rev, "model", 0) orelse return;
    const format = element(rev, "format", 0) orelse return;
    if (findOpen(rev, "model", model.close_start + "</model>".len) != null or
        findOpen(rev, "format", format.close_start + "</format>".len) != null) return;
    const tag = rev[text.open_start..text.open_end];
    if ((try uniqueAttributeRaw(tag, "deleted")) != null or (try uniqueAttributeRaw(tag, "location")) != null) return;
    const space = (try uniqueAttributeRaw(tag, "xml:space")) orelse return;
    if (!std.mem.eql(u8, space, "preserve")) return;
    const raw = (try uniqueAttributeRaw(tag, "bytes")) orelse return;
    const size = try canonicalSize(raw);
    const stored = page.text_raw orelse return;
    // The stored span is XML-escaped, so its length need not equal the
    // decoded size. But neither spelling of an empty tag supplies any bytes.
    if (stored.len == 0 and size != 0) {
        page.text_raw = null;
        return;
    }
    const decoded = try xmlTextByteCount(stored);
    if (decoded != size) {
        // Some original aa and bo revisions differ by one byte in either
        // direction. Keep only the independently corroborated source. Neither
        // the nominal nor decoded length proves MediaWiki PAGESIZE here.
        if (size != 0 and try confirmedRevisionText(page, rev, tag, text_end, stored, size, decoded)) return;
        // Report only bounded numeric fields, never dump text. This lets
        // the operator fetch the failing revision without rescanning XML.
        if (!@import("builtin").is_test) {
            const id: ?u64 = canonicalSize(page.page_id_raw orelse "") catch null;
            const revision_id: ?u64 = canonicalSize(page.revision_id_raw orelse "") catch null;
            const ns: ?u64 = canonicalSize(page.ns_raw orelse "") catch null;
            std.debug.print("revision size mismatch page={?d} revision={?d} ns={?d} reported={d} decoded={d}\n", .{ id, revision_id, ns, size, decoded });
        }
        return error.InvalidPageSizeMetadata;
    }
    page.revision_size = size;
}

pub const PageIterator = struct {
    bytes: []const u8,
    pos: usize = 0,
    size_schema: SizeExportSchema = .unknown,

    pub fn next(self: *PageIterator) !?PageView {
        const start = std.mem.indexOfPos(u8, self.bytes, self.pos, "<page>") orelse {
            self.size_schema = sizeSchemaAfter(self.size_schema, self.bytes[self.pos..]);
            self.pos = self.bytes.len;
            return null;
        };
        self.size_schema = sizeSchemaAfter(self.size_schema, self.bytes[self.pos..start]);
        const close = std.mem.indexOfPos(u8, self.bytes, start + "<page>".len, "</page>") orelse return error.TruncatedXml;
        const end = close + "</page>".len;
        self.pos = end;
        var page = try parsePage(self.bytes[start..end]);
        try bindRevisionSize(&page, self.size_schema);
        return @as(?PageView, page);
    }
};

pub const StreamSpan = struct {
    offset: u64,
    len: u64,
};

const BzByteReader = struct {
    handle: ?*anyopaque,
    buffer: [64 * 1024]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,

    fn open(allocator: std.mem.Allocator, path: []const u8) !BzByteReader {
        const zpath = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(zpath);
        const handle = BZ2_bzopen(zpath.ptr, "rb") orelse return error.Bzip2OpenFailed;
        return .{ .handle = handle };
    }

    fn close(self: *BzByteReader) void {
        if (self.handle != null) BZ2_bzclose(self.handle);
        self.handle = null;
    }

    fn readByte(self: *BzByteReader) !?u8 {
        if (self.pos == self.end) {
            const got = BZ2_bzread(self.handle, &self.buffer, @intCast(self.buffer.len));
            if (got < 0) return error.Bzip2ReadFailed;
            if (got == 0) return null;
            self.pos = 0;
            self.end = @intCast(got);
        }
        const byte = self.buffer[self.pos];
        self.pos += 1;
        return byte;
    }
};

const OffsetReader = struct {
    bz: BzByteReader,
    at_line_start: bool = true,
    value: u64 = 0,
    have_digit: bool = false,

    fn open(allocator: std.mem.Allocator, path: []const u8) !OffsetReader {
        return .{ .bz = try BzByteReader.open(allocator, path) };
    }

    fn close(self: *OffsetReader) void {
        self.bz.close();
    }

    fn next(self: *OffsetReader) !?u64 {
        while (try self.bz.readByte()) |byte| {
            if (self.at_line_start) {
                if (byte >= '0' and byte <= '9') {
                    self.have_digit = true;
                    self.value = std.math.mul(u64, self.value, 10) catch return error.InvalidMultistreamIndex;
                    self.value = std.math.add(u64, self.value, byte - '0') catch return error.InvalidMultistreamIndex;
                    continue;
                }
                if (byte != ':' or !self.have_digit) return error.InvalidMultistreamIndex;
                self.at_line_start = false;
                const result = self.value;
                self.value = 0;
                self.have_digit = false;
                return result;
            }
            if (byte == '\n') self.at_line_start = true;
        }
        if (self.have_digit or !self.at_line_start) return error.TruncatedMultistreamIndex;
        return null;
    }

    fn skipLineRemainder(self: *OffsetReader) !void {
        if (self.at_line_start) return;
        while (try self.bz.readByte()) |byte| {
            if (byte == '\n') {
                self.at_line_start = true;
                return;
            }
        }
        self.at_line_start = true;
    }
};

pub const StreamIterator = struct {
    offsets: OffsetReader,
    dump_size: u64,
    current: ?u64 = null,
    stream_id: u32 = 0,
    done: bool = false,

    pub fn open(io: std.Io, allocator: std.mem.Allocator, dump_path: []const u8, index_path: []const u8) !StreamIterator {
        var file = try std.Io.Dir.cwd().openFile(io, dump_path, .{});
        defer file.close(io);
        const dump_size = (try file.stat(io)).size;
        var offsets = try OffsetReader.open(allocator, index_path);
        errdefer offsets.close();
        const first = try offsets.next() orelse return error.EmptyMultistreamIndex;
        try offsets.skipLineRemainder();
        if (first >= dump_size) return error.InvalidMultistreamIndex;
        return .{ .offsets = offsets, .dump_size = dump_size, .current = first };
    }

    pub fn close(self: *StreamIterator) void {
        self.offsets.close();
        self.done = true;
    }

    pub fn next(self: *StreamIterator) !?struct { id: u32, span: StreamSpan } {
        if (self.done) return null;
        const current = self.current orelse return null;
        while (true) {
            const next_offset = try self.offsets.next();
            if (next_offset == null) {
                if (current >= self.dump_size) return error.InvalidMultistreamIndex;
                self.done = true;
                const id = self.stream_id;
                self.stream_id += 1;
                return .{ .id = id, .span = .{ .offset = current, .len = self.dump_size - current } };
            }
            try self.offsets.skipLineRemainder();
            const next_stream_offset = next_offset.?;
            if (next_stream_offset == current) continue;
            if (next_stream_offset < current or next_stream_offset > self.dump_size) return error.InvalidMultistreamIndex;
            self.current = next_stream_offset;
            const id = self.stream_id;
            self.stream_id += 1;
            return .{ .id = id, .span = .{ .offset = current, .len = next_stream_offset - current } };
        }
    }
};

pub fn deriveMultistreamIndexPath(allocator: std.mem.Allocator, dump_path: []const u8) ![]u8 {
    const suffix = if (std.mem.endsWith(u8, dump_path, ".xml.bz2")) ".xml.bz2" else if (std.mem.endsWith(u8, dump_path, ".xml.zst")) ".xml.zst" else return error.MultistreamIndexPathRequired;
    return std.fmt.allocPrint(allocator, "{s}-index.txt.bz2", .{dump_path[0 .. dump_path.len - suffix.len]});
}

pub fn decompressMemberAlloc(io: std.Io, allocator: std.mem.Allocator, file: *std.Io.File, span: StreamSpan) ![]u8 {
    return decompressMemberLimitedAlloc(io, allocator, file, span, max_member_uncompressed_bytes);
}

fn decompressMemberLimitedAlloc(io: std.Io, allocator: std.mem.Allocator, file: *std.Io.File, span: StreamSpan, output_limit: usize) ![]u8 {
    if (span.len == 0 or span.len > std.math.maxInt(c_uint)) return error.CompressedMemberTooLarge;
    _ = std.math.add(u64, span.offset, span.len) catch return error.InvalidBzip2Member;
    if (span.len < 4) return error.InvalidBzip2Member;
    const limit = @min(output_limit, max_member_uncompressed_bytes);
    var input: [member_input_buffer_bytes]u8 = undefined;
    var read_len: u64 = 0;
    var stream: BzStream = .{};
    const init_rc = BZ2_bzDecompressInit(&stream, 0, 0);
    if (init_rc == BZ_MEM_ERROR) return error.OutOfMemory;
    if (init_rc != BZ_OK) return error.Bzip2DecompressFailed;
    var stream_live = true;
    defer {
        if (stream_live) _ = BZ2_bzDecompressEnd(&stream);
    }

    var out = try allocator.alloc(u8, @min(@as(usize, 64 * 1024), limit));
    errdefer allocator.free(out);
    var written: usize = 0;
    while (true) {
        if (stream.avail_in == 0 and read_len < span.len) {
            const count: usize = @intCast(@min(input.len, span.len - read_len));
            if (try file.readPositionalAll(io, input[0..count], span.offset + read_len) != count)
                return error.TruncatedDump;
            if (read_len == 0 and (!std.mem.startsWith(u8, input[0..count], "BZh") or input[3] < '1' or input[3] > '9'))
                return error.InvalidBzip2Member;
            read_len += count;
            stream.next_in = &input;
            stream.avail_in = @intCast(count);
        }
        if (written == out.len and out.len < limit)
            out = try allocator.realloc(out, @min(limit, out.len * 2));

        // At the exact cap the decoder may still need to consume its trailer.
        // A one-byte probe distinguishes that case from additional output.
        var overflow_byte: [1]u8 = undefined;
        const probing = written == limit;
        const available = if (probing) overflow_byte[0..] else out[written..];
        stream.next_out = available.ptr;
        stream.avail_out = @intCast(available.len);
        const before_in = stream.avail_in;
        const rc = BZ2_bzDecompress(&stream);
        const produced = available.len - stream.avail_out;
        if (probing and produced != 0) return error.Bzip2MemberTooLarge;
        written += produced;
        if (rc == BZ_STREAM_END) {
            const remaining_avail = stream.avail_in;
            const remaining_ptr = stream.next_in;
            const consumed = read_len - remaining_avail;
            if (consumed == span.len)
                return allocator.realloc(out, written);

            // Wikimedia multistream dumps may leave the final XML footer in a
            // second valid bzip2 stream after the last indexed stream. Treat a
            // concatenation of complete bzip2 streams as one indexed span, as
            // bzip2 itself does, but continue rejecting arbitrary trailing
            // bytes or truncated headers.
            if (span.len - consumed < 4) return error.InvalidBzip2Member;
            var header: [4]u8 = undefined;
            if (try file.readPositionalAll(io, &header, span.offset + consumed) != header.len)
                return error.TruncatedDump;
            if (!std.mem.startsWith(u8, &header, "BZh") or
                header[3] < '1' or header[3] > '9')
                return error.InvalidBzip2Member;

            _ = BZ2_bzDecompressEnd(&stream);
            stream_live = false;
            stream = .{};
            const next_init_rc = BZ2_bzDecompressInit(&stream, 0, 0);
            if (next_init_rc == BZ_MEM_ERROR) return error.OutOfMemory;
            if (next_init_rc != BZ_OK) return error.Bzip2DecompressFailed;
            stream_live = true;
            stream.next_in = remaining_ptr;
            stream.avail_in = remaining_avail;
            continue;
        }
        if (rc == BZ_MEM_ERROR) return error.OutOfMemory;
        if (rc != BZ_OK) return error.Bzip2DecompressFailed;
        if (produced == 0 and stream.avail_in == before_in) {
            if (stream.avail_in == 0 and read_len == span.len) return error.TruncatedDump;
            return error.Bzip2DecompressFailed;
        }
    }
}

extern fn ZSTD_getFrameContentSize(src: [*]const u8, src_size: usize) u64;
extern fn ZSTD_findFrameCompressedSize(src: [*]const u8, src_size: usize) usize;
extern fn ZSTD_decompress(dst: [*]u8, dst_capacity: usize, src: [*]const u8, src_size: usize) usize;
extern fn ZSTD_isError(code: usize) c_uint;

pub fn decompressZstdMemberAlloc(io: std.Io, allocator: std.mem.Allocator, file: *std.Io.File, span: StreamSpan) ![]u8 {
    return decompressZstdMemberAllocLimited(io, allocator, file, span, max_member_uncompressed_bytes);
}

fn decompressZstdMemberAllocLimited(io: std.Io, allocator: std.mem.Allocator, file: *std.Io.File, span: StreamSpan, limit: usize) ![]u8 {
    if (span.len < 6 or span.len > max_member_uncompressed_bytes + 1024 * 1024) return error.CompressedMemberTooLarge;
    _ = std.math.add(u64, span.offset, span.len) catch return error.InvalidZstdMember;
    const input = try allocator.alloc(u8, @intCast(span.len));
    defer allocator.free(input);
    if (try file.readPositionalAll(io, input, span.offset) != input.len) return error.TruncatedDump;
    return decompressZstdBytesAlloc(allocator, input, limit);
}

pub fn decompressZstdBytesAlloc(allocator: std.mem.Allocator, input: []const u8, max_output_bytes: usize) ![]u8 {
    if (input.len < 6) return error.InvalidZstdMember;
    // The staged format contains ordinary Zstd frames, never skippable frames.
    if (!std.mem.eql(u8, input[0..4], "\x28\xb5\x2f\xfd")) return error.InvalidZstdMember;
    const frame_len = ZSTD_findFrameCompressedSize(input.ptr, input.len);
    if (ZSTD_isError(frame_len) != 0 or frame_len != input.len) return error.InvalidZstdMember;
    const output_len64 = ZSTD_getFrameContentSize(input.ptr, input.len);
    if (output_len64 == std.math.maxInt(u64) or output_len64 == std.math.maxInt(u64) - 1) return error.InvalidZstdMember;
    if (output_len64 > max_output_bytes) return error.ZstdMemberTooLarge;
    const output_len: usize = @intCast(output_len64);
    const output = try allocator.alloc(u8, output_len);
    errdefer allocator.free(output);
    const decoded = ZSTD_decompress(output.ptr, output.len, input.ptr, input.len);
    if (ZSTD_isError(decoded) != 0 or decoded != output.len) return error.InvalidZstdMember;
    return output;
}

pub const MultistreamWalker = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    file: std.Io.File,
    streams: StreamIterator,
    member: []u8 = &.{},
    kind: PageIndexKind,

    pub fn open(io: std.Io, allocator: std.mem.Allocator, dump_path: []const u8, index_path: []const u8, kind: PageIndexKind) !MultistreamWalker {
        var file = try std.Io.Dir.cwd().openFile(io, dump_path, .{});
        errdefer file.close(io);
        var streams = try StreamIterator.open(io, allocator, dump_path, index_path);
        errdefer streams.close();
        return .{ .io = io, .allocator = allocator, .file = file, .streams = streams, .kind = kind };
    }

    pub fn deinit(self: *MultistreamWalker) void {
        if (self.member.len != 0) self.allocator.free(self.member);
        self.streams.close();
        self.file.close(self.io);
        self.* = undefined;
    }

    pub fn next(self: *MultistreamWalker) !?struct { id: u32, span: StreamSpan, bytes: []const u8 } {
        if (self.member.len != 0) {
            self.allocator.free(self.member);
            self.member = &.{};
        }
        const stream = try self.streams.next() orelse return null;
        self.member = if (self.kind == .multistream_zstd)
            try decompressZstdMemberAlloc(self.io, self.allocator, &self.file, stream.span)
        else
            try decompressMemberAlloc(self.io, self.allocator, &self.file, stream.span);
        return .{ .id = stream.id, .span = stream.span, .bytes = self.member };
    }
};

pub const PageIndexKind = enum { raw_xml, multistream_bz2, multistream_zstd };

pub fn isMultistream(kind: PageIndexKind) bool {
    return kind != .raw_xml;
}

pub const CompressedLocation = struct { stream_id: u32, offset: usize, len: usize };

pub const PageSource = union(PageIndexKind) {
    raw_xml: struct { offset: u64, len: usize },
    multistream_bz2: CompressedLocation,
    multistream_zstd: CompressedLocation,
};

pub fn sourceLen(source: PageSource) usize {
    return switch (source) {
        .raw_xml => |loc| loc.len,
        .multistream_bz2, .multistream_zstd => |loc| loc.len,
    };
}

pub const IndexedPage = struct {
    source: PageSource,
    title: []const u8,
    redirect: ?[]const u8,
    page_id: u64,
    revision_id: u64,
    revision_timestamp: []const u8,
    revision_user: []const u8,
    content_model: []const u8,
    ns: u32,
    has_source: bool,
    source_needs_decode: bool,
    revision_size: ?u64 = null,
};

fn parseBool(raw: []const u8) !bool {
    if (std.mem.eql(u8, raw, "1")) return true;
    if (std.mem.eql(u8, raw, "0")) return false;
    return error.InvalidPageIndex;
}

// Common index fields are unsigned decimal digits. These lengths fit without
// overflow; all other syntax retains the standard parser and its exact errors.
fn parsePageIndexUnsigned(comptime T: type, raw: []const u8) !T {
    const safe_digits = switch (@bitSizeOf(T)) { 32 => 9, 64 => 19, else => 0 };
    if (raw.len != 0 and raw.len <= safe_digits) {
        var value: T = 0;
        for (raw) |byte| {
            const digit = byte -% '0';
            if (digit > 9) return std.fmt.parseInt(T, raw, 10);
            value = value * 10 + digit;
        }
        return value;
    }
    return std.fmt.parseInt(T, raw, 10);
}

pub fn parsePageIndexLine(kind: PageIndexKind, line: []const u8) !IndexedPage {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const source: PageSource = switch (kind) {
        .raw_xml => .{ .raw_xml = .{
            .offset = try parsePageIndexUnsigned(u64, fields.next() orelse return error.InvalidPageIndex),
            .len = try parsePageIndexUnsigned(usize, fields.next() orelse return error.InvalidPageIndex),
        } },
        .multistream_bz2, .multistream_zstd => blk: {
            const loc: CompressedLocation = .{
                .stream_id = try parsePageIndexUnsigned(u32, fields.next() orelse return error.InvalidPageIndex),
                .offset = try parsePageIndexUnsigned(usize, fields.next() orelse return error.InvalidPageIndex),
                .len = try parsePageIndexUnsigned(usize, fields.next() orelse return error.InvalidPageIndex),
            };
            break :blk if (kind == .multistream_bz2) .{ .multistream_bz2 = loc } else .{ .multistream_zstd = loc };
        },
    };
    const title = fields.next() orelse return error.InvalidPageIndex;
    const redirect_raw = fields.next() orelse return error.InvalidPageIndex;
    const page_id = try parsePageIndexUnsigned(u64, fields.next() orelse return error.InvalidPageIndex);
    const revision_id = try parsePageIndexUnsigned(u64, fields.next() orelse return error.InvalidPageIndex);
    const revision_timestamp = fields.next() orelse return error.InvalidPageIndex;
    const revision_user = fields.next() orelse return error.InvalidPageIndex;
    const content_model = fields.next() orelse return error.InvalidPageIndex;
    const ns = try parsePageIndexUnsigned(u32, fields.next() orelse return error.InvalidPageIndex);
    const has_source = try parseBool(fields.next() orelse return error.InvalidPageIndex);
    const source_needs_decode = try parseBool(fields.next() orelse return error.InvalidPageIndex);
    const extent = sourceLen(source);
    if ((extent != 0 and !has_source) or (extent == 0 and source_needs_decode)) return error.InvalidPageIndex;
    var revision_size: ?u64 = null;
    if (fields.next()) |proof| {
        if (!std.mem.eql(u8, proof, revision_size_proof) or !has_source or
            !std.mem.eql(u8, content_model, "wikitext")) return error.InvalidPageIndex;
        const size = canonicalSize(fields.next() orelse return error.InvalidPageIndex) catch return error.InvalidPageIndex;
        if (size > extent or (!source_needs_decode and size != extent)) return error.InvalidPageIndex;
        revision_size = size;
    }
    if (title.len == 0 or revision_timestamp.len == 0 or content_model.len == 0 or fields.next() != null) return error.InvalidPageIndex;
    return .{
        .source = source,
        .title = title,
        .redirect = if (redirect_raw.len == 0) null else redirect_raw,
        .page_id = page_id,
        .revision_id = revision_id,
        .revision_timestamp = revision_timestamp,
        .revision_user = revision_user,
        .content_model = content_model,
        .ns = ns,
        .has_source = has_source,
        .source_needs_decode = source_needs_decode,
        .revision_size = revision_size,
    };
}

pub fn pageIndexKind(bytes: []const u8) PageIndexKind {
    const first_end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    if (std.mem.eql(u8, bytes[0..first_end], page_index_v2_header)) return .multistream_bz2;
    if (std.mem.eql(u8, bytes[0..first_end], page_index_v3_header)) return .multistream_zstd;
    return .raw_xml;
}

pub fn loadStreamTable(io: std.Io, allocator: std.mem.Allocator, path: []const u8, dump_size: u64) ![]StreamSpan {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next() orelse return error.InvalidStreamIndex;
    if (!std.mem.eql(u8, header, stream_index_header)) return error.InvalidStreamIndex;
    var spans: std.ArrayList(StreamSpan) = .empty;
    errdefer spans.deinit(allocator);
    var expected_id: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const id = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidStreamIndex, 10);
        const offset = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStreamIndex, 10);
        const len = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStreamIndex, 10);
        if (fields.next() != null or id != expected_id or len == 0 or offset > dump_size or len > dump_size - offset) return error.InvalidStreamIndex;
        try spans.append(allocator, .{ .offset = offset, .len = len });
        expected_id += 1;
    }
    return spans.toOwnedSlice(allocator);
}

const member_cache_max_entries: usize = 128;
const member_cache_max_bytes: usize = 128 * 1024 * 1024;

const CachedMember = struct {
    stream_id: u32,
    bytes: []u8,
    stamp: u64,
};

pub const SourceReader = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    // Provider metadata may use an arena; member eviction needs real per-allocation frees.
    cache_allocator: std.mem.Allocator,
    file: std.Io.File,
    opened_file_identity: std.Io.File.Stat,
    kind: PageIndexKind,
    original_bzip2: ?bzip2_blocks.Reader = null,
    streams: []StreamSpan = &.{},
    cache: std.AutoHashMapUnmanaged(u32, CachedMember) = .empty,
    cache_bytes: usize = 0,
    cache_clock: u64 = 0,
    member_output_limit: usize = max_member_uncompressed_bytes,
    // One bounded cache is shared by indexed dispatch and lazy page proofs.
    read_mutex: std.Io.Mutex = .init,

    pub fn open(
        io: std.Io,
        allocator: std.mem.Allocator,
        cache_allocator: std.mem.Allocator,
        dump_path: []const u8,
        kind: PageIndexKind,
        stream_table_path: ?[]const u8,
    ) !SourceReader {
        var file = try std.Io.Dir.cwd().openFile(io, dump_path, .{});
        errdefer file.close(io);
        const opened_file_identity = try file.stat(io);
        const size = opened_file_identity.size;
        var streams: []StreamSpan = &.{};
        if (isMultistream(kind)) {
            const path = stream_table_path orelse return error.MissingStreamIndex;
            streams = try loadStreamTable(io, allocator, path, size);
        }
        return .{
            .io = io,
            .allocator = allocator,
            .cache_allocator = cache_allocator,
            .file = file,
            .opened_file_identity = opened_file_identity,
            .kind = kind,
            .streams = streams,
        };
    }

    // Explicit physical transport selection; page-index addresses retain their
    // original logical namespace. The bridge must match the exact loaded TSV.
    pub fn openOriginalBzip2(
        io: std.Io,
        allocator: std.mem.Allocator,
        cache_allocator: std.mem.Allocator,
        directory_path: []const u8,
        source_directory: []const u8,
        kind: PageIndexKind,
        page_index_bytes: []const u8,
        stream_table_path: ?[]const u8,
    ) !SourceReader {
        if (kind == .multistream_bz2) return error.UnsupportedBzip2AddressBridge;
        // Retain the opened descriptor identity before parsing its part table.
        var file = try std.Io.Dir.cwd().openFile(io, directory_path, .{});
        errdefer file.close(io);
        const opened_file_identity = try file.stat(io);
        var original = try bzip2_blocks.Reader.open(io, allocator, cache_allocator, directory_path, source_directory);
        errdefer original.deinit();
        var streams: []StreamSpan = &.{};
        errdefer if (streams.len != 0) allocator.free(streams);
        if (kind == .multistream_zstd) {
            const bridge = original.bridge() orelse return error.MissingBzip2Bridge;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(page_index_bytes, &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (page_index_bytes.len != bridge.page_index_bytes or !std.mem.eql(u8, &hex, bridge.page_index_sha256)) return error.Bzip2PageIndexMismatch;
            streams = try loadStreamTable(io, allocator, stream_table_path orelse return error.MissingStreamIndex, bridge.dump_bytes);
            if (streams.len != bridge.frames.len) return error.InvalidBzip2Bridge;
            var next: u64 = 0;
            for (streams) |span| {
                if (span.offset != next) return error.InvalidBzip2Bridge;
                next = try std.math.add(u64, next, span.len);
            }
            if (next != bridge.dump_bytes) return error.InvalidBzip2Bridge;
        }
        return .{ .io = io, .allocator = allocator, .cache_allocator = cache_allocator, .file = file, .opened_file_identity = opened_file_identity, .kind = kind, .streams = streams, .original_bzip2 = original };
    }

    pub const Selection = union(enum) { legacy, root_receipt, original_bzip2: []const u8 };

    pub fn openForRoot(io: std.Io, allocator: std.mem.Allocator, cache_allocator: std.mem.Allocator,
        root: []const u8, dump_path: []const u8, kind: PageIndexKind,
        page_index_bytes: []const u8, stream_table_path: ?[]const u8, selection: Selection,
    ) !SourceReader {
        var selected = try SourceTransport.load(io, allocator, root, dump_path);
        defer if (selected) |*value| value.deinit();
        if (selected) |value| {
            switch (selection) {
                .legacy => return error.ExplicitSourceTransportRequired,
                .root_receipt => {},
                .original_bzip2 => |directory| if (!std.mem.eql(u8, directory, value.descriptor.value.source_directory)) return error.SourceTransportMismatch,
            }
            return openOriginalBzip2(io, allocator, cache_allocator, dump_path,
                value.descriptor.value.source_directory, kind, page_index_bytes, stream_table_path);
        }
        if (selection == .original_bzip2) return error.MissingBzip2SourceTransport;
        return open(io, allocator, cache_allocator, dump_path, kind, stream_table_path);
    }

    // Verify the retained open descriptor identities, without rereading the
    // corpus or granting path/manifest provenance. Export callers separately
    // verify their captured input paths and mapped index identity.
    // For original transport, check ALL opened parts, including unread parts;
    // a current selected range alone cannot establish this postcondition.
    pub fn verifyAllUnchanged(self: *SourceReader) !void {
        self.read_mutex.lockUncancelable(self.io);
        defer self.read_mutex.unlock(self.io);
        const before = self.opened_file_identity;
        const after = try self.file.stat(self.io);
        if (after.inode != before.inode or after.size != before.size or after.kind != before.kind or
            !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime))
            return error.SourceReaderChanged;
        if (self.original_bzip2) |*original| try original.checkCurrent();
    }

    pub fn deinit(self: *SourceReader) void {
        var cache_values = self.cache.valueIterator();
        while (cache_values.next()) |entry| self.cache_allocator.free(entry.bytes);
        self.cache.deinit(self.cache_allocator);
        if (self.streams.len != 0) self.allocator.free(self.streams);
        if (self.original_bzip2) |*original| original.deinit();
        self.file.close(self.io);
        self.* = undefined;
    }

    fn nextStamp(self: *SourceReader) u64 {
        self.cache_clock +%= 1;
        if (self.cache_clock == 0) {
            var values = self.cache.valueIterator();
            while (values.next()) |entry| entry.stamp = 0;
            self.cache_clock = 1;
        }
        return self.cache_clock;
    }

    fn copyCached(self: *SourceReader, allocator: std.mem.Allocator, loc: anytype) !?[]u8 {
        const entry = self.cache.getPtr(loc.stream_id) orelse return null;
        entry.stamp = self.nextStamp();
        if (loc.offset > entry.bytes.len or loc.len > entry.bytes.len - loc.offset) return error.InvalidPageIndex;
        return try allocator.dupe(u8, entry.bytes[loc.offset .. loc.offset + loc.len]);
    }

    fn cacheMember(self: *SourceReader, stream_id: u32, bytes: []u8) !void {
        if (bytes.len > member_cache_max_bytes) return error.MemberTooLargeToCache;
        while (self.cache.count() >= member_cache_max_entries or
            self.cache_bytes > member_cache_max_bytes - bytes.len)
        {
            var it = self.cache.iterator();
            const first = it.next() orelse return error.InvalidCacheState;
            var lru_id = first.key_ptr.*;
            var lru_stamp = first.value_ptr.stamp;
            while (it.next()) |entry| {
                if (entry.value_ptr.stamp < lru_stamp) {
                    lru_id = entry.key_ptr.*;
                    lru_stamp = entry.value_ptr.stamp;
                }
            }
            const old = self.cache.fetchRemove(lru_id) orelse return error.InvalidCacheState;
            self.cache_bytes -= old.value.bytes.len;
            self.cache_allocator.free(old.value.bytes);
        }
        try self.cache.put(self.cache_allocator, stream_id, .{
            .stream_id = stream_id,
            .bytes = bytes,
            .stamp = self.nextStamp(),
        });
        self.cache_bytes += bytes.len;
    }

    fn readCompressedAlloc(self: *SourceReader, allocator: std.mem.Allocator, loc: anytype) ![]u8 {
        if (self.original_bzip2) |*original| {
            const start = try original.frameRange(loc.stream_id, loc.offset, loc.len);
            try original.checkRangeCurrent(start, loc.len);
        }
        if (try self.copyCached(allocator, loc)) |cached| {
            errdefer allocator.free(cached);
            if (self.original_bzip2) |*original| try original.checkRangeCurrent(try original.frameRange(loc.stream_id, loc.offset, loc.len), loc.len);
            return cached;
        }
        const index: usize = @intCast(loc.stream_id);
        if (index >= self.streams.len) return error.InvalidPageIndex;
        const member = if (self.original_bzip2) |*original| blk: {
            const bridge = original.bridge() orelse return error.MissingBzip2Bridge;
            const frame = bridge.frames[index];
            break :blk try original.readAlloc(self.cache_allocator, frame[0], @intCast(frame[1]));
        } else if (self.kind == .multistream_zstd)
            try decompressZstdMemberAllocLimited(self.io, self.cache_allocator, &self.file, self.streams[index], self.member_output_limit)
        else
            try decompressMemberAlloc(self.io, self.cache_allocator, &self.file, self.streams[index]);
        errdefer self.cache_allocator.free(member);
        if (loc.offset > member.len or loc.len > member.len - loc.offset) return error.InvalidPageIndex;
        const out = try allocator.dupe(u8, member[loc.offset .. loc.offset + loc.len]);
        errdefer allocator.free(out);
        if (member.len <= member_cache_max_bytes) {
            try self.cacheMember(loc.stream_id, member);
        } else {
            self.cache_allocator.free(member);
        }
        return out;
    }

    pub fn readAlloc(self: *SourceReader, allocator: std.mem.Allocator, source: PageSource) ![]const u8 {
        self.read_mutex.lockUncancelable(self.io);
        defer self.read_mutex.unlock(self.io);
        // Every return owns its bytes in the caller allocator before unlocking;
        // another reader may immediately evict the decompressed cache member.
        return switch (source) {
            .raw_xml => |loc| blk: {
                if (self.original_bzip2) |*original| break :blk try original.readAlloc(allocator, loc.offset, loc.len);
                if (loc.len == 0) break :blk "";
                const out = try allocator.alloc(u8, loc.len);
                errdefer allocator.free(out);
                if (try self.file.readPositionalAll(self.io, out, loc.offset) != out.len) return error.TruncatedDump;
                break :blk out;
            },
            .multistream_bz2, .multistream_zstd => |loc| if (loc.len == 0) "" else try self.readCompressedAlloc(allocator, loc),
        };
    }
};

fn pageIndexTitle(kind: PageIndexKind, line: []const u8) ![]const u8 {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const skips: usize = if (isMultistream(kind)) 3 else 2;
    for (0..skips) |_| _ = fields.next() orelse return error.InvalidPageIndex;
    const title = fields.next() orelse return error.InvalidPageIndex;
    if (title.len == 0) return error.InvalidPageIndex;
    return title;
}

fn pageIndexLineAt(bytes: []const u8, ref: u64) ![]const u8 {
    const start = pageRowRefOffset(ref);
    if (start >= bytes.len) return error.InvalidPageIndex;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
    return bytes[start..end];
}

fn titleIndexCapacity(row_count: usize) !usize {
    const wanted = std.math.mul(usize, row_count, 3) catch return error.PageTitleIndexTooLarge;
    const minimum = @max(@as(usize, 8), (wanted + 1) / 2);
    return std.math.ceilPowerOfTwo(usize, minimum) catch return error.PageTitleIndexTooLarge;
}

fn titleIndexEntry(table: []u8, slot: usize) []u8 {
    const start = slot * page_title_index_entry_len;
    return table[start .. start + page_title_index_entry_len];
}

fn titleIndexEntryConst(table: []const u8, slot: usize) []const u8 {
    const start = slot * page_title_index_entry_len;
    return table[start .. start + page_title_index_entry_len];
}

const ReadOnlyMap = struct {
    bytes: []align(std.heap.page_size_min) const u8,

    fn open(io: std.Io, path: []const u8) !ReadOnlyMap {
        var file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const len = std.math.cast(usize, (try file.stat(io)).size) orelse return error.FileTooBig;
        if (len == 0) return .{ .bytes = &.{} };
        return .{ .bytes = try std.posix.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0) };
    }

    fn deinit(self: *ReadOnlyMap) void {
        if (self.bytes.len != 0) std.posix.munmap(self.bytes);
        self.bytes = &.{};
    }
};

pub const PageTitleIndex = struct {
    bytes: []const u8,
    kind: PageIndexKind,
    capacity: usize,
    row_count: usize,
    unique_count: usize,
    page_index_size: usize,

    pub fn init(bytes: []const u8) !PageTitleIndex {
        return initSized(bytes, bytes.len);
    }

    fn initSized(bytes: []const u8, logical_size: usize) !PageTitleIndex {
        if (bytes.len < page_title_index_header_len or !std.mem.eql(u8, bytes[0..8], page_title_index_magic))
            return error.InvalidPageTitleIndex;
        const kind_raw = std.mem.readInt(u64, bytes[8..16], .little);
        const kind: PageIndexKind = switch (kind_raw) {
            0 => .raw_xml,
            1 => .multistream_bz2,
            2 => .multistream_zstd,
            else => return error.InvalidPageTitleIndex,
        };
        const capacity64 = std.mem.readInt(u64, bytes[16..24], .little);
        const row_count64 = std.mem.readInt(u64, bytes[24..32], .little);
        const unique_count64 = std.mem.readInt(u64, bytes[32..40], .little);
        const page_index_size64 = std.mem.readInt(u64, bytes[40..48], .little);
        const capacity = std.math.cast(usize, capacity64) orelse return error.InvalidPageTitleIndex;
        const row_count = std.math.cast(usize, row_count64) orelse return error.InvalidPageTitleIndex;
        const unique_count = std.math.cast(usize, unique_count64) orelse return error.InvalidPageTitleIndex;
        const page_index_size = std.math.cast(usize, page_index_size64) orelse return error.InvalidPageTitleIndex;
        if (capacity < 8 or !std.math.isPowerOfTwo(capacity) or unique_count > row_count or unique_count > capacity)
            return error.InvalidPageTitleIndex;
        const table_bytes = std.math.mul(usize, capacity, page_title_index_entry_len) catch return error.InvalidPageTitleIndex;
        if (logical_size != page_title_index_header_len + table_bytes) return error.InvalidPageTitleIndex;
        return .{
            .bytes = bytes,
            .kind = kind,
            .capacity = capacity,
            .row_count = row_count,
            .unique_count = unique_count,
            .page_index_size = page_index_size,
        };
    }

    pub fn lookup(self: PageTitleIndex, page_index: []const u8, title: []const u8) !?u64 {
        if (page_index.len != self.page_index_size or pageIndexKind(page_index) != self.kind)
            return error.PageTitleIndexMismatch;
        const hash = std.hash.Wyhash.hash(0, title);
        const table = self.bytes[page_title_index_header_len..];
        var slot: usize = @intCast(hash & @as(u64, @intCast(self.capacity - 1)));
        for (0..self.capacity) |_| {
            const entry = titleIndexEntryConst(table, slot);
            const ref_plus_one = std.mem.readInt(u64, entry[8..16], .little);
            if (ref_plus_one == 0) return null;
            if (std.mem.readInt(u64, entry[0..8], .little) == hash) {
                const ref = ref_plus_one - 1;
                const indexed_title = try pageIndexTitle(self.kind, try pageIndexLineAt(page_index, ref));
                if (std.mem.eql(u8, indexed_title, title)) return ref;
            }
            slot = (slot + 1) & (self.capacity - 1);
        }
        return error.InvalidPageTitleIndex;
    }
};

pub fn buildPageTitleIndex(
    io: std.Io,
    allocator: std.mem.Allocator,
    page_index_path: []const u8,
    output_path: []const u8,
) !void {
    return buildPageTitleIndexCounted(io, allocator, page_index_path, output_path, null);
}

pub fn buildPageTitleIndexCounted(
    io: std.Io,
    allocator: std.mem.Allocator,
    page_index_path: []const u8,
    output_path: []const u8,
    emitted_rows: ?usize,
) !void {
    var mapped = try ReadOnlyMap.open(io, page_index_path);
    defer mapped.deinit();
    if (mapped.bytes.len == 0) return error.InvalidPageIndex;
    const kind = pageIndexKind(mapped.bytes);
    const row_count = emitted_rows orelse count: {
        var rows: usize = 0;
        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len != 0 and line[0] != '#') rows += 1;
        }
        break :count rows;
    };
    const capacity = try titleIndexCapacity(row_count);
    const table_len = std.math.mul(usize, capacity, page_title_index_entry_len) catch return error.PageTitleIndexTooLarge;
    const total_len = std.math.add(usize, page_title_index_header_len, table_len) catch return error.PageTitleIndexTooLarge;
    _ = allocator; // The table uses one anonymous mapping, not the caller's heap.

    var out_file = try std.Io.Dir.cwd().createFile(io, output_path, .{ .read = true, .truncate = true });
    defer out_file.close(io);
    errdefer std.Io.Dir.cwd().deleteFile(io, output_path) catch {};
    var mapped_out = try std.posix.mmap(null, total_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    var mapped_active = true;
    defer if (mapped_active) std.posix.munmap(mapped_out);
    // Anonymous pages are zero-filled, including unused slots and header padding.
    const table = mapped_out[page_title_index_header_len..];

    var unique_count: usize = 0;
    var ordinal: usize = 0;
    var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const title = try pageIndexTitle(kind, line);
        const base = @intFromPtr(mapped.bytes.ptr);
        const ptr = @intFromPtr(line.ptr);
        if (ptr < base) return error.InvalidPageIndex;
        const ref = try packPageRowRef(ptr - base, ordinal);
        ordinal += 1;
        const hash = std.hash.Wyhash.hash(0, title);
        var slot: usize = @intCast(hash & @as(u64, @intCast(capacity - 1)));
        var placed = false;
        for (0..capacity) |_| {
            const entry = titleIndexEntry(table, slot);
            const ref_plus_one = std.mem.readInt(u64, entry[8..16], .little);
            if (ref_plus_one == 0) {
                std.mem.writeInt(u64, entry[0..8], hash, .little);
                std.mem.writeInt(u64, entry[8..16], ref + 1, .little);
                unique_count += 1;
                placed = true;
                break;
            }
            if (std.mem.readInt(u64, entry[0..8], .little) == hash) {
                const old_ref = ref_plus_one - 1;
                const old_title = try pageIndexTitle(kind, try pageIndexLineAt(mapped.bytes, old_ref));
                if (std.mem.eql(u8, old_title, title)) {
                    std.mem.writeInt(u64, entry[8..16], ref + 1, .little);
                    placed = true;
                    break;
                }
            }
            slot = (slot + 1) & (capacity - 1);
        }
        if (!placed) return error.PageTitleIndexFull;
    }
    if (ordinal != row_count) return error.InvalidPageIndex;

    const header = mapped_out[0..page_title_index_header_len];
    @memcpy(header[0..8], page_title_index_magic);
    std.mem.writeInt(u64, header[8..16], @backingInt(kind), .little);
    std.mem.writeInt(u64, header[16..24], @intCast(capacity), .little);
    std.mem.writeInt(u64, header[24..32], @intCast(row_count), .little);
    std.mem.writeInt(u64, header[32..40], @intCast(unique_count), .little);
    std.mem.writeInt(u64, header[40..48], @intCast(mapped.bytes.len), .little);
    // Keep random probes in memory, then write the unchanged representation once.
    try out_file.writeStreamingAll(io, mapped_out);
    std.posix.munmap(mapped_out);
    mapped_active = false;
    try out_file.sync(io);
}

test "specialized page parser extracts Wikimedia page fields without a DOM" {
    const xml = "<page><title>A&amp;B</title><ns>0</ns><id>7</id><redirect title=\"C&amp;D\"/><revision><id>70</id><timestamp>2026-09-01T00:00:00Z</timestamp><contributor><username>Alice</username></contributor><model>wikitext</model><format>text/x-wiki</format><text bytes=\"20\" xml:space=\"preserve\">==English==&amp;x</text></revision></page>";
    const page = try parsePage(xml);
    try std.testing.expectEqualStrings("A&amp;B", page.title_raw.?);
    try std.testing.expectEqualStrings("0", page.ns_raw.?);
    try std.testing.expectEqualStrings("7", page.page_id_raw.?);
    try std.testing.expectEqualStrings("70", page.revision_id_raw.?);
    try std.testing.expectEqualStrings("Alice", page.revision_user_raw.?);
    try std.testing.expectEqualStrings("C&amp;D", page.redirect_raw.?);
    try std.testing.expectEqualStrings("wikitext", page.model_raw.?);
    try std.testing.expectEqualStrings("text/x-wiki", page.format_raw.?);
    try std.testing.expectEqualStrings("==English==&amp;x", page.text_raw.?);
}

test "specialized page parser handles ip contributors and self-closing text" {
    const xml = "<page><title>X</title><ns>10</ns><id>8</id><revision><id>80</id><timestamp>2026-09-01T00:00:01Z</timestamp><contributor><ip>192.0.2.1</ip></contributor><model>wikitext</model><format>text/x-wiki</format><text bytes=\"0\" /></revision></page>";
    const page = try parsePage(xml);
    try std.testing.expectEqualStrings("192.0.2.1", page.revision_user_raw.?);
    try std.testing.expect(page.text_raw != null);
    try std.testing.expectEqualStrings("", page.text_raw.?);
}

test "index source is the stored main slot rather than withheld text or extra content" {
    const begin = "<page><title>word</title><ns>0</ns><id>7</id><revision><id>8</id><timestamp>T</timestamp>";
    const main = "<model>wikitext</model><format>text/x-wiki</format>";
    const extra = "<content><role>side</role><model>json</model><format>application/json</format><text>auxiliary</text></content>";
    const end = "</revision></page>";
    for ([_][]const u8{
        begin ++ main ++ "<text deleted='deleted'/>" ++ end,
        begin ++ main ++ "<text bytes='17' location='tt:7'/>" ++ end,
        begin ++ main ++ "<text deleted='deleted'>hidden</text>" ++ end,
        begin ++ main ++ extra ++ end,
    }) |xml| try std.testing.expect((try parsePage(xml)).text_raw == null);

    const stored = try parsePage(begin ++ extra ++ main ++ "<text>é&amp;</text>" ++ extra ++ end);
    try std.testing.expectEqualStrings("wikitext", stored.model_raw.?);
    try std.testing.expectEqualStrings("text/x-wiki", stored.format_raw.?);
    try std.testing.expectEqualStrings("é&amp;", stored.text_raw.?);
    const legacy = try parsePage(begin ++ "<model>wikitext</model><text>legacy</text>" ++ extra ++ end);
    try std.testing.expect(legacy.format_raw == null);
    try std.testing.expectEqualStrings("legacy", legacy.text_raw.?);
    const empty = try parsePage(begin ++ main ++ "<text bytes='0'/>" ++ extra ++ end);
    try std.testing.expectEqualStrings("", empty.text_raw.?);
    try std.testing.expectError(error.InvalidPageXml, parsePage(begin ++ extra ++ end));
}

test "page index parser accepts legacy raw and compressed v2 rows" {
    const raw = try parsePageIndexLine(.raw_xml, "12\t3\tcat\t\t7\t70\t2026-09-01T00:00:00Z\tA\twikitext\t0\t1\t0");
    try std.testing.expectEqual(@as(u64, 12), raw.source.raw_xml.offset);
    const compressed = try parsePageIndexLine(.multistream_bz2, "4\t120\t3\tcat\t\t7\t70\t2026-09-01T00:00:00Z\tA\twikitext\t0\t1\t0");
    try std.testing.expectEqual(@as(u32, 4), compressed.source.multistream_bz2.stream_id);
    try std.testing.expectEqual(@as(usize, 120), compressed.source.multistream_bz2.offset);
}

test "source availability and XML decode flags must agree with raw and in-stream extents" {
    const fields = "\tword\t\t7\t70\t2026-10-01T00:00:00Z\tA\twikitext\t0\t";
    inline for (.{ PageIndexKind.raw_xml, PageIndexKind.multistream_bz2, PageIndexKind.multistream_zstd }) |kind| {
        const offset = if (kind == .raw_xml) "12\t" else "2\t12\t";
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, offset ++ "4" ++ fields ++ "0\t0"));
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, offset ++ "0" ++ fields ++ "1\t1"));
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, offset ++ "0" ++ fields ++ "0\t1"));
        try std.testing.expect(!(try parsePageIndexLine(kind, offset ++ "0" ++ fields ++ "0\t0")).has_source);
        try std.testing.expect((try parsePageIndexLine(kind, offset ++ "0" ++ fields ++ "1\t0")).has_source);
        try std.testing.expect((try parsePageIndexLine(kind, offset ++ "5" ++ fields ++ "1\t1")).source_needs_decode);
    }
}

test "page title index keeps latest duplicate row and supports mmap lookup" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const page_index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(page_index_path);
    const title_index_path = try std.fs.path.join(a, &.{ root, page_title_index_filename });
    defer a.free(title_index_path);
    const page_index = page_index_v2_header ++ "\n" ++
        "0\t0\t1\tcat\t\t1\t11\t2026-09-01T00:00:00Z\tA\twikitext\t0\t1\t0\n" ++
        "0\t1\t1\tdog\t\t2\t22\t2026-09-01T00:00:01Z\tB\twikitext\t0\t1\t0\n" ++
        "0\t2\t1\tcat\t\t3\t33\t2026-09-01T00:00:02Z\tC\twikitext\t0\t1\t0\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = page_index_path, .data = page_index });
    try buildPageTitleIndex(io, a, page_index_path, title_index_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, title_index_path, a, .limited(4096));
    defer a.free(bytes);
    const index = try PageTitleIndex.init(bytes);
    try std.testing.expectEqual(@as(usize, 3), index.row_count);
    try std.testing.expectEqual(@as(usize, 2), index.unique_count);
    const cat_ref = (try index.lookup(page_index, "cat")).?;
    const dog_ref = (try index.lookup(page_index, "dog")).?;
    try std.testing.expectEqual(@as(usize, 2), pageRowRefOrdinal(cat_ref));
    try std.testing.expectEqual(@as(usize, 1), pageRowRefOrdinal(dog_ref));
    try std.testing.expect((try index.lookup(page_index, "fox")) == null);
}

extern fn ZSTD_compressBound(src_size: usize) usize;
extern fn ZSTD_compress(dst: [*]u8, dst_capacity: usize, src: [*]const u8, src_size: usize, compression_level: c_int) usize;

fn testCompressZstdAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, ZSTD_compressBound(input.len));
    errdefer allocator.free(out);
    const len = ZSTD_compress(out.ptr, out.len, input.ptr, input.len, 1);
    if (ZSTD_isError(len) != 0) return error.TestZstdCompressFailed;
    return allocator.realloc(out, len);
}

fn testDecompressZstdBytes(allocator: std.mem.Allocator, compressed: []const u8, span: StreamSpan) ![]u8 {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const path = try std.fs.path.join(a, &.{ root, "member.zst" });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = compressed });
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    return decompressZstdMemberAlloc(io, allocator, &file, span);
}

test "zstd member reads exact offset and rejects trailing, truncated and corrupt frames" {
    const a = std.testing.allocator;
    const compressed = try testCompressZstdAlloc(a, "<page>hello</page>");
    defer a.free(compressed);
    const padded = try std.mem.concat(a, u8, &.{ "prefix", compressed, "suffix" });
    defer a.free(padded);
    const decoded = try testDecompressZstdBytes(a, padded, .{ .offset = "prefix".len, .len = compressed.len });
    defer a.free(decoded);
    try std.testing.expectEqualStrings("<page>hello</page>", decoded);
    const trailing = try std.mem.concat(a, u8, &.{ compressed, compressed });
    defer a.free(trailing);
    try std.testing.expectError(error.InvalidZstdMember, testDecompressZstdBytes(a, trailing, .{ .offset = 0, .len = trailing.len }));
    try std.testing.expectError(error.TruncatedDump, testDecompressZstdBytes(a, compressed[0 .. compressed.len - 1], .{ .offset = 0, .len = compressed.len }));
    try std.testing.expectError(error.InvalidZstdMember, testDecompressZstdBytes(a, compressed, .{ .offset = 0, .len = compressed.len - 1 }));
    const corrupted = try a.dupe(u8, compressed);
    defer a.free(corrupted);
    corrupted[0] = 0;
    try std.testing.expectError(error.InvalidZstdMember, testDecompressZstdBytes(a, corrupted, .{ .offset = 0, .len = corrupted.len }));
    const skippable = "\x50\x2a\x4d\x18\x00\x00\x00\x00";
    try std.testing.expectError(error.InvalidZstdMember, testDecompressZstdBytes(a, skippable, .{ .offset = 0, .len = skippable.len }));
}

test "zstd stream ids preserve independent member offsets for source reads" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const first = try testCompressZstdAlloc(a, "<page>alpha</page>");
    defer a.free(first);
    const second = try testCompressZstdAlloc(a, "<page>beta</page>");
    defer a.free(second);
    const frames = try std.mem.concat(a, u8, &.{ first, second });
    defer a.free(frames);
    const table = try std.fmt.allocPrint(a, "{s}\n0\t0\t{d}\n1\t{d}\t{d}\n", .{ stream_index_header, first.len, first.len, second.len });
    defer a.free(table);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const dump_path = try std.fs.path.join(a, &.{ root, "pages.xml.zst" });
    defer a.free(dump_path);
    const table_path = try std.fs.path.join(a, &.{ root, "dump-streams.tsv" });
    defer a.free(table_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = frames });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = table_path, .data = table });
    var reader = try SourceReader.open(io, a, a, dump_path, .multistream_zstd, table_path);
    defer reader.deinit();
    const beta = try reader.readAlloc(a, .{ .multistream_zstd = .{ .stream_id = 1, .offset = "<page>".len, .len = 4 } });
    defer a.free(beta);
    try std.testing.expectEqualStrings("beta", beta);
    const alpha = try reader.readAlloc(a, .{ .multistream_zstd = .{ .stream_id = 0, .offset = "<page>".len, .len = 5 } });
    defer a.free(alpha);
    try std.testing.expectEqualStrings("alpha", alpha);
    try std.testing.expectEqual(@as(usize, 2), reader.cache.count());
}

test "zstd page index keeps compressed location and old bzip2 kind" {
    const line = "4\t120\t3\tcat\t\t7\t70\t2026-09-01T00:00:00Z\tA\twikitext\t0\t1\t0";
    try std.testing.expectEqual(PageIndexKind.multistream_bz2, pageIndexKind(page_index_v2_header ++ "\n"));
    try std.testing.expectEqual(PageIndexKind.multistream_zstd, pageIndexKind(page_index_v3_header ++ "\n"));
    const indexed = try parsePageIndexLine(.multistream_zstd, line);
    try std.testing.expectEqual(@as(u32, 4), indexed.source.multistream_zstd.stream_id);
    try std.testing.expectEqual(@as(usize, 120), indexed.source.multistream_zstd.offset);
    try std.testing.expectEqual(@as(usize, 3), sourceLen(indexed.source));
}

extern fn BZ2_bzBuffToBuffCompress(
    dest: [*]u8,
    dest_len: *c_uint,
    source: [*]const u8,
    source_len: c_uint,
    block_size_100k: c_int,
    verbosity: c_int,
    work_factor: c_int,
) c_int;

fn testCompressAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const capacity = input.len + input.len / 100 + 601;
    const out = try allocator.alloc(u8, capacity);
    errdefer allocator.free(out);
    var len: c_uint = @intCast(out.len);
    if (BZ2_bzBuffToBuffCompress(out.ptr, &len, input.ptr, @intCast(input.len), 9, 0, 30) != BZ_OK)
        return error.TestBzip2CompressFailed;
    return allocator.realloc(out, @intCast(len));
}

fn testDecompressBytes(allocator: std.mem.Allocator, compressed: []const u8, span: StreamSpan, limit: usize) ![]u8 {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const path = try std.fs.path.join(a, &.{ root, "member.bz2" });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = compressed });
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    return decompressMemberLimitedAlloc(io, allocator, &file, span, limit);
}

fn testMemberAllocationFailures(allocator: std.mem.Allocator, compressed: []const u8, expected: []const u8) !void {
    const decoded = try testDecompressBytes(allocator, compressed, .{ .offset = 0, .len = compressed.len }, max_member_uncompressed_bytes);
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, expected, decoded);
}

test "bzip2 member grows high ratio output and cleans up allocation failures" {
    const a = std.testing.allocator;
    const input = try a.alloc(u8, 256 * 1024 + 17);
    defer a.free(input);
    @memset(input, 'x');
    input[input.len - 1] = 'y';
    const compressed = try testCompressAlloc(a, input);
    defer a.free(compressed);
    try std.testing.expect(compressed.len * 6 < 64 * 1024);
    try std.testing.checkAllAllocationFailures(a, testMemberAllocationFailures, .{ compressed, input });
}

test "bzip2 member reads multiple bounded input chunks at an exact offset" {
    const a = std.testing.allocator;
    const input = try a.alloc(u8, 192 * 1024);
    defer a.free(input);
    var random = std.Random.DefaultPrng.init(42);
    random.random().bytes(input);
    const compressed = try testCompressAlloc(a, input);
    defer a.free(compressed);
    try std.testing.expect(compressed.len > member_input_buffer_bytes * 2);
    const padded = try std.mem.concat(a, u8, &.{ "prefix", compressed, "suffix" });
    defer a.free(padded);
    const decoded = try testDecompressBytes(a, padded, .{ .offset = "prefix".len, .len = compressed.len }, input.len);
    defer a.free(decoded);
    try std.testing.expectEqualSlices(u8, input, decoded);
}

test "bzip2 member accepts exact output cap and empty output but rejects overflow" {
    const a = std.testing.allocator;
    const input = try a.alloc(u8, 64 * 1024);
    defer a.free(input);
    @memset(input, 'a');
    const compressed = try testCompressAlloc(a, input);
    defer a.free(compressed);
    const span: StreamSpan = .{ .offset = 0, .len = compressed.len };
    const decoded = try testDecompressBytes(a, compressed, span, input.len);
    defer a.free(decoded);
    try std.testing.expectEqualSlices(u8, input, decoded);
    try std.testing.expectError(error.Bzip2MemberTooLarge, testDecompressBytes(a, compressed, span, input.len - 1));
    try std.testing.expectError(error.Bzip2MemberTooLarge, testDecompressBytes(a, compressed, span, 0));
    const empty_compressed = try testCompressAlloc(a, "");
    defer a.free(empty_compressed);
    const empty = try testDecompressBytes(a, empty_compressed, .{ .offset = 0, .len = empty_compressed.len }, 0);
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "bzip2 member rejects truncated corrupt and trailing input" {
    const a = std.testing.allocator;
    const compressed = try testCompressAlloc(a, "member payload");
    defer a.free(compressed);
    const span: StreamSpan = .{ .offset = 0, .len = compressed.len };
    try std.testing.expectError(error.TruncatedDump, testDecompressBytes(a, compressed[0 .. compressed.len - 1], span, 1024));
    try std.testing.expectError(error.TruncatedDump, testDecompressBytes(a, compressed, .{ .offset = 0, .len = compressed.len - 1 }, 1024));
    const concatenated = try std.mem.concat(a, u8, &.{ compressed, compressed });
    defer a.free(concatenated);
    const decoded = try testDecompressBytes(a, concatenated, .{ .offset = 0, .len = concatenated.len }, 1024);
    defer a.free(decoded);
    try std.testing.expectEqualStrings("member payloadmember payload", decoded);
    try std.testing.expectError(error.InvalidBzip2Member, testDecompressBytes(a, concatenated, .{ .offset = 0, .len = compressed.len + 1 }, 1024));
    const garbage = try std.mem.concat(a, u8, &.{ compressed, "junk" });
    defer a.free(garbage);
    try std.testing.expectError(error.InvalidBzip2Member, testDecompressBytes(a, garbage, .{ .offset = 0, .len = garbage.len }, 1024));
    // The block CRC follows the four-byte header and six-byte block marker.
    compressed[10] ^= 1;
    try std.testing.expectError(error.Bzip2DecompressFailed, testDecompressBytes(a, compressed, span, 1024));
}

test "bzip2 member rejects invalid headers and span bounds before reading" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.CompressedMemberTooLarge, testDecompressBytes(a, "", .{ .offset = 0, .len = 0 }, 1024));
    try std.testing.expectError(error.CompressedMemberTooLarge, testDecompressBytes(a, "", .{ .offset = 0, .len = @as(u64, std.math.maxInt(c_uint)) + 1 }, 1024));
    try std.testing.expectError(error.InvalidBzip2Member, testDecompressBytes(a, "", .{ .offset = std.math.maxInt(u64) - 2, .len = 4 }, 1024));
    try std.testing.expectError(error.InvalidBzip2Member, testDecompressBytes(a, "BZh", .{ .offset = 0, .len = 3 }, 1024));
    for ([_][]const u8{ "BZh0", "BZh:", "junk" }) |invalid| {
        try std.testing.expectError(error.InvalidBzip2Member, testDecompressBytes(a, invalid, .{ .offset = 0, .len = invalid.len }, 1024));
    }
}

test "page title index collision preserves latest duplicate and packed row references" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const page_index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(page_index_path);
    const output_path = try std.fs.path.join(a, &.{ root, page_title_index_filename });
    defer a.free(output_path);

    // Nine fixed titles guarantee a same-slot collision in this eight-slot fixture.
    // Select the fixture using the public hash; the reader supplies the test oracle.
    const titles = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota" };
    const collision: [2][]const u8 = found: {
        for (titles, 0..) |first, i| {
            for (titles[i + 1 ..]) |second| {
                if ((std.hash.Wyhash.hash(0, first) & 7) == (std.hash.Wyhash.hash(0, second) & 7))
                    break :found .{ first, second };
            }
        }
        return error.TestExpectedHashCollision;
    };
    const page_index = try std.fmt.allocPrint(a, "{s}\n" ++
        "0\t0\t1\t{s}\t\t1\t11\t2026-09-01T00:00:00Z\tA\twikitext\t0\t1\t0\n" ++
        "0\t1\t1\t{s}\t\t2\t22\t2026-09-01T00:00:01Z\tB\twikitext\t0\t1\t0\n" ++
        "0\t2\t1\t{s}\t\t3\t33\t2026-09-01T00:00:02Z\tC\twikitext\t0\t1\t0\n", .{ page_index_v3_header, collision[0], collision[1], collision[0] });
    defer a.free(page_index);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = page_index_path, .data = page_index });
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try buildPageTitleIndex(io, failing.allocator(), page_index_path, output_path);
    try std.testing.expect(!failing.has_induced_failure);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, output_path, a, .limited(4096));
    defer a.free(bytes);
    for ([_]usize{ 2, 4 }) |incorrect_count| {
        try std.testing.expectError(error.InvalidPageIndex, buildPageTitleIndexCounted(io, a, page_index_path, output_path, incorrect_count));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, output_path, .{}));
    }
    try buildPageTitleIndexCounted(io, a, page_index_path, output_path, 3);
    const counted = try std.Io.Dir.cwd().readFileAlloc(io, output_path, a, .limited(4096));
    defer a.free(counted);
    try std.testing.expectEqualSlices(u8, bytes, counted);
    const index = try PageTitleIndex.init(bytes);
    try std.testing.expectEqual(PageIndexKind.multistream_zstd, index.kind);
    try std.testing.expectEqual(@as(usize, 8), index.capacity);
    try std.testing.expectEqual(@as(usize, 3), index.row_count);
    try std.testing.expectEqual(@as(usize, 2), index.unique_count);
    try std.testing.expectEqual(@as(usize, 64 + 8 * 16), bytes.len);
    const zero_padding: [16]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &zero_padding, bytes[48..64]);
    const latest = (try index.lookup(page_index, collision[0])).?;
    const other = (try index.lookup(page_index, collision[1])).?;
    try std.testing.expectEqual(@as(usize, 2), pageRowRefOrdinal(latest));
    try std.testing.expectEqual(@as(usize, 1), pageRowRefOrdinal(other));
    try std.testing.expectEqual(std.mem.indexOf(u8, page_index, "0\t2\t1\t").?, pageRowRefOffset(latest));
    try std.testing.expectEqual(std.mem.indexOf(u8, page_index, "0\t1\t1\t").?, pageRowRefOffset(other));
    try std.testing.expect((try index.lookup(page_index, "absent-title")) == null);
}

test "page title index construction does not allocate the hash table on heap" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const page_index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(page_index_path);
    const output_path = try std.fs.path.join(a, &.{ root, page_title_index_filename });
    defer a.free(output_path);
    const page_index = page_index_v2_header ++ "\n" ++
        "0\t0\t1\tcat\t\t1\t11\t2026-09-01T00:00:00Z\tA\twikitext\t0\t1\t0\n" ++
        "0\t1\t1\tdog\t\t2\t22\t2026-09-01T00:00:01Z\tB\twikitext\t0\t1\t0\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = page_index_path, .data = page_index });
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try buildPageTitleIndex(io, failing.allocator(), page_index_path, output_path);
    try std.testing.expect(!failing.has_induced_failure);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, output_path, a, .limited(4096));
    defer a.free(bytes);
    const index = try PageTitleIndex.init(bytes);
    try std.testing.expectEqual(@as(usize, 2), index.row_count);
}

test "multistream offsets and source reads stay compressed" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const header = try testCompressAlloc(a, "<mediawiki>");
    defer a.free(header);
    const page_a_xml = "<page><title>A</title><ns>0</ns><id>1</id><revision><id>11</id><timestamp>2026-09-01T00:00:00Z</timestamp><contributor><username>X</username></contributor><model>wikitext</model><format>text/x-wiki</format><text>hello&amp;</text></revision></page>";
    const page_b_xml = "<page><title>B</title><ns>0</ns><id>2</id><revision><id>22</id><timestamp>2026-09-01T00:00:01Z</timestamp><contributor><username>Y</username></contributor><model>wikitext</model><format>text/x-wiki</format><text>world</text></revision></page>";
    const member_a = try testCompressAlloc(a, page_a_xml);
    defer a.free(member_a);
    const member_b = try testCompressAlloc(a, page_b_xml);
    defer a.free(member_b);

    const offset_a = header.len;
    const offset_b = header.len + member_a.len;
    const index_text = try std.fmt.allocPrint(a, "{d}:1:A\n{d}:2:B\n", .{ offset_a, offset_b });
    defer a.free(index_text);
    const index_bz2 = try testCompressAlloc(a, index_text);
    defer a.free(index_bz2);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const dump_path = try std.fs.path.join(a, &.{ root, "sample-multistream.xml.bz2" });
    defer a.free(dump_path);
    const index_path = try std.fs.path.join(a, &.{ root, "sample-multistream-index.txt.bz2" });
    defer a.free(index_path);
    const streams_path = try std.fs.path.join(a, &.{ root, "dump-streams.tsv" });
    defer a.free(streams_path);

    var dump_bytes: std.ArrayList(u8) = .empty;
    defer dump_bytes.deinit(a);
    try dump_bytes.appendSlice(a, header);
    try dump_bytes.appendSlice(a, member_a);
    try dump_bytes.appendSlice(a, member_b);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = dump_bytes.items });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = index_bz2 });

    var streams = try StreamIterator.open(io, a, dump_path, index_path);
    defer streams.close();
    const first = (try streams.next()).?;
    const second = (try streams.next()).?;
    try std.testing.expectEqual(@as(u64, @intCast(offset_a)), first.span.offset);
    try std.testing.expectEqual(@as(u64, @intCast(member_a.len)), first.span.len);
    try std.testing.expectEqual(@as(u64, @intCast(offset_b)), second.span.offset);
    try std.testing.expectEqual(@as(u64, @intCast(member_b.len)), second.span.len);
    try std.testing.expect((try streams.next()) == null);

    const table = try std.fmt.allocPrint(a, "{s}\n0\t{d}\t{d}\n1\t{d}\t{d}\n", .{
        stream_index_header,
        offset_a,
        member_a.len,
        offset_b,
        member_b.len,
    });
    defer a.free(table);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = streams_path, .data = table });

    const source_start = std.mem.indexOf(u8, page_a_xml, "hello&amp;").?;
    var metadata_arena = std.heap.ArenaAllocator.init(a);
    defer metadata_arena.deinit();
    var reader = try SourceReader.open(io, metadata_arena.allocator(), a, dump_path, .multistream_bz2, streams_path);
    defer reader.deinit();
    const raw = try reader.readAlloc(a, .{ .multistream_bz2 = .{
        .stream_id = 0,
        .offset = source_start,
        .len = "hello&amp;".len,
    } });
    defer a.free(raw);
    try std.testing.expectEqualStrings("hello&amp;", raw);
}

test "concurrent source reads copy before shared member eviction" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const F = struct {
        const count = 132;
        const Task = struct {
            reader: *SourceReader,
            start: usize,
            failure: ?anyerror = null,
            fn run(self: *@This()) void {
                self.check() catch |err| { self.failure = err; };
            }
            fn check(self: *@This()) !void {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                for (0..count) |step| {
                    const id = (self.start + step) % count;
                    const expected = try std.fmt.allocPrint(arena.allocator(), "member-{d}", .{id});
                    const value = try self.reader.readAlloc(arena.allocator(), .{ .multistream_zstd = .{ .stream_id = @intCast(id), .offset = 6, .len = expected.len } });
                    try std.testing.expectEqualStrings(expected, value);
                }
            }
        };
    };
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(a);
    var table: std.ArrayList(u8) = .empty;
    defer table.deinit(a);
    try table.appendSlice(a, stream_index_header ++ "\n");
    for (0..F.count) |id| {
        const raw = try std.fmt.allocPrint(a, "<page>member-{d}</page>", .{id});
        defer a.free(raw);
        const compressed = try testCompressZstdAlloc(a, raw);
        defer a.free(compressed);
        const row = try std.fmt.allocPrint(a, "{d}\t{d}\t{d}\n", .{ id, frames.items.len, compressed.len });
        defer a.free(row);
        try table.appendSlice(a, row);
        try frames.appendSlice(a, compressed);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "pages.xml.zst" });
    defer a.free(dump_path);
    const table_path = try std.fs.path.join(a, &.{ root, "dump-streams.tsv" });
    defer a.free(table_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = frames.items });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = table_path, .data = table.items });
    var reader = try SourceReader.open(io, a, a, dump_path, .multistream_zstd, table_path);
    defer reader.deinit();
    const retained = try reader.readAlloc(a, .{ .multistream_zstd = .{ .stream_id = 0, .offset = 6, .len = 8 } });
    defer a.free(retained);
    var tasks = [_]F.Task{ .{ .reader = &reader, .start = 1 }, .{ .reader = &reader, .start = 67 } };
    var threads: [2]?std.Thread = @splat(null);
    defer for (&threads) |*thread| if (thread.*) |value| value.join();
    for (&tasks, 0..) |*task, i| threads[i] = try std.Thread.spawn(.{}, F.Task.run, .{task});
    for (&threads) |*thread| { thread.*.?.join(); thread.* = null; }
    for (tasks) |task| if (task.failure) |err| return err;
    // Force every cached member, including member zero, through real eviction.
    for (1..F.count) |id| {
        const expected = try std.fmt.allocPrint(a, "member-{d}", .{id});
        defer a.free(expected);
        const value = try reader.readAlloc(a, .{ .multistream_zstd = .{ .stream_id = @intCast(id), .offset = 6, .len = expected.len } });
        defer a.free(value);
        try std.testing.expectEqualStrings(expected, value);
    }
    try std.testing.expect(!reader.cache.contains(0));
    try std.testing.expect(reader.cache.count() <= 128);
    try std.testing.expectEqualStrings("member-0", retained);
}


test "bounded Zstd bytes reject oversized truncated trailing and skippable members" {
    const a = std.testing.allocator;
    const text = "original bounded metadata bytes\n";
    const frame = try testCompressZstdAlloc(a, text); defer a.free(frame);
    const decoded = try decompressZstdBytesAlloc(a, frame, text.len); defer a.free(decoded);
    try std.testing.expectEqualStrings(text, decoded);
    try std.testing.expectError(error.ZstdMemberTooLarge, decompressZstdBytesAlloc(a, frame, text.len - 1));
    try std.testing.expectError(error.InvalidZstdMember, decompressZstdBytesAlloc(a, frame[0 .. frame.len - 1], text.len));
    const trailing = try std.mem.concat(a, u8, &.{ frame, frame }); defer a.free(trailing);
    try std.testing.expectError(error.InvalidZstdMember, decompressZstdBytesAlloc(a, trailing, text.len));
    try std.testing.expectError(error.InvalidZstdMember, decompressZstdBytesAlloc(a, "\x50\x2a\x4d\x18\x00\x00\x00\x00", text.len));
}

const SizeExportTest = struct {
    const root = "<mediawiki xmlns=\"http://www.mediawiki.org/xml/export-0.11/\" version=\"0.11\">";
    const begin = "<page><title>É&amp;page</title><ns>0</ns><id>7</id><revision><id>70</id><timestamp>2026-10-01T00:00:00Z</timestamp>";
    const end = "</revision></page>";
    const content = "<model>wikitext</model><format>text/x-wiki</format>";
    const text = "<text bytes=\"3\" xml:space=\"preserve\">é&amp;</text>";
    fn document(a: std.mem.Allocator, header: []const u8, model: []const u8, text_tag: []const u8, extra: []const u8) ![]u8 {
        return std.mem.concat(a, u8, &.{ header, begin, model, text_tag, extra, end });
    }
};

test "export size requires explicit 0.11 single complete wikitext slot and preserves declared UTF8 size" {
    const a = std.testing.allocator;
    const T = SizeExportTest;
    const bytes = try T.document(a, T.root, T.content, T.text, ""); defer a.free(bytes);
    var pages: PageIterator = .{ .bytes = bytes };
    const page = (try pages.next()).?;
    try std.testing.expectEqual(@as(?u64, 3), page.revision_size);
    try std.testing.expectEqualStrings("é&amp;", page.text_raw.?);
    try std.testing.expect(page.text_raw.?.len != page.revision_size.?);
    const cases = [_]struct { header: []const u8 = T.root, model: []const u8 = T.content, text: []const u8 = T.text, extra: []const u8 = "" }{
        .{ .header = "" },
        .{ .header = "<mediawiki xmlns=\"http://www.mediawiki.org/xml/export-0.10/\" version=\"0.10\">" },
        .{ .header = "<mediawiki xmlns=\"http://www.mediawiki.org/xml/export-0.11/\" version=\"0.11\" version=\"0.10\">" },
        .{ .extra = "<content><role>extra-primary</role><model>wikitext</model><format>text/x-wiki</format><text bytes=\"7\" xml:space=\"preserve\">another</text></content>" },
        .{ .model = "<model>json</model><format>application/json</format>" },
        .{ .extra = "<text bytes=\"1\" xml:space=\"preserve\">x</text>" },
        .{ .extra = "<model>json</model>" },
        .{ .text = "<text bytes=\"3\" deleted=\"deleted\"/>" },
        .{ .text = "<text bytes=\"3\"/>" },
        .{ .text = "<text xml:space=\"preserve\">abc</text>" },
        .{ .text = "<text bytes=\"3\" xml:space=\"preserve\" location=\"tt:1\"/>" },
        .{ .text = "<text bytes=\"3\" xml:space=\"preserve\"/>" },
    };
    for (cases) |case| {
        const xml = try T.document(a, case.header, case.model, case.text, case.extra); defer a.free(xml);
        var input: PageIterator = .{ .bytes = xml };
        try std.testing.expectEqual(@as(?u64, null), (try input.next()).?.revision_size);
    }
    const empty = try T.document(a, T.root, T.content, "<text bytes=\"0\" xml:space=\"preserve\"/>", ""); defer a.free(empty);
    var zero: PageIterator = .{ .bytes = empty };
    try std.testing.expectEqual(@as(?u64, 0), (try zero.next()).?.revision_size);
}

test "an empty stored span cannot supply a positive export size in either XML spelling" {
    const a = std.testing.allocator;
    const T = SizeExportTest;
    inline for (.{ "/>", "></text>" }) |end| {
        const stub = try T.document(a, T.root, T.content, "<text bytes='7' xml:space='preserve'" ++ end, "");
        defer a.free(stub);
        var missing: PageIterator = .{ .bytes = stub };
        const unavailable = (try missing.next()).?;
        try std.testing.expect(unavailable.revision_size == null and unavailable.text_raw == null);

        const stored = try T.document(a, T.root, T.content, "<text bytes='0' xml:space='preserve'" ++ end, "");
        defer a.free(stored);
        var present: PageIterator = .{ .bytes = stored };
        const empty = (try present.next()).?;
        try std.testing.expectEqual(@as(?u64, 0), empty.revision_size);
        try std.testing.expectEqualStrings("", empty.text_raw.?);
    }
}

test "export size refuses duplicate malformed overflow metadata and resets schema between roots" {
    const a = std.testing.allocator;
    const T = SizeExportTest;
    for ([_][]const u8{
        "<text bytes=\"3\" bytes=\"4\" xml:space=\"preserve\">abc</text>",
        "<text bytes=\"03\" xml:space=\"preserve\">abc</text>",
        "<text bytes=\"-1\" xml:space=\"preserve\">abc</text>",
        "<text bytes=\"18446744073709551616\" xml:space=\"preserve\">abc</text>",
    }) |text| {
        const xml = try T.document(a, T.root, T.content, text, ""); defer a.free(xml);
        var input: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, input.next());
    }
    const first = try T.document(a, T.root, T.content, T.text, ""); defer a.free(first);
    const second = try T.document(a, "</mediawiki><mediawiki>", T.content, T.text, ""); defer a.free(second);
    const both = try std.mem.concat(a, u8, &.{first, second}); defer a.free(both);
    var input: PageIterator = .{ .bytes = both };
    try std.testing.expectEqual(@as(?u64, 3), (try input.next()).?.revision_size);
    try std.testing.expectEqual(@as(?u64, null), (try input.next()).?.revision_size);
}

test "page index numeric authority is optional explicit and rejects invalid proof columns" {
    const old = "0\t7\tÉ\t\t7\t70\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t1";
    try std.testing.expectEqual(@as(?u64, null), (try parsePageIndexLine(.raw_xml, old)).revision_size);
    try std.testing.expectEqual(@as(?u64, 3), (try parsePageIndexLine(.raw_xml, old ++ "\t" ++ revision_size_proof ++ "\t3")).revision_size);
    try std.testing.expectEqual(@as(?u64, 0), (try parsePageIndexLine(.raw_xml, old ++ "\t" ++ revision_size_proof ++ "\t0")).revision_size);
    inline for (.{ "\t3", "\tunknown\t3", "\t" ++ revision_size_proof, "\t" ++ revision_size_proof ++ "\t01", "\t" ++ revision_size_proof ++ "\t3\textra" }) |suffix| {
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(.raw_xml, old ++ suffix));
    }
}

test "export size counts exactly one XML escape layer and retains Writer line endings" {
    const a = std.testing.allocator;
    const T = SizeExportTest;
    const body = "é&amp;amp;\r\n&#x1F642;&#128578;&apos;&quot;&lt;&gt;&#13;";
    const decoded = "é&amp;\r\n🙂🙂'\"<>\r";
    for ([_]usize{ decoded.len, decoded.len + 1, decoded.len - 1, body.len }) |size| {
        const tag = try std.fmt.allocPrint(a, "<text bytes='{d}' xml:space='preserve'>{s}</text>", .{ size, body });
        defer a.free(tag);
        const xml = try T.document(a, T.root, T.content, tag, "");
        defer a.free(xml);
        var input: PageIterator = .{ .bytes = xml };
        if (size == decoded.len) {
            const page = (try input.next()).?;
            try std.testing.expectEqual(@as(?u64, decoded.len), page.revision_size);
            try std.testing.expectEqualStrings(body, page.text_raw.?);
        } else try std.testing.expectError(error.InvalidPageSizeMetadata, input.next());
    }
    for ([_][]const u8{ "&nbsp;", "&amp#91;", "&#x;", "&#X20;", "&#1_0;", "&#0;", "&#xD800;",
        "&#xFFFE;", "&#1114112;", "&amp", "<![CDATA[x]]>" }) |invalid| {
        try std.testing.expectError(error.InvalidPageSizeMetadata, xmlTextByteCount(invalid));
    }
    try std.testing.expectEqual(@as(usize, 1), try xmlTextByteCount("&#00000000000000000000000000065;"));
}

test "proved positive size requires a nonempty raw or compressed source extent" {
    const info = "\tword\t\t7\t70\tT\tU\twikitext\t0\t1\t";
    const proof = "\t" ++ revision_size_proof ++ "\t";
    inline for (.{ PageIndexKind.raw_xml, PageIndexKind.multistream_bz2, PageIndexKind.multistream_zstd }) |kind| {
        const start = if (kind == .raw_xml) "19\t" else "4\t19\t";
        const empty = start ++ "0" ++ info;
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, empty ++ "0" ++ proof ++ "3"));
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, empty ++ "1" ++ proof ++ "0"));
        try std.testing.expectEqual(@as(?u64, 0), (try parsePageIndexLine(kind, empty ++ "0" ++ proof ++ "0")).revision_size);
        try std.testing.expectEqual(@as(?u64, 3), (try parsePageIndexLine(kind, start ++ "7" ++ info ++ "1" ++ proof ++ "3")).revision_size);
        try std.testing.expect((try parsePageIndexLine(kind, empty ++ "0")).revision_size == null);
    }
}

test "one-byte export discrepancy retains only doubly checked text without size proof" {
    const T = SizeExportTest;
    const a = std.testing.allocator;
    const sha = "rh00g4byy6yikdelpzi42qj6hbjyige";
    const body = "é&amp;&#x1F642;";
    const proof = "<sha1>" ++ sha ++ "</sha1>";
    const tag = "<text bytes='6' xml:space='preserve' sha1='" ++ sha ++ "'>";
    for ([_][]const u8{ "6", "8" }) |size| {
        const text = try std.mem.concat(a, u8, &.{ "<text bytes='", size, "' xml:space='preserve' sha1='" ++ sha ++ "'>" ++ body ++ "</text>" });
        defer a.free(text);
        const xml = try T.document(a, T.root, T.content, text, proof);
        defer a.free(xml);
        var input: PageIterator = .{ .bytes = xml };
        const page = (try input.next()).?;
        try std.testing.expectEqualStrings(body, page.text_raw.?);
        try std.testing.expect(page.revision_size == null);
    }
    for ([_][]const u8{
        tag ++ body ++ "</text>",
        tag ++ body ++ "</text>" ++ proof ++ proof,
        tag ++ "é&amp;&#x1F643;</text>" ++ proof,
        tag ++ body ++ "</text><sha1>0000000000000000000000000000000</sha1>",
        "<text bytes='5' xml:space='preserve' sha1='" ++ sha ++ "'>" ++ body ++ "</text>" ++ proof,
    }) |text| {
        const xml = try T.document(a, T.root, T.content, text, "");
        defer a.free(xml);
        var input: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, input.next());
    }
}

test "CRLF export discrepancy requires both revision hashes and the exact literal LF count" {
    const T = SizeExportTest;
    // UTF-8 bytes of "é&\r\n\r\nX".
    const sha = "7yddw8osvpepc0193oc3zmrxizz2x1b";
    const body = "é&amp;\n\nX";
    const proof = "<sha1>" ++ sha ++ "</sha1>";
    const open = "<text bytes='8' xml:space='preserve' sha1='" ++ sha ++ "'>";
    const end = "</text>" ++ proof;
    const head = T.root ++ T.begin ++ T.content;
    var input: PageIterator = .{ .bytes = head ++ open ++ body ++ end ++ T.end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    for ([_][]const u8{
        open ++ body ++ "</text>",
        open ++ body ++ "</text><sha1>0000000000000000000000000000000</sha1>",
        open ++ "é&amp;\n\nY" ++ end,
        open ++ "é&amp;&#10;\nX" ++ end,
        "<text bytes='9' xml:space='preserve' sha1='" ++ sha ++ "'>" ++ body ++ end,
    }) |text| {
        const xml = try T.document(std.testing.allocator, T.root, T.content, text, "");
        defer std.testing.allocator.free(xml);
        var bad: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, bad.next());
    }
}

test "Malayalam chillu export keeps exact XML and withholds size even for mixed spelling" {
    const T = SizeExportTest;
    const head = T.root ++ T.begin ++ T.content;
    const body = "125%&lt;noinclude&gt;[[വിഭാഗം:ഫോണ്ട് ഫലകങ്ങൾ|{{PAGENAME}}]]&lt;/noinclude&gt;";
    // Original mlwiktionary revision 12546, 103 decoded bytes.
    const sha = "1dddel7s85tuxpu89cxczzch7ab0arg";
    const tag = "<text bytes='109' xml:space='preserve' sha1='" ++ sha ++ "'>";
    const proof = "</text><sha1>" ++ sha ++ "</sha1>";
    // Only the middle pair is in the historical spelling. The ampersand
    // inside that interval must still be XML-decoded exactly once.
    const mixed = "ൻൽ&amp;ൾർ";
    const mixed_sha = "2j0b3jkhsf1yqe798ita1fbcz2f0otj";
    const mixed_tag = "<text bytes='25' xml:space='preserve' sha1='" ++ mixed_sha ++ "'>";
    const mixed_end = "</text><sha1>" ++ mixed_sha ++ "</sha1>";
    inline for (.{ .{ tag, body, proof }, .{ mixed_tag, mixed, mixed_end } }) |case| {
        var input: PageIterator = .{ .bytes = head ++ case[0] ++ case[1] ++ case[2] ++ T.end };
        const page = (try input.next()).?;
        try std.testing.expectEqualStrings(case[1], page.text_raw.?);
        try std.testing.expect(page.revision_size == null);
    }
    for ([_][]const u8{
        mixed_tag ++ "ൻൽ&amp;ൾൽ" ++ mixed_end,
        mixed_tag ++ mixed ++ proof,
        mixed_tag ++ mixed ++ "</text>",
        "<text bytes='19' xml:space='preserve' sha1='" ++ mixed_sha ++ "'>" ++ mixed ++ mixed_end,
        "<text bytes='24' xml:space='preserve' sha1='" ++ mixed_sha ++ "'>" ++ mixed ++ mixed_end,
    }) |text| {
        const xml = try T.document(std.testing.allocator, T.root, T.content, text, "");
        defer std.testing.allocator.free(xml);
        var bad: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, bad.next());
    }
}

test "Hindi redirect preserves decomposed text without granting a size shortcut" {
    const T = SizeExportTest;
    const sha = "26wpm9ugmpiry7bw61nm8pg5ouot573";
    const head = T.root ++ "<page><title>फ़्रेन्च</title><ns>0</ns><id>959</id><revision><id>62562</id>" ++
        "<timestamp>2011-07-28T12:10:32Z</timestamp>" ++ T.content ++
        "<text bytes='42' sha1='" ++ sha ++ "' xml:space='preserve'>";
    const body = "#REDIRECT\u{a0}[[फ़्राँसीसी]]";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ body ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    var altered: PageIterator = .{ .bytes = head ++ "#REDIRECT [[फ़्राँसीसी]]" ++ end };
    try std.testing.expectError(error.InvalidPageSizeMetadata, altered.next());
}

test "English export receipt binds the exact page revision and preserves the text without a size" {
    const T = SizeExportTest;
    const sha = "ioe2rpneny5zsm7zelklvrvlwif9g7v";
    const head = T.root ++ "<page><title>ryūsan</title><ns>0</ns><id>5790200</id><revision><id>";
    const tag = "</id><timestamp>2016-01-01T00:00:00Z</timestamp>" ++ T.content ++
        "<text bytes='90' sha1='" ++ sha ++ "' xml:space='preserve'>";
    const body = "==Japanese==\n\n===Romanization===\n{{ja-romaji}}\n\n# {{ja-romanization of|りゅうさん}}";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ "39911465" ++ tag ++ body ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    for ([_][]const u8{
        head ++ "39911466" ++ tag ++ body ++ end,
        head ++ "39911465" ++ tag ++ "!" ++ body[1..] ++ end,
    }) |xml| {
        var bad: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, bad.next());
    }
}

test "Latin oxia receipt preserves exact source without establishing a page size" {
    const T = SizeExportTest;
    const sha = "8spwkiq27khz65bpw6mosi3c0qpql20";
    const head = T.root ++ "<page><title>Usor:Muke/oxia</title><ns>2</ns><id>2966</id><revision><id>";
    const tag = "</id><timestamp>2010-01-01T00:00:00Z</timestamp>" ++ T.content ++
        "<text bytes='63' sha1='" ++ sha ++ "' xml:space='preserve'>";
    const body = "[[ὀξύς]] with oxia ([[Special:whatlinkshere/ὀξύς]])";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ "80881" ++ tag ++ body ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    for ([_][]const u8{
        head ++ "80882" ++ tag ++ body ++ end,
        head ++ "80881" ++ tag ++ "[[ὀξύς]] With oxia ([[Special:whatlinkshere/ὀξύς]])" ++ end,
    }) |xml| {
        var bad: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, bad.next());
    }
}

test "user talk LF heading with CRLF body requires the exact mixed revision" {
    const T = SizeExportTest;
    const sha = "adqdhz3967gglqcfu3s26hpru9q2c69";
    const head = T.root ++ "<page><title>User talk:Example</title><ns>3</ns><id>1</id>" ++
        "<revision><id>10</id><timestamp>2018-01-01T00:00:00Z</timestamp>" ++ T.content;
    const tag = "<text bytes='15' xml:space='preserve' sha1='" ++ sha ++ "'>";
    const body = "== A ==\nB&amp;\n\nC";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ tag ++ body ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    var altered: PageIterator = .{ .bytes = head ++ tag ++ "== A ==\nB&amp;\n\nD" ++ end };
    try std.testing.expectError(error.InvalidPageSizeMetadata, altered.next());
}

test "user talk section separator preserves LF between CRLF submissions" {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("A&\r\nB\n\n== C ==\r\nD", &digest, .{});
    const expected = std.mem.readInt(u160, &digest, .big);
    const body = "A&amp;\nB\n\n== C ==\nD";
    try std.testing.expect(try matchesCrlfRevision(true, body, 2, expected));
    try std.testing.expect(!try matchesCrlfRevision(false, body, 2, expected));
    try std.testing.expect(!try matchesCrlfRevision(true, body, 3, expected));
    try std.testing.expect(!try matchesCrlfRevision(true, body ++ "!", 2, expected));
}

test "user talk overcount requires a matching decoded digest and grants no size" {
    const T = SizeExportTest;
    const sha = "rh00g4byy6yikdelpzi42qj6hbjyige";
    const head = T.root ++ "<page><title>User talk:Example</title><ns>3</ns><id>1</id>" ++
        "<revision><id>10</id><timestamp>2018-01-01T00:00:00Z</timestamp>" ++ T.content;
    const tag = "<text bytes='9' xml:space='preserve' sha1='" ++ sha ++ "'>";
    const body = "é&amp;&#x1F642;";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ tag ++ body ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    var altered: PageIterator = .{ .bytes = head ++ tag ++ "é&amp;&#x1F643;" ++ end };
    try std.testing.expectError(error.InvalidPageSizeMetadata, altered.next());
}

test "main-space legacy redirect binds its exact destination and keeps the exported LF" {
    const T = SizeExportTest;
    const sha = "kfp6zbxb1xfvb61at2guyvo190bu1wm";
    const head = T.root ++ "<page><title>Zıt anlamlı</title><ns>0</ns><id>1312</id>";
    const body = "#REDIRECT [[zıt anlamlı]]\n";
    const rev = "<revision><id>768614</id><timestamp>2009-12-31T22:41:23Z</timestamp>" ++ T.content ++
        "<text bytes='27' sha1='" ++ sha ++ "' xml:space='preserve'>" ++ body ++ "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ "<redirect title='zıt anlamlı' />" ++ rev };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    var wrong: PageIterator = .{ .bytes = head ++ "<redirect title='zıt' />" ++ rev };
    try std.testing.expectError(error.InvalidPageSizeMetadata, wrong.next());
}

test "legacy namespaced redirects compare normalized titles but hash the original line" {
    const T = SizeExportTest;
    const sha = "65hpjl3dqqchjgjordvrtypefoyr9qq";
    const head = T.root ++ "<page><title>Aneks:Przysłowia polskie - głupi</title><ns>100</ns><id>683</id>";
    const dest = "<redirect title='Aneks:Przysłowia polskie - głupota' />";
    const rev = "<revision><id>117625</id><timestamp>2006-01-01T00:00:00Z</timestamp>" ++ T.content ++
        "<text bytes='50' sha1='" ++ sha ++ "' xml:space='preserve'>";
    const body = "#REDIRECT [[Aneks:Przysłowia_polskie_-_głupota]]\n";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ dest ++ rev ++ body ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(body, page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    for ([_][]const u8{
        head ++ "<redirect title='Aneks:Przysłowia polskie - głupoty' />" ++ rev ++ body ++ end,
        head ++ dest ++ rev ++ "#REDIRECT [[Aneks:Przysłowia polskie - głupota]]\n" ++ end,
    }) |xml| {
        var bad: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, bad.next());
    }
}

test "legacy template redirect must match both hashes before its single trailing LF" {
    const T = SizeExportTest;
    const sha = "ponrucqp38qioiyjbtcdbftsidekdrc";
    const head = T.root ++ "<page><title>MediaWiki:Tooltip-watchlist</title><ns>8</ns><id>845</id>";
    const redirect = "<redirect title='Template:Tooltip-watchlist' />";
    const rev = "<revision><id>3034</id><timestamp>2004-06-14T05:15:36Z</timestamp>" ++ T.content ++
        "<text bytes='40' sha1='" ++ sha ++ "' xml:space='preserve'>";
    const line = "#REDIRECT [[Template:Tooltip-watchlist]]";
    const end = "</text><sha1>" ++ sha ++ "</sha1>" ++ T.end;
    var input: PageIterator = .{ .bytes = head ++ redirect ++ rev ++ line ++ "\n" ++ end };
    const page = (try input.next()).?;
    try std.testing.expectEqualStrings(line ++ "\n", page.text_raw.?);
    try std.testing.expect(page.revision_size == null);
    for ([_][]const u8{
        head ++ rev ++ line ++ "\n" ++ end,
        head ++ redirect ++ rev ++ line ++ " " ++ end,
        head ++ redirect ++ rev ++ line ++ "\n\n" ++ end,
        head ++ redirect ++ rev ++ "#REDIRECT [[Template:Tooltip-watchlIst]]\n" ++ end,
    }) |xml| {
        var bad: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, bad.next());
    }
}

test "stored 0.11 revision and index cannot certify impossible decoded lengths" {
    const a = std.testing.allocator;
    const T = SizeExportTest;
    for ([_][]const u8{
        "<text bytes='8' xml:space='preserve'>é&amp;</text>",
        "<text bytes='1' xml:space='preserve'>é</text>",
    }) |tag| {
        const xml = try T.document(a, T.root, T.content, tag, "");
        defer a.free(xml);
        var input: PageIterator = .{ .bytes = xml };
        try std.testing.expectError(error.InvalidPageSizeMetadata, input.next());
    }
    const info = "\tword\t\t7\t70\tT\tU\twikitext\t0\t1\t";
    inline for (.{ PageIndexKind.raw_xml, PageIndexKind.multistream_bz2, PageIndexKind.multistream_zstd }) |kind| {
        const start = if (kind == .raw_xml) "19\t7" else "4\t19\t7";
        const prefix = start ++ info;
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, prefix ++ "1\t" ++ revision_size_proof ++ "\t8"));
        try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(kind, prefix ++ "0\t" ++ revision_size_proof ++ "\t6"));
        try std.testing.expectEqual(@as(?u64, 7), (try parsePageIndexLine(kind, prefix ++ "0\t" ++ revision_size_proof ++ "\t7")).revision_size);
    }
}

test "page index unsigned decimal preserves standard syntax and errors" {
    const values = [_][]const u8{
        "", "0", "00", "00000000000000000000", "1", "9", "999999999",
        "1000000000", "4294967295", "4294967296", "9999999999999999999",
        "10000000000000000000", "18446744073709551615", "18446744073709551616",
        "+0", "+1", "-0", "-1", "1_000", "_1", "1_", "1__2", " 1", "1 ",
        "0x10", "1a", "a1", "\x00", "\xff", "١",
    };
    inline for (.{ u32, u64, usize }) |T| for (values) |value| {
        const expected = std.fmt.parseInt(T, value, 10) catch |err| {
            try std.testing.expectError(err, parsePageIndexUnsigned(T, value));
            continue;
        };
        try std.testing.expectEqual(expected, try parsePageIndexUnsigned(T, value));
    };
}

test "page index numeric shortcut retains complete row fields and strict size proof" {
    const suffix = "\tcat\tredirect\t+7\t7_0\t2026-10-01T00:00:00Z\tA\twikitext\t4294967295\t1\t0";
    const raw = try parsePageIndexLine(.raw_xml, "18446744073709551615\t+3" ++ suffix);
    try std.testing.expectEqualDeep(IndexedPage{
        .source = .{ .raw_xml = .{ .offset = std.math.maxInt(u64), .len = 3 } },
        .title = "cat", .redirect = "redirect", .page_id = 7, .revision_id = 70,
        .revision_timestamp = "2026-10-01T00:00:00Z", .revision_user = "A",
        .content_model = "wikitext", .ns = std.math.maxInt(u32),
        .has_source = true, .source_needs_decode = false, .revision_size = null,
    }, raw);
    inline for (.{ PageIndexKind.multistream_bz2, PageIndexKind.multistream_zstd }) |kind| {
        const row = try parsePageIndexLine(kind, "4294967295\t12\t+3" ++ suffix);
        var expected = raw;
        const loc: CompressedLocation = .{ .stream_id = std.math.maxInt(u32), .offset = 12, .len = 3 };
        expected.source = if (kind == .multistream_bz2) .{ .multistream_bz2 = loc } else .{ .multistream_zstd = loc };
        try std.testing.expectEqualDeep(expected, row);
        try std.testing.expectError(error.Overflow, parsePageIndexLine(kind, "4294967296\t12\t3" ++ suffix));
    }
    const base = "12\t3" ++ suffix;
    try std.testing.expectEqual(@as(?u64, 3), (try parsePageIndexLine(.raw_xml, base ++ "\t" ++ revision_size_proof ++ "\t3")).revision_size);
    // Numeric field syntax remains permissive; revision-size evidence is canonical.
    try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(.raw_xml, base ++ "\t" ++ revision_size_proof ++ "\t+3"));
    try std.testing.expectError(error.InvalidPageIndex, parsePageIndexLine(.raw_xml, base ++ "\t" ++ revision_size_proof ++ "\t03"));
    try std.testing.expectError(error.Overflow, parsePageIndexLine(.raw_xml, "18446744073709551616\t3" ++ suffix));
}

// Logical index bytes over the ordinary fixed-size Zstd member transport.
// Returned rows own their storage; cache eviction cannot invalidate a caller.
pub const IndexBytes = struct {
    reader: SourceReader,
    initial: std.Io.File.Stat,
    size: usize,
    block_bytes: usize,
    verified: bool = false,
    mutex: std.Io.Mutex = .init,
    cache_misses: u64 = 0,
    decoded_bytes: u64 = 0,

    pub fn open(io: std.Io, a: std.mem.Allocator, cache_a: std.mem.Allocator, path: []const u8, streams: []const u8, block_bytes: usize, size: usize, expected_sha256: [32]u8) !IndexBytes {
        if (block_bytes < 4096 or block_bytes > 1024 * 1024 or !std.math.isPowerOfTwo(block_bytes) or size == 0)
            return error.InvalidIndexChunks;
        var source = try SourceReader.open(io, a, cache_a, path, .multistream_zstd, streams);
        var source_owned = true;
        errdefer if (source_owned) source.deinit();
        source.member_output_limit = block_bytes;
        const initial = try source.file.stat(io);
        if (initial.kind != .file) return error.InvalidIndexChunks;
        const count = (size - 1) / block_bytes + 1;
        if (source.streams.len != count) return error.InvalidIndexChunks;
        var packed_end: u64 = 0;
        for (source.streams) |span| {
            // An ordinary compressed frame cannot require an unbounded input
            // buffer for a bounded logical chunk. No gaps or trailing payload.
            if (span.offset != packed_end or span.len > block_bytes + block_bytes / 128 + 1024)
                return error.InvalidIndexChunks;
            packed_end = try std.math.add(u64, span.offset, span.len);
        }
        if (packed_end != initial.size) return error.InvalidIndexChunks;
        var result: IndexBytes = .{ .reader = source, .initial = initial, .size = size, .block_bytes = block_bytes };
        source_owned = false;
        errdefer result.deinit();
        // Once ownership moves to result, its error path also owns the cache.
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for (0..count) |index| {
            const len = @min(block_bytes, size - index * block_bytes);
            const bytes = try result.chunkAlloc(cache_a, index * block_bytes, len);
            defer cache_a.free(bytes);
            const member = result.reader.cache.get(@intCast(index)) orelse return error.InvalidIndexChunks;
            if (member.bytes.len != len) return error.InvalidIndexChunks;
            hash.update(bytes);
        }
        const digest = hash.finalResult();
        if (!std.mem.eql(u8, &digest, &expected_sha256)) return error.IndexDigestMismatch;
        try result.checkIdentity();
        result.verified = true;
        // The scan shares SourceReader's existing bounded LRU. It never writes
        // an uncompressed file or accumulates a complete logical index.
        return result;
    }

    pub fn deinit(self: *IndexBytes) void { self.reader.deinit(); self.* = undefined; }

    pub fn checkIdentity(self: *const IndexBytes) !void {
        const now = try self.reader.file.stat(self.reader.io);
        if (now.kind != self.initial.kind or now.inode != self.initial.inode or now.size != self.initial.size or
            !std.meta.eql(now.mtime, self.initial.mtime) or !std.meta.eql(now.ctime, self.initial.ctime))
            return error.IndexChanged;
    }

    fn chunkAlloc(self: *IndexBytes, a: std.mem.Allocator, offset: usize, len: usize) ![]const u8 {
        const id: u32 = std.math.cast(u32, offset / self.block_bytes) orelse return error.InvalidIndexRange;
        const cached = self.reader.cache.contains(id);
        const bytes = try self.reader.readAlloc(a, .{ .multistream_zstd = .{ .stream_id = id, .offset = offset % self.block_bytes, .len = len } });
        if (!cached) {
            self.cache_misses += 1;
            self.decoded_bytes += @min(self.block_bytes, self.size - @as(usize, id) * self.block_bytes);
        }
        return bytes;
    }

    fn readIntoLocked(self: *IndexBytes, offset: usize, output: []u8) !void {
        if (!self.verified or offset > self.size or output.len > self.size - offset or output.len > 1024 * 1024)
            return error.InvalidIndexRange;
        var done: usize = 0;
        while (done < output.len) {
            const at = offset + done;
            const len = @min(output.len - done, self.block_bytes - at % self.block_bytes);
            const id: u32 = std.math.cast(u32, at / self.block_bytes) orelse return error.InvalidIndexRange;
            const within = at % self.block_bytes;
            // IndexBytes owns this reader; every public read holds its mutex.
            // Copy before unlocking, without allocating a temporary cache hit.
            if (self.reader.cache.getPtr(id)) |entry| {
                if (within > entry.bytes.len or len > entry.bytes.len - within) return error.InvalidIndexRange;
                entry.stamp = self.reader.nextStamp();
                @memcpy(output[done..][0..len], entry.bytes[within..][0..len]);
            } else {
                const bytes = try self.chunkAlloc(self.reader.cache_allocator, at, len);
                defer self.reader.cache_allocator.free(bytes);
                @memcpy(output[done..][0..len], bytes);
            }
            done += len;
        }
    }

    pub fn readInto(self: *IndexBytes, offset: usize, output: []u8) !void {
        self.mutex.lockUncancelable(self.reader.io);
        defer self.mutex.unlock(self.reader.io);
        try self.checkIdentity();
        try self.readIntoLocked(offset, output);
        try self.checkIdentity();
    }

    fn lineAllocLocked(self: *IndexBytes, a: std.mem.Allocator, offset: usize, max_bytes: usize) ![]u8 {
        if (offset >= self.size or max_bytes == 0 or max_bytes > 1024 * 1024) return error.InvalidIndexRange;
        if (offset != 0) {
            var preceding: [1]u8 = undefined;
            try self.readIntoLocked(offset - 1, &preceding);
            if (preceding[0] != '\n') return error.InvalidPageIndex;
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var cursor = offset;
        var buffer: [256]u8 = undefined;
        while (cursor < self.size) {
            const count = @min(buffer.len, self.size - cursor);
            try self.readIntoLocked(cursor, buffer[0..count]);
            const end = std.mem.indexOfScalar(u8, buffer[0..count], '\n') orelse count;
            if (end > max_bytes - out.items.len) return error.IndexLineTooLong;
            try out.appendSlice(a, buffer[0..end]);
            cursor += end;
            if (end < count) break;
        }
        return out.toOwnedSlice(a);
    }
    pub fn lineAlloc(self: *IndexBytes, a: std.mem.Allocator, offset: usize, max_bytes: usize) ![]u8 {
        self.mutex.lockUncancelable(self.reader.io);
        defer self.mutex.unlock(self.reader.io);
        try self.checkIdentity();
        const row = try self.lineAllocLocked(a, offset, max_bytes);
        errdefer a.free(row);
        try self.checkIdentity();
        return row;
    }

};

pub const PagedTitleIndex = struct {
    header: PageTitleIndex,
    table: *IndexBytes,
    rows: *IndexBytes,

    pub fn init(table: *IndexBytes, rows: *IndexBytes) !PagedTitleIndex {
        if (table == rows or !table.verified or !rows.verified) return error.PageTitleIndexMismatch;
        var bytes: [page_title_index_header_len]u8 = undefined;
        try table.readInto(0, &bytes);
        var header = try PageTitleIndex.initSized(&bytes, table.size);
        header.bytes = &.{};
        if (rows.size != header.page_index_size) return error.PageTitleIndexMismatch;
        var first: [64]u8 = undefined;
        const first_len = @min(first.len, rows.size);
        try rows.readInto(0, first[0..first_len]);
        if (pageIndexKind(first[0..first_len]) != header.kind) return error.PageTitleIndexMismatch;
        try table.checkIdentity();
        try rows.checkIdentity();
        return .{ .header = header, .table = table, .rows = rows };
    }

    fn checkIdentity(self: PagedTitleIndex) !void {
        try self.rows.checkIdentity();
        try self.table.checkIdentity();
    }

    pub fn lookup(self: PagedTitleIndex, a: std.mem.Allocator, title: []const u8, max_row_bytes: usize) !?u64 {
        // A complete lookup holds both caches and brackets every result,
        // including null, with the identities earned by first-use verification.
        const first = if (@intFromPtr(self.rows) < @intFromPtr(self.table)) self.rows else self.table;
        const second = if (first == self.rows) self.table else self.rows;
        first.mutex.lockUncancelable(first.reader.io);
        defer first.mutex.unlock(first.reader.io);
        second.mutex.lockUncancelable(second.reader.io);
        defer second.mutex.unlock(second.reader.io);
        try self.checkIdentity();
        const result = self.lookupLocked(a, title, max_row_bytes) catch |err| {
            try self.checkIdentity();
            return err;
        };
        try self.checkIdentity();
        return result;
    }

    fn lookupLocked(self: PagedTitleIndex, a: std.mem.Allocator, title: []const u8, max_row_bytes: usize) !?u64 {
        const hash = std.hash.Wyhash.hash(0, title);
        var slot: usize = @intCast(hash & @as(u64, @intCast(self.header.capacity - 1)));
        for (0..self.header.capacity) |_| {
            var entry: [page_title_index_entry_len]u8 = undefined;
            try self.table.readIntoLocked(page_title_index_header_len + slot * page_title_index_entry_len, &entry);
            const ref_plus_one = std.mem.readInt(u64, entry[8..16], .little);
            if (ref_plus_one == 0) return null;
            if (std.mem.readInt(u64, entry[0..8], .little) == hash) {
                const ref = ref_plus_one - 1;
                const line = try self.rows.lineAllocLocked(a, pageRowRefOffset(ref), max_row_bytes);
                defer a.free(line);
                if (std.mem.eql(u8, try pageIndexTitle(self.header.kind, line), title)) return ref;
            }
            slot = (slot + 1) & (self.header.capacity - 1);
        }
        return error.InvalidPageTitleIndex;
    }
};


test "portable original bzip2 lookup spans blocks and parts with owned bounded cache" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "part-a.bz2", .data = @embedFile("testdata/original-bzip2/part-a.bz2") });
    try tmp.dir.writeFile(io, .{ .sub_path = "part-b.bz2", .data = @embedFile("testdata/original-bzip2/part-b.bz2") });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocks.json", .data = @embedFile("testdata/original-bzip2/blocks.json") });
    var root_buffer: [4096]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const path = try std.fs.path.join(a, &.{ root, "blocks.json" });
    defer a.free(path);
    var reader = try SourceReader.openOriginalBzip2(io, a, a, path, root, .raw_xml, "", null);
    defer reader.deinit();
    try std.testing.expectEqual(@as(?u64, 2), reader.original_bzip2.?.parsed.value.source_pages);
    const first_len = reader.original_bzip2.?.parsed.value.parts[0].xml_bytes;
    const raw = try reader.readAlloc(a, .{ .raw_xml = .{ .offset = 0, .len = @intCast(first_len) } });
    defer a.free(raw);
    var pages: PageIterator = .{ .bytes = raw };
    const page = (try pages.next()).?;
    try std.testing.expectEqualStrings("first", page.title_raw.?);
    try std.testing.expectEqual(@as(?u64, 216000), page.revision_size);
    const attribute = " xml:space=\"preserve\"";
    const at = std.mem.indexOf(u8, raw, attribute).?;
    var no_space: std.ArrayList(u8) = .empty;
    defer no_space.deinit(a);
    try no_space.appendSlice(a, raw[0..at]);
    try no_space.appendSlice(a, raw[at + attribute.len ..]);
    var unproven: PageIterator = .{ .bytes = no_space.items };
    try std.testing.expect((try unproven.next()).?.revision_size == null);
    const text = page.text_raw.?;
    try std.testing.expectEqual(@as(usize, 216000), text.len);
    const pattern = "abcdefghijklmnopqrstuvwxyz0123456789";
    for (text, 0..) |c, i| try std.testing.expectEqual(pattern[i % pattern.len], c);
    const source_offset = @intFromPtr(text.ptr) - @intFromPtr(raw.ptr);
    const tiny = try reader.readAlloc(a, .{ .raw_xml = .{ .offset = source_offset, .len = 36 } });
    defer a.free(tiny);
    const decoded = reader.original_bzip2.?.decoded_block_count;
    const again = try reader.readAlloc(a, .{ .raw_xml = .{ .offset = source_offset, .len = 36 } });
    defer a.free(again);
    try std.testing.expectEqualStrings(pattern, tiny);
    try std.testing.expectEqualStrings(pattern, again);
    try std.testing.expectEqual(decoded, reader.original_bzip2.?.decoded_block_count);
    const cross = try reader.readAlloc(a, .{ .raw_xml = .{ .offset = first_len - 12, .len = 24 } });
    defer a.free(cross);
    try std.testing.expectEqualStrings("/mediawiki>\n<mediawiki x", cross);
    try std.testing.expectEqual(@as(usize, 5), reader.original_bzip2.?.decoded_block_count);
    try std.testing.expectEqual(@as(usize, 216000), text.len);
    try std.testing.expectEqual(@as(u8, 'a'), text[0]);
    try std.testing.expectEqual(@as(u8, '9'), text[text.len - 1]);
    try reader.original_bzip2.?.checkCurrent();
}


test "source reader full post preserves stable raw input and refuses changed opened dump" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = "<mediawiki/>" });
    var root_buffer: [4096]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const path = try std.fs.path.join(a, &.{ root, "pages.xml" });
    defer a.free(path);
    var reader = try SourceReader.open(io, a, a, path, .raw_xml, null);
    defer reader.deinit();
    try reader.verifyAllUnchanged();
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = "<mediawiki>changed</mediawiki>" });
    try std.testing.expectError(error.SourceReaderChanged, reader.verifyAllUnchanged());
}

test "source reader full post rejects changed original part outside selected range" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "part-a.bz2", .data = @embedFile("testdata/original-bzip2/part-a.bz2") });
    try tmp.dir.writeFile(io, .{ .sub_path = "part-b.bz2", .data = @embedFile("testdata/original-bzip2/part-b.bz2") });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocks.json", .data = @embedFile("testdata/original-bzip2/blocks.json") });
    var root_buffer: [4096]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const path = try std.fs.path.join(a, &.{ root, "blocks.json" });
    defer a.free(path);
    var reader = try SourceReader.openOriginalBzip2(io, a, a, path, root, .raw_xml, "", null);
    defer reader.deinit();
    try reader.verifyAllUnchanged();
    // The first range remains current; the independent second part does not.
    try tmp.dir.writeFile(io, .{ .sub_path = "part-b.bz2", .data = "BZh9changed-part" });
    try reader.original_bzip2.?.checkRangeCurrent(0, 1);
    try std.testing.expectError(error.Bzip2PartChanged, reader.verifyAllUnchanged());
}

test "source reader full post rejects changed original descriptor with unchanged parts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "part-a.bz2", .data = @embedFile("testdata/original-bzip2/part-a.bz2") });
    try tmp.dir.writeFile(io, .{ .sub_path = "part-b.bz2", .data = @embedFile("testdata/original-bzip2/part-b.bz2") });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocks.json", .data = @embedFile("testdata/original-bzip2/blocks.json") });
    var root_buffer: [4096]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const path = try std.fs.path.join(a, &.{ root, "blocks.json" });
    defer a.free(path);
    var reader = try SourceReader.openOriginalBzip2(io, a, a, path, root, .raw_xml, "", null);
    defer reader.deinit();
    try reader.verifyAllUnchanged();
    try tmp.dir.writeFile(io, .{ .sub_path = "blocks.json", .data = "{}" });
    try reader.original_bzip2.?.checkCurrent();
    try std.testing.expectError(error.SourceReaderChanged, reader.verifyAllUnchanged());
}
