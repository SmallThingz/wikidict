//! Build-only Common.css authority borrowed from the normal indexed dump input.
const std = @import("std");
const encoder = @import("encoder");
const dump_source = @import("wikimedia_dump");
const namespace_registry = @import("namespace_registry");
const xml_decode = @import("xml_decode");
const max_source_bytes = 1024 * 1024;
const imports = @import("source_stylesheet_imports.zig");
const default_gadgets = @import("source_default_gadgets.zig");

pub const Provenance = struct {
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: [64]u8,
    title: []const u8,
    page_id: u64,
    revision_id: u64,
    revision_timestamp: []const u8,
    content_model: []const u8,
    page_index_kind: dump_source.PageIndexKind,
    page_index_bytes: usize,
    index_offset: usize,
    ordinal: usize,
    source: dump_source.PageSource,
    source_needs_decode: bool,
    index_row_sha256: [64]u8,
    encoded_source_bytes: usize,
    encoded_source_sha256: [64]u8,
    decoded_source_bytes: usize,
    decoded_source_sha256: [64]u8,
    stylesheet_imports: ?imports.Proof = null,
    default_gadgets: ?DefaultGadgetsProof = null,
    id_root_font: ?struct {
        siteinfo_sha256: [64]u8, reviewed_defaults_sha256: [64]u8,
        stylesheet_snapshot_sha256: [64]u8, metric_issued: bool,
    } = null,

    pub fn jsonStringify(self: Provenance, jw: anytype) !void {
        if (self.id_root_font) |role| {
            try jw.write(.{ .schema = "wikidict.source-table-styles.v4",
                .id_root_font = .{ .siteinfo_sha256 = role.siteinfo_sha256[0..],
                    .reviewed_defaults_sha256 = role.reviewed_defaults_sha256[0..],
                    .stylesheet_snapshot_sha256 = role.stylesheet_snapshot_sha256[0..],
                    .metric_issued = role.metric_issued },
                .provenance_scope = "explicit ID root-font input pins and indexed Common.css; HTTP/source custody remains an outer capture obligation",
                .wiki = self.wiki, .dump_date = self.dump_date,
                .namespace_sha256 = self.namespace_sha256[0..],
                .title = self.title, .page_id = self.page_id, .revision_id = self.revision_id,
                .revision_timestamp = self.revision_timestamp, .content_model = self.content_model,
                .page_index_kind = self.page_index_kind, .page_index_bytes = self.page_index_bytes,
                .index_offset = self.index_offset, .ordinal = self.ordinal,
                .source = self.source, .source_needs_decode = self.source_needs_decode,
                .index_row_sha256 = self.index_row_sha256[0..],
                .encoded_source_bytes = self.encoded_source_bytes,
                .encoded_source_sha256 = self.encoded_source_sha256[0..],
                .decoded_source_bytes = self.decoded_source_bytes,
                .decoded_source_sha256 = self.decoded_source_sha256[0..],
                .stylesheet_imports = self.stylesheet_imports });
            return;
        }
        if (self.default_gadgets) |proof| {
        try jw.write(.{
            .schema = "wikidict.source-table-styles.v3",
            .default_gadgets = proof,
            .provenance_scope = "exact indexed Common.css and declarative default gadget CSS in the same dump; unknown gadget applicability stays conditional",
            .wiki = self.wiki,
            .dump_date = self.dump_date,
            .namespace_sha256 = self.namespace_sha256[0..],
            .title = self.title,
            .page_id = self.page_id,
            .revision_id = self.revision_id,
            .revision_timestamp = self.revision_timestamp,
            .content_model = self.content_model,
            .page_index_kind = self.page_index_kind,
            .page_index_bytes = self.page_index_bytes,
            .index_offset = self.index_offset,
            .ordinal = self.ordinal,
            .source = self.source,
            .source_needs_decode = self.source_needs_decode,
            .index_row_sha256 = self.index_row_sha256[0..],
            .encoded_source_bytes = self.encoded_source_bytes,
            .encoded_source_sha256 = self.encoded_source_sha256[0..],
            .decoded_source_bytes = self.decoded_source_bytes,
            .decoded_source_sha256 = self.decoded_source_sha256[0..],
        });
            return;
        }
        if (self.stylesheet_imports != null) {
        try jw.write(.{
            .schema = "wikidict.source-table-styles.v2",
            .stylesheet_imports = self.stylesheet_imports.?,
            .provenance_scope = if (self.stylesheet_imports.?.core != null) "exact indexed Common.css plus reviewed version-bound core projection; outer full-input qualification remains separate" else "exact indexed Common.css plus explicit import snapshot; outer full-input qualification remains separate",
            .wiki = self.wiki,
            .dump_date = self.dump_date,
            .namespace_sha256 = self.namespace_sha256[0..],
            .title = self.title,
            .page_id = self.page_id,
            .revision_id = self.revision_id,
            .revision_timestamp = self.revision_timestamp,
            .content_model = self.content_model,
            .page_index_kind = self.page_index_kind,
            .page_index_bytes = self.page_index_bytes,
            .index_offset = self.index_offset,
            .ordinal = self.ordinal,
            .source = self.source,
            .source_needs_decode = self.source_needs_decode,
            .index_row_sha256 = self.index_row_sha256[0..],
            .encoded_source_bytes = self.encoded_source_bytes,
            .encoded_source_sha256 = self.encoded_source_sha256[0..],
            .decoded_source_bytes = self.decoded_source_bytes,
            .decoded_source_sha256 = self.decoded_source_sha256[0..],
        });
            return;
        }
        try jw.write(.{
            .schema = "wikidict.source-table-styles.v1",
            .provenance_scope = "exact indexed Common.css; outer full-input qualification remains separate",
            .wiki = self.wiki,
            .dump_date = self.dump_date,
            .namespace_sha256 = self.namespace_sha256[0..],
            .title = self.title,
            .page_id = self.page_id,
            .revision_id = self.revision_id,
            .revision_timestamp = self.revision_timestamp,
            .content_model = self.content_model,
            .page_index_kind = self.page_index_kind,
            .page_index_bytes = self.page_index_bytes,
            .index_offset = self.index_offset,
            .ordinal = self.ordinal,
            .source = self.source,
            .source_needs_decode = self.source_needs_decode,
            .index_row_sha256 = self.index_row_sha256[0..],
            .encoded_source_bytes = self.encoded_source_bytes,
            .encoded_source_sha256 = self.encoded_source_sha256[0..],
            .decoded_source_bytes = self.decoded_source_bytes,
            .decoded_source_sha256 = self.decoded_source_sha256[0..],
        });
    }
};

pub const IndexedGadgetSource = struct {
    title: []const u8,
    page_id: u64,
    revision_id: u64,
    revision_timestamp: []const u8,
    content_model: []const u8,
    index_offset: usize,
    ordinal: usize,
    source: dump_source.PageSource,
    source_needs_decode: bool,
    index_row_sha256: [64]u8,
    encoded_source_bytes: usize,
    encoded_source_sha256: [64]u8,
    decoded_source_bytes: usize,
    decoded_source_sha256: [64]u8,
};
pub const GadgetStyleSource = struct {
    module: []const u8,
    definition_line: usize,
    unknown_applicability: bool,
    indexed: IndexedGadgetSource,
};
pub const DefaultGadgetsProof = struct {
    definition: IndexedGadgetSource,
    sheets: []const GadgetStyleSource,
    selection: []const u8 = "retained anonymous defaults; declarative styles and peers only; no JavaScript or preference override",
    order: []const u8 = "ResourceLoader module-name order, source page order within module, before indexed Common.css",
    temporal_scope: []const u8 = "same retained dump/index revision domain; not current HTTP deployment",
};
const IndexedGadget = struct { css: []const u8, proof: IndexedGadgetSource };
const DefaultGadgetInputs = struct { proof: DefaultGadgetsProof, sources: []const encoder.table_style_profile.Source };

fn readIndexedStyleSource(
    a: std.mem.Allocator,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
    title: []const u8,
    model: []const u8,
    namespace: u32,
) !?IndexedGadget {
    const found = (try title_index.lookup(page_index, title)) orelse return null;
    const offset = dump_source.pageRowRefOffset(found);
    if (offset >= page_index.len or (offset != 0 and page_index[offset - 1] != '\n')) return error.InvalidPageIndex;
    const end = std.mem.indexOfScalarPos(u8, page_index, offset, '\n') orelse page_index.len;
    const line = page_index[offset..end];
    if (line.len > 16 * 1024) return error.InvalidTableStylesSource;
    const row = try dump_source.parsePageIndexLine(title_index.kind, line);
    // ResourceLoader serializes CSS-capable content handlers directly. A gadget
    // stylesheet may use TemplateStyles' sanitized-css model without acquiring
    // the selector scoping of a <templatestyles> inclusion.
    const matches_model = std.mem.eql(u8, row.content_model, model) or
        (std.mem.eql(u8, model, "css") and std.mem.eql(u8, row.content_model, "sanitized-css"));
    if (row.ns != namespace or !row.has_source or row.redirect != null or
        !matches_model or !std.mem.eql(u8, row.title, title) or
        row.page_id == 0 or row.revision_id == 0 or dump_source.sourceLen(row.source) > max_source_bytes)
        return error.InvalidTableStylesSource;
    const encoded = try source.readAlloc(a, row.source);
    if (encoded.len != dump_source.sourceLen(row.source)) return error.InvalidTableStylesSource;
    const decoded = if (row.source_needs_decode) try xml_decode.decodeSinglePassAlloc(a, encoded) else encoded;
    if (decoded.len > max_source_bytes or !std.unicode.utf8ValidateSlice(decoded)) return error.InvalidTableStylesSource;
    return .{ .css = decoded, .proof = .{
        .title = row.title, .page_id = row.page_id, .revision_id = row.revision_id,
        .revision_timestamp = row.revision_timestamp, .content_model = row.content_model,
        .index_offset = offset, .ordinal = dump_source.pageRowRefOrdinal(found), .source = row.source,
        .source_needs_decode = row.source_needs_decode, .index_row_sha256 = sha256(line),
        .encoded_source_bytes = encoded.len, .encoded_source_sha256 = sha256(encoded),
        .decoded_source_bytes = decoded.len, .decoded_source_sha256 = sha256(decoded),
    } };
}
// This finite TemplateStyles projection is restricted to the indexed sheet
// revision whose raw and scoped MediaWiki declarations agree. It does not
// register the sheet in the edition profile or authorize any other property.
pub fn vediIconAlignment(
    a: std.mem.Allocator,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
) !?encoder.presentation_compile.NoticeIconAlignment {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    const held = (try readIndexedStyleSource(alloc, source, page_index, title_index,
        "Template:Mbox/common.css", "sanitized-css", 10)) orelse return null;
    if (held.proof.page_id != 502704 or held.proof.revision_id != 3394793 or
        !std.mem.eql(u8, &held.proof.decoded_source_sha256, "178b38a62e60c2a1dc923fc50d170c4b66525a82c1585ae8fae1c86b5a102511"))
        return null;
    var sheet = try encoder.table_style_profile.parseForTargetAlloc(alloc, held.css, .screen);
    defer sheet.deinit();
    const computed = try sheet.resolveAlignment(alloc, "td", "mbox-image", "", null, "");
    return if (computed.specified and !computed.unresolved) computed.value else null;
}

// Complete namespace 8 census from the KAA 20261001 XML, independent
// of payload offsets, compression, and the title lookup hash table.
const kaa_interface = [_]struct { title: []const u8, id: u64, revision: u64 }{
    .{ .title = "MediaWiki:Mainpage", .id = 6098, .revision = 17688 },
    .{ .title = "MediaWiki:Edittools", .id = 6136, .revision = 28086 },
    .{ .title = "MediaWiki:Common.css", .id = 6238, .revision = 22340 },
    .{ .title = "MediaWiki:BabelConfig.json", .id = 6316, .revision = 27643 },
    .{ .title = "MediaWiki:Gadgets-definition", .id = 6325, .revision = 37973 },
    .{ .title = "MediaWiki:Gadget-HotCat", .id = 6326, .revision = 27780 },
    .{ .title = "MediaWiki:Gadget-HotCat.js", .id = 6327, .revision = 27781 },
    .{ .title = "MediaWiki:Gadget-HotCat.js/local defaults", .id = 6328, .revision = 27782 },
    .{ .title = "MediaWiki:Gadget-HizliBilgi", .id = 6329, .revision = 27784 },
    .{ .title = "MediaWiki:Gadget-HizliBilgi.js", .id = 6330, .revision = 27853 },
    .{ .title = "MediaWiki:Tagline", .id = 6331, .revision = 27787 },
    .{ .title = "MediaWiki:Gadget-UTCLiveClock", .id = 7225, .revision = 30873 },
    .{ .title = "MediaWiki:Gadget-UTCLiveClock-pagestyles.css", .id = 7226, .revision = 30874 },
    .{ .title = "MediaWiki:Gadget-UTCLiveClock.css", .id = 7227, .revision = 30875 },
    .{ .title = "MediaWiki:Gadget-UTCLiveClock.js", .id = 7229, .revision = 30877 },
    .{ .title = "MediaWiki:April", .id = 10392, .revision = 36778 },
};

fn kaaInterfaceComplete(index: []const u8, kind: dump_source.PageIndexKind) !bool {
    var rows = std.mem.splitScalar(u8, index, '\n');
    var count: usize = 0;
    while (rows.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const row = try dump_source.parsePageIndexLine(kind, line);
        if (row.ns != 8) continue;
        if (count >= kaa_interface.len) return false;
        const expected = kaa_interface[count];
        if (row.page_id != expected.id or row.revision_id != expected.revision or
            !std.mem.eql(u8, row.title, expected.title)) return false;
        count += 1;
    }
    return count == kaa_interface.len;
}

fn kaaAbsentGadget(name: []const u8) bool {
    for ([_][]const u8{ "LanguagesAndScripts.css", "MonobookSmallerHeadings.css", "Palette.css", "Site.css" }) |missing|
        if (std.mem.eql(u8, name, missing)) return true;
    return false;
}

// Bind the ordered namespace 8 rows independently of XML offsets, compression
// and the title index. The source identity is the decoded title, ID and revision.
fn interfaceCensusMatches(index: []const u8, kind: dump_source.PageIndexKind, expected_count: usize, expected: [64]u8) !bool {
    var rows = std.mem.splitScalar(u8, index, '\n');
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var count: usize = 0;
    while (rows.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const row = try dump_source.parsePageIndexLine(kind, line);
        if (row.ns != 8) continue;
        if (count == expected_count) return false;
        var ids: [48]u8 = undefined;
        const suffix = std.fmt.bufPrint(&ids, "\t{d}\t{d}\n", .{ row.page_id, row.revision_id }) catch unreachable;
        hash.update(row.title);
        hash.update(suffix);
        count += 1;
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return count == expected_count and std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), &expected);
}

fn shnAbsentGadget(name: []const u8) bool {
    // Gadget-EditTools.css is present. The default module requests Edittools.css.
    return std.mem.eql(u8, name, "LanguagesAndScripts.css") or std.mem.eql(u8, name, "Edittools.css") or
        std.mem.eql(u8, name, "Palette.css");
}

fn mrAbsentGadget(name: []const u8) bool {
    return std.mem.eql(u8, name, "MonobookSmallerHeadings.css") or std.mem.eql(u8, name, "column-hacks.css");
}

fn defaultGadgetInputs(
    a: std.mem.Allocator,
    namespace_name: []const u8,
    wiki: []const u8,
    date: []const u8,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
) !?DefaultGadgetInputs {
    const title = try std.fmt.allocPrint(a, "{s}:Gadgets-definition", .{namespace_name});
    const definition = (try readIndexedStyleSource(a, source, page_index, title_index, title, "wikitext", 8)) orelse {
        // A negative title-index lookup alone cannot certify absence. Match
        // Common.css's source-row guard without its Common-specific aliases.
        var rows = std.mem.splitScalar(u8, page_index, '\n');
        while (rows.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const missing_row = try dump_source.parsePageIndexLine(title_index.kind, line);
            if (std.mem.eql(u8, missing_row.title, title)) return error.InvalidTableStylesSource;
        }
        return null;
    };
    // The retained KAA definition names four CSS pages that were never
    // present in this revision domain. Only a complete matching census
    // proves they contribute no declarations. No synthetic sheets are added.
    const december = std.mem.eql(u8, date, "20261201");
    const kaa = std.mem.eql(u8, wiki, "kaawiktionary") and
        std.mem.eql(u8, namespace_name, "MediaWiki") and definition.proof.page_id == 6325 and
        ((std.mem.eql(u8, date, "20261001") and definition.proof.revision_id == 37973 and std.mem.eql(u8, &definition.proof.decoded_source_sha256,
            "9288d71d7a0b6fbd9bfd1333cf7725b5622d808152c8eca956ffbf143a4c90f8") and
            try kaaInterfaceComplete(page_index, title_index.kind)) or
        (december and definition.proof.revision_id == 37974 and std.mem.eql(u8, &definition.proof.decoded_source_sha256,
            "c90e8d21514e14ae3d7e5cedb80626862fe86475e470c889dd50ab9aba6ca18a") and
            try interfaceCensusMatches(page_index, title_index.kind, 16,
                "c9972796add97bd5e2f564edfd85ba728b409a8770a843c645a4573be3e35960".*)));
    const mr = std.mem.eql(u8, wiki, "mrwiktionary") and
        std.mem.eql(u8, namespace_name, "मिडियाविकी") and definition.proof.page_id == 7705 and
        ((std.mem.eql(u8, date, "20261001") and definition.proof.revision_id == 29407 and std.mem.eql(u8, &definition.proof.decoded_source_sha256,
            "7146865a3ee0a508f1ecbade3996e32edd02d86c6294450b56f3223b5eeefe51") and
            try interfaceCensusMatches(page_index, title_index.kind, 356,
            "a54eb82c90e9f3156ae751e9d77249350fb36f0838154e23b6cc87003a8b99d8".*)) or
        (december and definition.proof.revision_id == 29413 and std.mem.eql(u8, &definition.proof.decoded_source_sha256,
            "c63a8cecebf7c2f916ea6afe7d3c32dbc21b7e35f283b097ede8e72c5e107059") and
            try interfaceCensusMatches(page_index, title_index.kind, 356,
                "a95033bf844cbf812179054470c807c2bafe5b44b647a166e7a7d86b65e2d5e4".*)));
    const shn = std.mem.eql(u8, wiki, "shnwiktionary") and
        std.mem.eql(u8, namespace_name, "မီႇတီႇယႃႇဝီႇၶီႇ") and definition.proof.page_id == 25996 and
        ((std.mem.eql(u8, date, "20261001") and definition.proof.revision_id == 293263 and std.mem.eql(u8, &definition.proof.decoded_source_sha256,
            "31590c3eb622ce86b0fa2f3e0222550d57f1d752a945618e3ecbc52b145a1c01") and
            try interfaceCensusMatches(page_index, title_index.kind, 190,
            "ca60dd349cfee34734ae48ad2292f924690ade2c040413c3f5088bd53cfdc97b".*)) or
        (december and definition.proof.revision_id == 299014 and std.mem.eql(u8, &definition.proof.decoded_source_sha256,
            "c2fcad40ccda94b7ecac6a67fd6c3f0918145d8f83de83a448f4d3ff75586662") and
            try interfaceCensusMatches(page_index, title_index.kind, 190,
                "b7ecac8ff7ad935b682dc2f1e6120840fbe5b53107aa4baedde9cc31a6177c41".*)));
    const modules = try default_gadgets.selectAlloc(a, definition.css, .{});
    var sources: std.ArrayList(encoder.table_style_profile.Source) = .empty;
    var proofs: std.ArrayList(GadgetStyleSource) = .empty;
    var total: usize = 0;
    for (modules) |module| for (module.pages) |page| {
        if (sources.items.len == 1024) return error.InvalidTableStylesSource;
        const page_title = try std.fmt.allocPrint(a, "{s}:Gadget-{s}", .{namespace_name, page});
        // A ResourceLoader file key uses underscores for spaces in the
        // MediaWiki page title. Preserve the original module identity.
        std.mem.replaceScalar(u8, page_title[namespace_name.len + ":Gadget-".len ..], '_', ' ');
        if (page_title.len > 4096) return error.InvalidTableStylesSource;
        const sheet = (try readIndexedStyleSource(a, source, page_index, title_index, page_title, "css", 8)) orelse {
            if ((kaa and kaaAbsentGadget(page)) or (mr and mrAbsentGadget(page)) or (shn and shnAbsentGadget(page))) continue;
            return error.MissingDefaultGadgetStylesheet;
        };
        total = std.math.add(usize, total, sheet.css.len) catch return error.StyleProfileLimit;
        if (total > max_source_bytes) return error.StyleProfileLimit;
        // No response URL or resource bytes are invented. The indexed CSS is
        // semantic input; URL-valued artwork still needs its ordinary proof.
        try sources.append(a, .{ .css = sheet.css, .base_url = "", .unknown_applicability = module.unknown_applicability });
        try proofs.append(a, .{ .module = module.name, .definition_line = module.definition_line,
            .unknown_applicability = module.unknown_applicability, .indexed = sheet.proof });
    };
    var proof: DefaultGadgetsProof = .{ .definition = definition.proof, .sheets = try proofs.toOwnedSlice(a) };
    if (mr) proof.selection = if (december) "MR 20261201 complete 356-page interface census: absent MonobookSmallerHeadings.css, column-hacks.css" else "MR 20261001 complete 356-page interface census: absent MonobookSmallerHeadings.css, column-hacks.css";
    if (shn and december) proof.selection = "SHN 20261201 complete 190-page interface census: absent LanguagesAndScripts.css, Edittools.css, Palette.css";
    if (kaa) proof.selection = if (december) "KAA 20261201 complete 16-page MediaWiki census: absent LanguagesAndScripts.css, MonobookSmallerHeadings.css, Palette.css, Site.css" else "KAA 20261001 complete 16-page MediaWiki census: absent LanguagesAndScripts.css, MonobookSmallerHeadings.css, Palette.css, Site.css";
    return .{ .proof = proof, .sources = try sources.toOwnedSlice(a) };
}
fn retainGadgetProof(a: std.mem.Allocator, proof: DefaultGadgetsProof) !DefaultGadgetsProof {
    const sheets = try a.dupe(GadgetStyleSource, proof.sheets);
    for (sheets) |*sheet| sheet.module = try a.dupe(u8, sheet.module);
    // All indexed title/timestamp strings borrow the ordinary page-index map,
    // just like Common.css provenance. Module names borrow the copied arena.
    return .{ .definition = proof.definition, .sheets = sheets, .selection = proof.selection };
}

pub const Authority = struct {
    profile: encoder.table_style_profile.Profile,
    // Strings borrow the immutable namespace registry and page-index mapping.
    // The ordinary build keeps both alive through all Writer completion.
    provenance: Provenance,

    pub fn deinit(self: *Authority) void {
        self.profile.deinit();
    }
};

pub const Absence = struct {
    namespace_sha256: [32]u8,
    reason: encoder.presentation_compile.FigureStylesheetAbsence,
    page_index_kind: dump_source.PageIndexKind,
    page_index_bytes: usize,
    title_index_bytes: usize,
};
pub const Observation = struct {
    screen_styles: ?imports.Joined = null,
    article_styles: ?[]imports.Joined = null,
    authority: ?Authority = null,
    absence: ?Absence = null,
};

pub fn deinitArticleStyles(a: std.mem.Allocator, articles: []imports.Joined) void {
    imports.deinitArticleStyles(a, articles);
}

fn requireIndexedAbsence(namespaces: *const namespace_registry.Registry, page_index: []const u8, kind: dump_source.PageIndexKind, title: ?[]const u8) !void {
    // A structurally valid title-index table can omit a member. A negative
    // lookup therefore cannot grant absence without checking the source rows.
    // This runs once only on the absence path and reads no page payload.
    var lines = std.mem.splitScalar(u8, page_index, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const row = try dump_source.parsePageIndexLine(kind, line);
        if (title) |expected| {
            if (std.mem.eql(u8, row.title, expected)) return error.InvalidTableStylesSource;
            if (row.ns == 8) {
                const owner = namespaces.ofTitle(row.title);
                if (owner.id != 8 or std.mem.eql(u8, owner.text, "Common.css")) return error.InvalidTableStylesSource;
            }
        } else if (row.ns == 8) return error.InvalidTableStylesSource;
    }
}

fn sha256(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn load(
    a: std.mem.Allocator,
    namespaces: *const namespace_registry.Registry,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
) !?Authority {
    return loadWithImports(a, namespaces, source, page_index, title_index, null);
}

pub fn loadWithImports(
    a: std.mem.Allocator,
    namespaces: *const namespace_registry.Registry,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
    snapshot: ?[]const u8,
) !?Authority {
    var result = try observeWithImports(a, namespaces, source, page_index, title_index, snapshot);
    if (result.screen_styles) |*screen| {
        screen.profile.deinit();
        return error.InvalidStylesheetImports;
    }
    return result.authority;
}

pub fn observeWithImports(
    a: std.mem.Allocator,
    namespaces: *const namespace_registry.Registry,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
    snapshot: ?[]const u8,
) !Observation {
    return observeWithImportsForTarget(a, namespaces, source, page_index, title_index, snapshot, .unknown);
}

pub fn observeWithImportsForTarget(
    a: std.mem.Allocator,
    namespaces: *const namespace_registry.Registry,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
    snapshot: ?[]const u8,
    target: encoder.table_style_profile.ReadingTarget,
) !Observation {
    return observeWithImportsForTargetWithIdRootFont(a, namespaces, source, page_index, title_index, snapshot, target, null);
}

// Only a leading, same-edition Common.css/fonts.css raw import can
// be closed from this dump. Unknown imports retain the normal refusal.
fn indexedFontSources(a: std.mem.Allocator, wiki: []const u8, css: []const u8, source: *dump_source.SourceReader,
    page_index: []const u8, title_index: dump_source.PageTitleIndex) !?[]const encoder.table_style_profile.Source
{
    const suffix = "wiktionary";
    if (!std.mem.endsWith(u8, wiki, suffix) or wiki.len <= suffix.len) return null;
    var rest = std.mem.trimStart(u8, css, " \t\r\n\x0c");
    while (std.mem.startsWith(u8, rest, "/*")) {
        const end = std.mem.indexOfPos(u8, rest, 2, "*/") orelse return null;
        rest = std.mem.trimStart(u8, rest[end + 2..], " \t\r\n\x0c");
    }
    if (!std.mem.startsWith(u8, rest, "@import ")) return null;
    const lang = wiki[0 .. wiki.len - suffix.len];
    for (lang) |byte| if (!std.ascii.isAlphabetic(byte) and byte != '-') return null;
    const title = "MediaWiki:Common.css/fonts.css";
    const url = try std.fmt.allocPrint(a, "https://{s}.wiktionary.org/w/index.php?title=" ++ title ++ "&action=raw&ctype=text/css", .{lang});
    const rule = try std.fmt.allocPrint(a, "@import url(\"{s}\");", .{url["https:".len..]});
    if (!std.mem.startsWith(u8, rest, rule)) return null;
    const leaf = (try readIndexedStyleSource(a, source, page_index, title_index, title, "css", 8)) orelse return null;
    if (!std.mem.eql(u8, leaf.proof.content_model, "css") or !encoder.table_style_profile.embeddedFontDefinitions(leaf.css)) return null;
    const sources = try a.alloc(encoder.table_style_profile.Source, 2);
    sources[0] = .{ .css = leaf.css, .base_url = url, .indexed_font_definitions = true };
    sources[1] = .{ .css = rest[rule.len..], .base_url = "", .byte_start = css.len - rest.len + rule.len };
    return sources;
}

pub fn observeWithImportsForTargetWithIdRootFont(
    a: std.mem.Allocator,
    namespaces: *const namespace_registry.Registry,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
    snapshot: ?[]const u8,
    target: encoder.table_style_profile.ReadingTarget,
    id_root_font: ?imports.IdWmf6RootFontObservation,
) !Observation {
    if (id_root_font != null and (target != .screen or snapshot == null)) return error.InvalidStylesheetImports;
    if (title_index.page_index_size != page_index.len or title_index.kind != dump_source.pageIndexKind(page_index)) return error.PageTitleIndexMismatch;
    const spec = namespaces.byId(8) orelse {
        if (snapshot != null) return error.InvalidStylesheetImports;
        try requireIndexedAbsence(namespaces, page_index, title_index.kind, null);
        return .{ .absence = .{ .namespace_sha256 = namespaces.source_sha256, .reason = .namespace_absent,
            .page_index_kind = title_index.kind, .page_index_bytes = page_index.len, .title_index_bytes = title_index.bytes.len } };
    };
    if (spec.role != .compile_only or spec.name.len == 0) return error.InvalidTableStylesSource;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const title = try std.fmt.allocPrint(sa, "{s}:Common.css", .{spec.name});
    if (title.len > 4096) return error.InvalidTableStylesSource;
    const ref = (try title_index.lookup(page_index, title)) orelse {
        if (id_root_font != null) return error.InvalidStylesheetImports;
        try requireIndexedAbsence(namespaces, page_index, title_index.kind, title);
        const screen_styles = if (snapshot) |bytes| imports.joinIndexedAbsentCustomAlloc(a, bytes, target, namespaces, page_index, title_index) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidStylesheetImports,
        } else null;
        return .{ .screen_styles = screen_styles, .absence = .{ .namespace_sha256 = namespaces.source_sha256, .reason = .indexed_common_css_absent,
            .page_index_kind = title_index.kind, .page_index_bytes = page_index.len, .title_index_bytes = title_index.bytes.len } };
    };
    const offset = dump_source.pageRowRefOffset(ref);
    if (offset >= page_index.len or (offset != 0 and page_index[offset - 1] != '\n')) return error.InvalidPageIndex;
    const end = std.mem.indexOfScalarPos(u8, page_index, offset, '\n') orelse page_index.len;
    const line = page_index[offset..end];
    if (line.len > 16 * 1024) return error.InvalidTableStylesSource;
    const row = try dump_source.parsePageIndexLine(title_index.kind, line);
    if (row.ns != 8 or !row.has_source or row.redirect != null or
        !std.mem.eql(u8, row.content_model, "css") or !std.mem.eql(u8, row.title, title) or
        row.page_id == 0 or row.revision_id == 0 or dump_source.sourceLen(row.source) > max_source_bytes)
        return error.InvalidTableStylesSource;
    if (id_root_font != null and (row.page_id != 9841 or row.revision_id != 1461245)) return error.InvalidStylesheetImports;
    const raw = try source.readAlloc(sa, row.source);
    if (raw.len != dump_source.sourceLen(row.source)) return error.InvalidTableStylesSource;
    const css = if (row.source_needs_decode) try xml_decode.decodeSinglePassAlloc(sa, raw) else raw;
    if (css.len > max_source_bytes or !std.unicode.utf8ValidateSlice(css)) return error.InvalidTableStylesSource;
    const namespace_hash = std.fmt.bytesToHex(namespaces.source_sha256, .lower);
    const root: imports.Root = .{
        .wiki = namespaces.wiki, .dump_date = namespaces.dump_date, .namespace_sha256 = &namespace_hash,
        .page_id = row.page_id, .revision_id = row.revision_id,
    };
    const article_styles = if (if (id_root_font == null) snapshot else null) |bytes|
        try imports.joinIndexedArticleStylesAlloc(a, css, root, bytes, target, namespaces, page_index, title_index)
    else null;
    errdefer if (article_styles) |articles| imports.deinitArticleStyles(a, articles);
    const joined: ?imports.Joined = if (id_root_font) |observation|
        try imports.joinIndexedIdWmf6RootFontAlloc(a, css, snapshot.?, namespaces, page_index, title_index, observation)
    else if (snapshot != null and article_styles == null)
        try imports.joinForTargetAlloc(a, css, root, snapshot.?, target)
    else null;
    // An explicit captured/import snapshot keeps its existing closure and
    // order. Do not duplicate indexed gadgets into that independently issued
    // environment. The ordinary snapshot-free route uses the retained defaults.
    // The article collection supplements the ordinary baseline. Its captured
    // cascade is selected for matching article revisions only.
    const gadget_inputs = if (joined == null) try defaultGadgetInputs(sa, spec.name, namespaces.wiki, namespaces.dump_date, source, page_index, title_index) else null;
    // Move the fresh Joined profile into the sole Authority owner below. Proof
    // slices borrow its arena; do not separately deinit the copied Joined.
    var profile = if (joined) |value| value.profile else profile: {
        if (snapshot == null and gadget_inputs == null and target == .screen) {
            if (try indexedFontSources(sa, namespaces.wiki, css, source, page_index, title_index)) |sources|
                break :profile try encoder.table_style_profile.parseSourcesForTargetAlloc(a, sources, target);
        }
        if (gadget_inputs) |inputs| {
            const sources = try sa.alloc(encoder.table_style_profile.Source, inputs.sources.len + 1);
            @memcpy(sources[0..inputs.sources.len], inputs.sources);
            sources[inputs.sources.len] = .{ .css = css, .base_url = "" };
            break :profile try encoder.table_style_profile.parseSourcesForTargetAlloc(a, sources, target);
        }
        break :profile try encoder.table_style_profile.parseForTargetAlloc(a, css, target);
    };
    errdefer profile.deinit();
    if (id_root_font == null and target == .screen and profile.custom_properties != null) if (snapshot) |bytes|
        try imports.bindIndexedCustomRootFont(sa, &profile, css, bytes, namespaces, page_index, title_index);
    const gadget_proof = if (gadget_inputs) |inputs| try retainGadgetProof(profile.arena.allocator(), inputs.proof) else null;
    return .{ .article_styles = article_styles, .authority = .{
        .profile = profile,
        .provenance = .{
            .wiki = namespaces.wiki,
            .dump_date = namespaces.dump_date,
            .namespace_sha256 = std.fmt.bytesToHex(namespaces.source_sha256, .lower),
            .title = row.title,
            .page_id = row.page_id,
            .revision_id = row.revision_id,
            .revision_timestamp = row.revision_timestamp,
            .content_model = row.content_model,
            .page_index_kind = title_index.kind,
            .page_index_bytes = page_index.len,
            .index_offset = offset,
            .ordinal = dump_source.pageRowRefOrdinal(ref),
            .source = row.source,
            .source_needs_decode = row.source_needs_decode,
            .index_row_sha256 = sha256(line),
            .encoded_source_bytes = raw.len,
            .encoded_source_sha256 = sha256(raw),
            .decoded_source_bytes = css.len,
            .decoded_source_sha256 = sha256(css),
            .stylesheet_imports = if (joined) |value| value.proof else null,
            .default_gadgets = gadget_proof,
            .id_root_font = if (id_root_font) |observation| .{
                .siteinfo_sha256 = observation.siteinfo_sha256,
                .reviewed_defaults_sha256 = std.fmt.bytesToHex(observation.reviewed_defaults_sha256, .lower),
                .stylesheet_snapshot_sha256 = observation.stylesheet_snapshot_sha256,
                .metric_issued = if (profile.custom_properties) |custom| custom.font_article != null else false,
            } else null,
        },
    } };
}

test "explicit stylesheet snapshot rejects absent root namespace and indexed page" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const page_index = "# empty raw page index\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = page_index });
    const dump_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pages.xml", .{tmp.sub_path});
    const index_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-index.tsv", .{tmp.sub_path});
    const titles_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-title-index.bin", .{tmp.sub_path});
    try dump_source.buildPageTitleIndex(io, a, index_path, titles_path);
    const titles = try std.Io.Dir.cwd().readFileAlloc(io, titles_path, a, .limited(4096));
    const title_index = try dump_source.PageTitleIndex.init(titles);
    var source = try dump_source.SourceReader.open(io, a, std.heap.page_allocator, dump_path, .raw_xml, null);
    defer source.deinit();
    var full = try namespace_registry.Registry.init(a, namespace_registry.english_test_fixture);
    defer full.deinit();
    var filtered: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, namespace_registry.english_test_fixture, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "8\t")) continue;
        try filtered.appendSlice(a, line);
        try filtered.append(a, '\n');
    }
    var missing = try namespace_registry.Registry.init(a, filtered.items);
    defer missing.deinit();
    try std.testing.expect(missing.byId(8) == null);
    for ([_]*const namespace_registry.Registry{ &missing, &full }) |catalog| {
        try std.testing.expect((try load(a, catalog, &source, page_index, title_index)) == null);
        const observation = try observeWithImports(a, catalog, &source, page_index, title_index, null);
        try std.testing.expect(observation.authority == null);
        const absence = observation.absence orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, &catalog.source_sha256, &absence.namespace_sha256);
        try std.testing.expectEqual(if (catalog.byId(8) == null)
            encoder.presentation_compile.FigureStylesheetAbsence.namespace_absent else .indexed_common_css_absent, absence.reason);
        try std.testing.expectEqual(page_index.len, absence.page_index_bytes);
        try std.testing.expectEqual(titles.len, absence.title_index_bytes);
        try std.testing.expectError(error.InvalidStylesheetImports,
            loadWithImports(a, catalog, &source, page_index, title_index, "explicit selected snapshot"));
        try std.testing.expectError(error.InvalidStylesheetImports,
            observeWithImports(a, catalog, &source, page_index, title_index, "explicit selected snapshot"));
        var mismatch = title_index;
        mismatch.page_index_size += 1;
        try std.testing.expectError(error.PageTitleIndexMismatch,
            observeWithImports(a, catalog, &source, page_index, mismatch, null));
        const present = "0\t0\tMediaWiki:Common.css\t\t7\t70\t2026-09-01T00:00:00Z\tA\tcss\t8\t1\t0\n";
        const hidden_bytes = try a.dupe(u8, titles);
        std.mem.writeInt(u64, hidden_bytes[40..48], present.len, .little);
        const hidden = try dump_source.PageTitleIndex.init(hidden_bytes);
        try std.testing.expect(try hidden.lookup(present, "MediaWiki:Common.css") == null);
        try std.testing.expectError(error.InvalidTableStylesSource,
            observeWithImports(a, catalog, &source, present, hidden, null));
        if (catalog.byId(8) != null) {
            const unrelated = "0\t0\tMediaWiki:Other.css\t\t7\t70\t2026-09-01T00:00:00Z\tA\tcss\t8\t1\t0\n";
            std.mem.writeInt(u64, hidden_bytes[40..48], unrelated.len, .little);
            const other_index = try dump_source.PageTitleIndex.init(hidden_bytes);
            const other = try observeWithImports(a, catalog, &source, unrelated, other_index, null);
            try std.testing.expect(other.authority == null and other.absence != null);
            try std.testing.expectEqual(encoder.presentation_compile.FigureStylesheetAbsence.indexed_common_css_absent, other.absence.?.reason);
        }
    }
}

test "normal indexed stylesheet loader carries explicit target while legacy callers remain unknown" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const io = std.testing.io;
    const css = "@media print{.readingOnly{text-align:left}}@media screen{.readingOnly{text-align:right}}";
    const page_index = try std.fmt.allocPrint(a, "0\t{d}\tMediaWiki:Common.css\t\t7\t70\t2026-09-01T00:00:00Z\tA\tcss\t8\t1\t0\n", .{css.len});
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = css });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = page_index });
    const dump_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pages.xml", .{tmp.sub_path});
    const index_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-index.tsv", .{tmp.sub_path});
    const title_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-title-index.bin", .{tmp.sub_path});
    try dump_source.buildPageTitleIndex(io, a, index_path, title_path);
    const title_bytes = try std.Io.Dir.cwd().readFileAlloc(io, title_path, a, .limited(4096));
    const title_index = try dump_source.PageTitleIndex.init(title_bytes);
    var source = try dump_source.SourceReader.open(io, a, std.heap.page_allocator, dump_path, .raw_xml, null); defer source.deinit();
    var namespaces = try namespace_registry.Registry.init(a, namespace_registry.english_test_fixture); defer namespaces.deinit();
    var old = (try observeWithImports(a, &namespaces, &source, page_index, title_index, null)).authority.?; defer old.deinit();
    try std.testing.expectEqual(encoder.table_style_profile.ReadingTarget.unknown, old.profile.reading_target);
    try std.testing.expect((try old.profile.resolveAlignment(a, "div", "readingOnly", "", null, "")).unresolved);
    for ([_]encoder.table_style_profile.ReadingTarget{ .screen, .print }) |target| {
        var selected = (try observeWithImportsForTarget(a, &namespaces, &source, page_index, title_index, null, target)).authority.?; defer selected.deinit();
        try std.testing.expectEqual(target, selected.profile.reading_target);
        try std.testing.expectEqualDeep(old.provenance, selected.provenance);
        try std.testing.expectEqualStrings(&sha256(css), &selected.provenance.decoded_source_sha256);
        const alignment = try selected.profile.resolveAlignment(a, "div", "readingOnly", "", null, "");
        try std.testing.expect(!alignment.unresolved);
        try std.testing.expectEqual(if (target == .screen) encoder.presentation_types.CellTextAlign.right else .left, alignment.value.?);
    }
    var mismatched = title_index; mismatched.page_index_size += 1;
    try std.testing.expectError(error.PageTitleIndexMismatch, observeWithImportsForTarget(a, &namespaces, &source, page_index, mismatched, null, .screen));
}

const DefaultGadgetTesting = struct {
    const Page = struct { title: []const u8, model: []const u8, body: []const u8, id: u64, revision: u64, redirect: []const u8 = "" };
    fn observe(a: std.mem.Allocator, pages: []const Page) !Observation {
        var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
        const io = std.testing.io;
        var payload: std.ArrayList(u8) = .empty;
        var index: std.ArrayList(u8) = .empty;
        for (pages) |page| {
            const row = try std.fmt.allocPrint(a, "{d}\t{d}\t{s}\t{s}\t{d}\t{d}\t2026-09-01T00:00:00Z\tFixture\t{s}\t8\t1\t0\n",
                .{payload.items.len, page.body.len, page.title, page.redirect, page.id, page.revision, page.model});
            try index.appendSlice(a, row);
            try payload.appendSlice(a, page.body);
        }
        // Test framing is raw XML with exact decoded retained CSS bodies. The
        // actual multistream source coordinates remain in the provenance receipt.
        try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = payload.items });
        try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = index.items });
        const dump_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pages.xml", .{tmp.sub_path});
        const index_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-index.tsv", .{tmp.sub_path});
        const title_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-title-index.bin", .{tmp.sub_path});
        try dump_source.buildPageTitleIndex(io, a, index_path, title_path);
        const titles = try std.Io.Dir.cwd().readFileAlloc(io, title_path, a, .limited(64 * 1024));
        const title_index = try dump_source.PageTitleIndex.init(titles);
        var reader = try dump_source.SourceReader.open(io, a, std.heap.page_allocator, dump_path, .raw_xml, null); defer reader.deinit();
        var namespaces = try namespace_registry.Registry.init(a, namespace_registry.english_test_fixture); defer namespaces.deinit();
        return observeWithImportsForTarget(a, &namespaces, &reader, index.items, title_index, null, .screen);
    }
};

test "same edition embedded font import preserves selectors and refuses unproved leaves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "/* retained */\n@import url(\"//en.wiktionary.org/w/index.php?title=MediaWiki:Common.css/fonts.css&action=raw&ctype=text/css\");";
    const rules = "html,body{font-family:Example,sans-serif}.test{color:red}";
    const face = "@font-face {\n    font-family: 'Example';\n    src: url(data:application/x-font-woff;charset=utf-8;base64,d09GRg==) format('woff');\n    font-weight: normal;\n    font-style: normal;\n}";
    for ([_][]const u8{ face ++ "\n" ++ face, face ++ "figure{display:none}", face ++ "@import 'foreign.css';", "/* empty */" }, 0..) |leaf, index| {
        const result = try DefaultGadgetTesting.observe(a, &.{
            .{ .title = "MediaWiki:Common.css", .model = "css", .body = root ++ rules, .id = 11, .revision = 12 },
            .{ .title = "MediaWiki:Common.css/fonts.css", .model = "css", .body = leaf, .id = 13, .revision = 14 },
        });
        var authority = result.authority orelse return error.TestUnexpectedResult;
        defer authority.deinit();
        const profile = &authority.profile;
        try std.testing.expect(profile.has_unsupported_rules);
        try std.testing.expectEqual(index != 0, profile.globally_unresolved);
        if (index == 0) {
            try std.testing.expectEqualStrings(leaf, profile.retained_sources[0].css);
            try std.testing.expectEqualStrings(rules, profile.retained_sources[1].css);
            try std.testing.expectEqual(root.len, profile.sources[1].byte_start);
            const wrapper: encoder.table_style_profile.TextElement = .{ .tag = "div", .classes = "mw-content-rtl mw-parser-output", .ancestry_complete = true };
            try std.testing.expect(profile.contentParentEffectsUnchanged(null, &wrapper));
        }
    }
}

test "ordinary indexed default gadget loader retains complete selected KU CSS in server module order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const common = @embedFile("testdata/ku-default-gadgets/Common.css");
    const definitions = @embedFile("testdata/ku-default-gadgets/Gadgets-definition.wikitext");
    const languages = @embedFile("testdata/ku-default-gadgets/Gadget-LanguagesAndScripts.css");
    const palette = @embedFile("testdata/ku-default-gadgets/Gadget-Palette.css");
    const site = @embedFile("testdata/ku-default-gadgets/Gadget-Site.css");
    const tree = @embedFile("testdata/ku-default-gadgets/Gadget-TreeDescs-pagestyles.css");
    const charinsert = @embedFile("testdata/ku-default-gadgets/Gadget-charinsert-styles.css");
    const result = try DefaultGadgetTesting.observe(a, &.{
        .{ .title = "MediaWiki:Common.css", .model = "css", .body = common, .id = 42886, .revision = 6067088 },
        .{ .title = "MediaWiki:Gadgets-definition", .model = "wikitext", .body = definitions, .id = 118586, .revision = 6616497 },
        .{ .title = "MediaWiki:Gadget-LanguagesAndScripts.css", .model = "css", .body = languages, .id = 617854, .revision = 6119164 },
        .{ .title = "MediaWiki:Gadget-Palette.css", .model = "css", .body = palette, .id = 1326302, .revision = 6114669 },
        .{ .title = "MediaWiki:Gadget-Site.css", .model = "css", .body = site, .id = 1324818, .revision = 6614169 },
        .{ .title = "MediaWiki:Gadget-TreeDescs-pagestyles.css", .model = "css", .body = tree, .id = 1359241, .revision = 6531725 },
        .{ .title = "MediaWiki:Gadget-charinsert-styles.css", .model = "css", .body = charinsert, .id = 517122, .revision = 3045758 },
    });
    var authority = result.authority orelse return error.TestUnexpectedResult; defer authority.deinit();
    const proof = authority.provenance.default_gadgets orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 118586), proof.definition.page_id);
    try std.testing.expectEqual(@as(u64, 6616497), proof.definition.revision_id);
    try std.testing.expectEqualStrings(&sha256(definitions), &proof.definition.decoded_source_sha256);
    const expected = [_][]const u8{languages, palette, site, tree, charinsert, common};
    try std.testing.expectEqual(expected.len, authority.profile.retained_sources.len);
    try std.testing.expectEqual(@as(usize, 5), proof.sheets.len);
    for (authority.profile.retained_sources, expected, 0..) |retained, bytes, i| {
        try std.testing.expectEqualStrings(bytes, retained.css);
        try std.testing.expectEqualStrings("", retained.base_url);
        try std.testing.expectEqual(i == 3, retained.unknown_applicability);
        if (i < proof.sheets.len) {
            try std.testing.expectEqualStrings(&sha256(bytes), &proof.sheets[i].indexed.decoded_source_sha256);
            try std.testing.expectEqual(i == 3, proof.sheets[i].unknown_applicability);
        }
    }
    try std.testing.expectEqual(@as(u64, 1324818), proof.sheets[2].indexed.page_id);
    try std.testing.expectEqual(@as(u64, 6614169), proof.sheets[2].indexed.revision_id);
    try std.testing.expect(std.mem.indexOf(u8, site, "break-inside: avoid") != null);
    try std.testing.expect(authority.provenance.stylesheet_imports == null);
}

test "SHN absent default gadget sheets retain case-sensitive titles" {
    for ([_][]const u8{ "Edittools.css", "Palette.css", "LanguagesAndScripts.css" }) |page|
        try std.testing.expect(shnAbsentGadget(page));
    for ([_][]const u8{ "EditTools.css", "Site.css", "DocTabs.css", "TargetedTranslations.css", "zhDialMap.css" }) |page|
        try std.testing.expect(!shnAbsentGadget(page));
}

test "MR missing default gadget sheets require the exact interface census" {
    const first = "0\t1\tमिडियाविकी:Common.css\t\t1\t2\t2026-09-01T00:00:00Z\tFixture\tcss\t8\t1\t0\n";
    const second = "3\t1\tमिडियाविकी:Gadgets-definition\t\t7705\t29407\t2026-09-18T21:16:59Z\tFixture\twikitext\t8\t1\t0\n";
    const expected = sha256("मिडियाविकी:Common.css\t1\t2\nमिडियाविकी:Gadgets-definition\t7705\t29407\n");
    try std.testing.expect(try interfaceCensusMatches(first ++ second, .raw_xml, 2, expected));
    for ([_][]const u8{ first, second ++ first, first ++ first, first ++ second ++ second }) |changed|
        try std.testing.expect(!try interfaceCensusMatches(changed, .raw_xml, 2, expected));
    try std.testing.expect(mrAbsentGadget("column-hacks.css"));
    try std.testing.expect(mrAbsentGadget("MonobookSmallerHeadings.css"));
    try std.testing.expect(!mrAbsentGadget("TabbedLanguages.css"));
    try std.testing.expect(!mrAbsentGadget("TargetedTranslations.css"));
}

test "KAA absent default gadget styles require the complete retained MediaWiki census" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: std.ArrayList(u8) = .empty;
    for (kaa_interface) |page| {
        const row = try std.fmt.allocPrint(a, "0\t1\t{s}\t\t{d}\t{d}\t2026-09-01T00:00:00Z\tFixture\twikitext\t8\t1\t0\n",
            .{ page.title, page.id, page.revision });
        try index.appendSlice(a, row);
    }
    try std.testing.expect(try kaaInterfaceComplete(index.items, .raw_xml));
    const after_first = (std.mem.indexOfScalar(u8, index.items, '\n') orelse unreachable) + 1;
    try std.testing.expect(!try kaaInterfaceComplete(index.items[after_first..], .raw_xml));
    try index.appendSlice(a, "0\t1\tMediaWiki:Gadget-Site.css\t\t999\t999\t2026-09-01T00:00:00Z\tFixture\tcss\t8\t1\t0\n");
    try std.testing.expect(!try kaaInterfaceComplete(index.items, .raw_xml));
    try std.testing.expect(kaaAbsentGadget("Site.css"));
    try std.testing.expect(!kaaAbsentGadget("UTCLiveClock.css"));
    try std.testing.expect(!kaaAbsentGadget("Unknown.css"));
}

test "ordinary default gadget CSS precedes Common and missing redirected or wrong model styles refuse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var pages = [_]DefaultGadgetTesting.Page{
        .{ .title = "MediaWiki:Common.css", .model = "css", .body = ".probe{text-align:right}", .id = 1, .revision = 10 },
        .{ .title = "MediaWiki:Gadgets-definition", .model = "wikitext", .body = "* Site[hidden|default]|Site.css", .id = 2, .revision = 20 },
        .{ .title = "MediaWiki:Gadget-Site.css", .model = "css", .body = ".probe{text-align:left}", .id = 3, .revision = 30 },
    };
    const observed = try DefaultGadgetTesting.observe(a, &pages);
    var authority = observed.authority.?; defer authority.deinit();
    const alignment = try authority.profile.resolveAlignment(a, "div", "probe", "", null, "");
    try std.testing.expect(!alignment.unresolved and alignment.value.? == .right);
    try std.testing.expectError(error.MissingDefaultGadgetStylesheet, DefaultGadgetTesting.observe(a, pages[0..2]));
    pages[2].model = "wikitext";
    try std.testing.expectError(error.InvalidTableStylesSource, DefaultGadgetTesting.observe(a, &pages));
    pages[2].model = "css"; pages[2].redirect = "MediaWiki:Other.css";
    try std.testing.expectError(error.InvalidTableStylesSource, DefaultGadgetTesting.observe(a, &pages));
    pages[1].body = "* Site|Site.css";
    const disabled_result = try DefaultGadgetTesting.observe(a, pages[0..2]);
    var disabled = disabled_result.authority.?; defer disabled.deinit();
    try std.testing.expectEqual(@as(usize, 0), disabled.provenance.default_gadgets.?.sheets.len);
    try std.testing.expectEqual(@as(usize, 1), disabled.profile.retained_sources.len);
}

test "ordinary gadget loader refuses a title index that omits a retained definition" {
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const io = std.testing.io;
    const css = ".probe{text-align:right}";
    const definition = "* Site[default]|Site.css";
    const common_row = try std.fmt.allocPrint(a, "0\t{d}\tMediaWiki:Common.css\t\t1\t10\t2026-09-01T00:00:00Z\tFixture\tcss\t8\t1\t0\n", .{css.len});
    const definition_row = try std.fmt.allocPrint(a, "{d}\t{d}\tMediaWiki:Gadgets-definition\t\t2\t20\t2026-09-01T00:00:00Z\tFixture\twikitext\t8\t1\t0\n", .{css.len, definition.len});
    const full_index = try std.mem.concat(a, u8, &.{common_row, definition_row});
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = css ++ definition });
    // Deliberately omit the second source row when constructing this otherwise
    // valid table, then bind its declared byte size to the complete source index.
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = common_row });
    const dump_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pages.xml", .{tmp.sub_path});
    const index_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-index.tsv", .{tmp.sub_path});
    const title_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-title-index.bin", .{tmp.sub_path});
    try dump_source.buildPageTitleIndex(io, a, index_path, title_path);
    const title_bytes = try std.Io.Dir.cwd().readFileAlloc(io, title_path, a, .limited(4096));
    std.mem.writeInt(u64, title_bytes[40..48], @intCast(full_index.len), .little);
    const title_index = try dump_source.PageTitleIndex.init(title_bytes);
    try std.testing.expect(try title_index.lookup(full_index, "MediaWiki:Common.css") != null);
    try std.testing.expect(try title_index.lookup(full_index, "MediaWiki:Gadgets-definition") == null);
    var reader = try dump_source.SourceReader.open(io, a, std.heap.page_allocator, dump_path, .raw_xml, null); defer reader.deinit();
    var namespaces = try namespace_registry.Registry.init(a, namespace_registry.english_test_fixture); defer namespaces.deinit();
    try std.testing.expectError(error.InvalidTableStylesSource,
        observeWithImportsForTarget(a, &namespaces, &reader, full_index, title_index, null, .screen));
}

test "ordinary default gadget loader preserves retained VI sanitized CSS with exact model provenance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const css = @embedFile("testdata/vi-default-gadgets/Gadget-InflectionTable.css");
    var pages = [_]DefaultGadgetTesting.Page{
        .{ .title = "MediaWiki:Common.css", .model = "css", .body = ".probe{text-align:right}", .id = 1, .revision = 10 },
        .{ .title = "MediaWiki:Gadgets-definition", .model = "wikitext", .body = "* InflectionTable[hidden|default]|InflectionTable.css", .id = 232821, .revision = 2565105 },
        .{ .title = "MediaWiki:Gadget-InflectionTable.css", .model = "sanitized-css", .body = css, .id = 321773, .revision = 2514515 },
    };
    for ([_][]const u8{ "css", "sanitized-css" }) |model| {
        pages[2].model = model;
        const result = try DefaultGadgetTesting.observe(a, &pages);
        var authority = result.authority orelse return error.TestUnexpectedResult; defer authority.deinit();
        const proof = authority.provenance.default_gadgets orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), proof.sheets.len);
        try std.testing.expectEqual(@as(usize, 2), authority.profile.retained_sources.len);
        try std.testing.expectEqualStrings(css, authority.profile.retained_sources[0].css);
        try std.testing.expectEqualStrings(pages[0].body, authority.profile.retained_sources[1].css);
        try std.testing.expect(!proof.sheets[0].unknown_applicability);
        const indexed = proof.sheets[0].indexed;
        try std.testing.expectEqualStrings(model, indexed.content_model);
        try std.testing.expectEqualStrings(pages[2].title, indexed.title);
        try std.testing.expectEqual(@as(u64, 321773), indexed.page_id);
        try std.testing.expectEqual(@as(u64, 2514515), indexed.revision_id);
        try std.testing.expectEqual(css.len, indexed.encoded_source_bytes);
        try std.testing.expectEqual(css.len, indexed.decoded_source_bytes);
        try std.testing.expectEqualStrings(&sha256(css), &indexed.encoded_source_sha256);
        try std.testing.expectEqualStrings(&sha256(css), &indexed.decoded_source_sha256);
        try std.testing.expect(!indexed.source_needs_decode);
    }
    for ([_][]const u8{ "wikitext", "javascript", "json", "unknown-css" }) |model| {
        pages[2].model = model;
        try std.testing.expectError(error.InvalidTableStylesSource, DefaultGadgetTesting.observe(a, &pages));
    }
    pages[2].model = "sanitized-css";
    pages[2].redirect = "MediaWiki:Other.css";
    try std.testing.expectError(error.InvalidTableStylesSource, DefaultGadgetTesting.observe(a, &pages));
    pages[2].redirect = "";
    pages[1].model = "sanitized-css";
    try std.testing.expectError(error.InvalidTableStylesSource, DefaultGadgetTesting.observe(a, &pages));
}

test "Amharic screen observation joins indexed absence and exact article without extending the edition stylesheet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ns = try namespace_registry.Registry.init(a, @embedFile("testdata/am-screen-observation/namespace-registry.tsv"));
    defer ns.deinit();
    var bytes: std.Io.Reader = .fixed(@embedFile("testdata/am-screen-observation/stylesheet-imports.json.gz"));
    var inflater: std.compress.flate.Decompress = .init(&bytes, .gzip, &.{});
    const snapshot = try inflater.reader.allocRemaining(a, .limited(512 * 1024));
    try std.testing.expect(inflater.err == null and inflater.state == .end);
    const index_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-index.tsv", .{tmp.sub_path});
    const title_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-title-index.bin", .{tmp.sub_path});
    const dump_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pages.xml", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = "x" });
    var reader = try dump_source.SourceReader.open(io, a, std.heap.page_allocator, dump_path, .raw_xml, null);
    defer reader.deinit();
    const article = "0\t1\tወደር\t\t2282\t17547\t2026-09-01T00:00:00Z\tFixture\twikitext\t0\t1\t0\n";
    for ([_][]const u8{article,
        "0\t1\tወደር\t\t2282\t17548\t2026-09-01T00:00:00Z\tFixture\twikitext\t0\t1\t0\n",
        "0\t1\tother\t\t2282\t17547\t2026-09-01T00:00:00Z\tFixture\twikitext\t0\t1\t0\n",
    }, 0..) |index, i| {
        try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = index });
        if (i != 0) try tmp.dir.deleteFile(io, "page-title-index.bin");
        try dump_source.buildPageTitleIndex(io, a, index_path, title_path);
        const titles = try dump_source.PageTitleIndex.init(try tmp.dir.readFileAlloc(io, "page-title-index.bin", a, .limited(64 * 1024)));
        if (i != 0) {
            try std.testing.expectError(error.InvalidStylesheetImports, observeWithImportsForTarget(a, &ns, &reader, index, titles, snapshot, .screen));
            continue;
        }
        var observation = try observeWithImportsForTarget(a, &ns, &reader, index, titles, snapshot, .screen);
        try std.testing.expect(observation.authority == null and observation.absence.?.reason == .indexed_common_css_absent);
        const joined = &observation.screen_styles.?;
        defer joined.profile.deinit();
        try std.testing.expectEqual(@as(usize, 0), joined.proof.sources.len);
        try std.testing.expectEqual(@as(u64, 17547), joined.proof.custom.?.article.?.revision_id);
        const custom = joined.profile.custom_properties.?;
        try std.testing.expect(custom.appliesTo("ወደር") and !custom.appliesTo("other"));
        const color = try encoder.table_style_profile.customColorValue(a, custom.root_environment, "var(--background-color-progressive-subtle, #f1f4fd)");
        try std.testing.expect(color == .known);
        try std.testing.expectEqualStrings("#e8eeff", color.known);
        try std.testing.expectError(error.InvalidStylesheetImports, observeWithImportsForTarget(a, &ns, &reader, index, titles, snapshot, .print));
    }
}

test "KU retained leker188 with local default gadgets diagnoses table binding" {
    // This is one retained Document invocation, not a normal dump/expander replay.
    // The page bytes and conversion context are authentic; the six local CSS
    // sources retain their normal module order and conditional applicability.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const D = encoder.presentation_document;
    const Read = struct {
        fn exact(allocator: std.mem.Allocator, path: []const u8, size: usize, digest: []const u8) ![]const u8 {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(128 * 1024));
            try std.testing.expectEqual(size, bytes.len);
            try std.testing.expectEqualStrings(digest, &sha256(bytes));
            return bytes;
        }
    };
    _ = io;
    const base = "compiler/src/encoder/testdata/ku-leker-display188/";
    const source = try Read.exact(a, base ++ "failure-00000001-expanded.wikitext", 63138,
        "17bb4950b4668e809523de89ee496da7e541b5b784370fbf68cc68f0775e0e2c");
    const display = try Read.exact(a, base ++ "failure-00000001-display-title.wikitext", 32,
        "27d38988c4992a05e01bf0488ce1aec68919b335502b2b365dc31078dc5f3468");
    const capture = try Read.exact(a, base ++ "capture.json", 7177,
        "37881cfd4f29900e39a5870f0f7acc1a9d3da283af171ce2de3fa1132dba84c8");
    const namespaces = try Read.exact(a, base ++ "metadata/namespace-registry.tsv", 3840,
        "d52c0c1b2684e236567955191d4d0ed0360eb518ae1b85c5eda5718e114efb83");
    const site = try Read.exact(a, base ++ "metadata/namespace-siteinfo.raw.json", 6123,
        "f993d95042a6345607e52a273359074d774197a9f212f2cb39cdd249a9d2be8a");
    const switches = try Read.exact(a, base ++ "metadata/behavior-switches.tsv", 1098,
        "2d9ec3e9f061ac41661c34a58fbf9595be01cab9e3c8127cb5aff00b2f3b089c");
    try std.testing.expectEqualStrings("{|", source[59982..59984]);
    try std.testing.expectEqualStrings("<span style=\"border-bottom: 1px dotted #555555; \">yj.</span>", source[60202..60262]);
    var ns = try namespace_registry.Registry.init(a, namespaces);
    defer ns.deinit();
    try ns.attachLanguageConversion(site);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, capture, .{});
    defer parsed.deinit();
    const manual = parsed.value.object.get("manual_conversion_context") orelse return error.TestUnexpectedResult;
    const retained = try std.json.parseFromValueLeaky(namespace_registry.ManualConversionContext, a, manual, .{});
    try std.testing.expectEqualStrings(ns.manual_conversion_context.?.source_core, retained.source_core);
    try std.testing.expectEqualStrings(ns.manual_conversion_context.?.source_converter_sha256, retained.source_converter_sha256);
    try std.testing.expectEqualStrings(ns.manual_conversion_context.?.siteinfo_sha256, retained.siteinfo_sha256);
    ns.manual_conversion_context = retained;
    var behavior = try namespace_registry.behavior_switches.Registry.init(a, switches, ns.wiki, ns.dump_date, ns.content_language, ns.source_sha256);
    defer behavior.deinit();
    const sheets = [_]encoder.table_style_profile.Source{
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-LanguagesAndScripts.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-Palette.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-Site.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-TreeDescs-pagestyles.css"), .base_url = "", .unknown_applicability = true },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-charinsert-styles.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Common.css"), .base_url = "" },
    };
    var profile = try encoder.table_style_profile.parseSourcesForTargetAlloc(a, &sheets, .screen);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 6), profile.retained_sources.len);
    var report: D.Fallbacks = .{};
    std.debug.print("KU_LOCAL_CONTEXT begin page=867 revision=6426542 source_bytes={d} sheets={d} table_offset=59982 fragment_offset=60202 ordinary_provider_replay=false\n", .{source.len, sheets.len});
    const bytes = D.compileReportedWithOptionsAndPhasesAndTableStylesAlloc(a, "lêker", .language, "Kurmancî", "ku",
        D.MissingText.untracked(source), .{ .source = display, .page_title = "lêker" }, .{}, &ns, &behavior, null, &report, null, &profile) catch |failure| {
        std.debug.print("KU_LOCAL_CONTEXT result={s} records=0 ordinary_provider_replay=false\n", .{@errorName(failure)});
        return failure;
    };
    const stored = try encoder.presentation_codec.decodeAlloc(a, bytes, "lêker", .language, .{ .heading = "Kurmancî", .code = "ku" });
    try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(a, stored));
    std.debug.print("KU_LOCAL_CONTEXT result=DocumentCompiled bytes={d} sections={d} ordinary_provider_replay=false\n", .{bytes.len, stored.entry.sections.len});
}

test "KU retained leker188 parser-output owner diagnoses table binding" {
    // Retained expanded bytes use the maintained Writer parser-output root API.
    // This is a component context reconstruction, not a normal dump/expander replay.
    // The page bytes and conversion context are authentic; the six local CSS
    // sources retain their normal module order and conditional applicability.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const D = encoder.presentation_document;
    const Read = struct {
        fn exact(allocator: std.mem.Allocator, path: []const u8, size: usize, digest: []const u8) ![]const u8 {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(128 * 1024));
            try std.testing.expectEqual(size, bytes.len);
            try std.testing.expectEqualStrings(digest, &sha256(bytes));
            return bytes;
        }
    };
    _ = io;
    const base = "compiler/src/encoder/testdata/ku-leker-display188/";
    const source = try Read.exact(a, base ++ "failure-00000001-expanded.wikitext", 63138,
        "17bb4950b4668e809523de89ee496da7e541b5b784370fbf68cc68f0775e0e2c");
    const display = try Read.exact(a, base ++ "failure-00000001-display-title.wikitext", 32,
        "27d38988c4992a05e01bf0488ce1aec68919b335502b2b365dc31078dc5f3468");
    const capture = try Read.exact(a, base ++ "capture.json", 7177,
        "37881cfd4f29900e39a5870f0f7acc1a9d3da283af171ce2de3fa1132dba84c8");
    const namespaces = try Read.exact(a, base ++ "metadata/namespace-registry.tsv", 3840,
        "d52c0c1b2684e236567955191d4d0ed0360eb518ae1b85c5eda5718e114efb83");
    const site = try Read.exact(a, base ++ "metadata/namespace-siteinfo.raw.json", 6123,
        "f993d95042a6345607e52a273359074d774197a9f212f2cb39cdd249a9d2be8a");
    const switches = try Read.exact(a, base ++ "metadata/behavior-switches.tsv", 1098,
        "2d9ec3e9f061ac41661c34a58fbf9595be01cab9e3c8127cb5aff00b2f3b089c");
    try std.testing.expectEqualStrings("{|", source[59982..59984]);
    try std.testing.expectEqualStrings("<span style=\"border-bottom: 1px dotted #555555; \">yj.</span>", source[60202..60262]);
    var ns = try namespace_registry.Registry.init(a, namespaces);
    defer ns.deinit();
    try ns.attachLanguageConversion(site);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, capture, .{});
    defer parsed.deinit();
    const manual = parsed.value.object.get("manual_conversion_context") orelse return error.TestUnexpectedResult;
    const retained = try std.json.parseFromValueLeaky(namespace_registry.ManualConversionContext, a, manual, .{});
    try std.testing.expectEqualStrings(ns.manual_conversion_context.?.source_core, retained.source_core);
    try std.testing.expectEqualStrings(ns.manual_conversion_context.?.source_converter_sha256, retained.source_converter_sha256);
    try std.testing.expectEqualStrings(ns.manual_conversion_context.?.siteinfo_sha256, retained.siteinfo_sha256);
    ns.manual_conversion_context = retained;
    var behavior = try namespace_registry.behavior_switches.Registry.init(a, switches, ns.wiki, ns.dump_date, ns.content_language, ns.source_sha256);
    defer behavior.deinit();
    const sheets = [_]encoder.table_style_profile.Source{
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-LanguagesAndScripts.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-Palette.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-Site.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-TreeDescs-pagestyles.css"), .base_url = "", .unknown_applicability = true },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Gadget-charinsert-styles.css"), .base_url = "" },
        .{ .css = @embedFile("testdata/ku-default-gadgets/Common.css"), .base_url = "" },
    };
    var profile = try encoder.table_style_profile.parseSourcesForTargetAlloc(a, &sheets, .screen);
    defer profile.deinit();
    try std.testing.expectEqual(@as(usize, 6), profile.retained_sources.len);
    var report: D.Fallbacks = .{};
    std.debug.print("KU_PARSER_OUTPUT_CONTEXT begin page=867 revision=6426542 source_bytes={d} sheets={d} table_offset=59982 fragment_offset=60202 ordinary_provider_replay=false\n", .{source.len, sheets.len});
    const bytes = D.compileClassifiedWithHeadingAnchorsAndSourceMediaRootAlloc(a, "lêker", .language, "Kurmancî", "ku",
        D.MissingText.untracked(source), .{ .source = display, .page_title = "lêker" }, .{}, &ns, &behavior, null, .{}, &report, null, &.{}, null, &.{}, null, &profile, null, .parser_output) catch |failure| {
        std.debug.print("KU_PARSER_OUTPUT_CONTEXT result={s} records=0 ordinary_provider_replay=false\n", .{@errorName(failure)});
        return failure;
    };
    const stored = try encoder.presentation_codec.decodeAlloc(a, bytes, "lêker", .language, .{ .heading = "Kurmancî", .code = "ku" });
    try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(a, stored));
    std.debug.print("KU_PARSER_OUTPUT_CONTEXT result=DocumentCompiled bytes={d} sections={d} ordinary_provider_replay=false\n", .{bytes.len, stored.entry.sections.len});
}


test "explicit ID root font ordinary hook refuses missing or non screen root authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const index = "# empty raw page index\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "pages.xml", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = index });
    const source_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pages.xml", .{tmp.sub_path});
    const index_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-index.tsv", .{tmp.sub_path});
    const titles_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/page-title-index.bin", .{tmp.sub_path});
    try dump_source.buildPageTitleIndex(io, a, index_path, titles_path);
    const titles_bytes = try std.Io.Dir.cwd().readFileAlloc(io, titles_path, a, .limited(4096));
    const titles = try dump_source.PageTitleIndex.init(titles_bytes);
    var source = try dump_source.SourceReader.open(io, a, std.heap.page_allocator, source_path, .raw_xml, null);
    defer source.deinit();
    var ns = try namespace_registry.Registry.init(a, @embedFile("testdata/id-swadesh-jawa/namespace-registry.tsv"));
    defer ns.deinit();
    const observation: imports.IdWmf6RootFontObservation = .{
        .reviewed_defaults_sha256 = @splat(0), .siteinfo_raw = "",
        .siteinfo_sha256 = @splat(0), .stylesheet_snapshot_sha256 = @splat(0) };
    // These exercise public routing refusal, never a synthetic positive metric.
    try std.testing.expectError(error.InvalidStylesheetImports,
        observeWithImportsForTargetWithIdRootFont(a, &ns, &source, index, titles, null, .screen, observation));
    try std.testing.expectError(error.InvalidStylesheetImports,
        observeWithImportsForTargetWithIdRootFont(a, &ns, &source, index, titles, "{}", .unknown, observation));
    try std.testing.expectError(error.InvalidStylesheetImports,
        observeWithImportsForTargetWithIdRootFont(a, &ns, &source, index, titles, "{}", .screen, observation));
    const legacy = try observeWithImportsForTarget(a, &ns, &source, index, titles, null, .screen);
    try std.testing.expect(legacy.authority == null and legacy.absence != null);
}

test "default gadget resolves CSS database keys to indexed titles without changing module names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pages = [_]DefaultGadgetTesting.Page{
        .{ .title = "MediaWiki:Common.css", .model = "css", .body = ".other{text-align:right}", .id = 1, .revision = 10 },
        .{ .title = "MediaWiki:Gadgets-definition", .model = "wikitext", .body = "* frwiki_infobox_v3[default|hidden]|frwiki_infobox_v3.css", .id = 2, .revision = 20 },
        .{ .title = "MediaWiki:Gadget-frwiki infobox v3.css", .model = "css", .body = ".probe{text-align:left}", .id = 3, .revision = 30 },
    };
    const observed = try DefaultGadgetTesting.observe(a, &pages);
    var authority = observed.authority.?;
    defer authority.deinit();
    const sheets = authority.provenance.default_gadgets.?.sheets;
    try std.testing.expectEqual(@as(usize, 1), sheets.len);
    try std.testing.expectEqualStrings("frwiki_infobox_v3", sheets[0].module);
    try std.testing.expectEqual(@as(u64, 30), sheets[0].indexed.revision_id);
    const alignment = try authority.profile.resolveAlignment(a, "div", "probe", "", null, "");
    try std.testing.expect(!alignment.unresolved and alignment.value.? == .left);
    try std.testing.expectError(error.MissingDefaultGadgetStylesheet, DefaultGadgetTesting.observe(a, pages[0..2]));
}
