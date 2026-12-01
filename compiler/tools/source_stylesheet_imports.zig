//! Build-only join of an explicitly selected, replayed stylesheet snapshot.
//! No fetching, CSS execution or reader dependency is introduced here.
const std = @import("std");
const styles = @import("encoder").table_style_profile;
const A = std.mem.Allocator;
const leaf_url = "https://www.mediawiki.org/w/index.php?title=MediaWiki:Gadget-enwp-boxes.css&action=raw&ctype=text/css";
const root_url = "https://pt.wiktionary.org/w/index.php?title=MediaWiki:Common.css&action=raw&ctype=text/css";
const ImportProfile = struct {
    leaf_url: []const u8,
    root_url: []const u8,
    resource_wiki: []const u8,
    resource_title: []const u8,
    media_groups: bool = false,
};
fn importProfile(wiki: []const u8) ?ImportProfile {
    if (std.mem.eql(u8, wiki, "ptwiktionary")) return .{
        .leaf_url = leaf_url, .root_url = root_url,
        .resource_wiki = "mediawikiwiki", .resource_title = "MediaWiki:Gadget-enwp-boxes.css",
    };
    if (std.mem.eql(u8, wiki, "jvwiktionary")) return .{
        .leaf_url = "https://jv.wikipedia.org/w/index.php?title=MediaWiki:Common.css&action=raw&ctype=text/css",
        .root_url = "https://jv.wiktionary.org/w/index.php?title=MediaWiki:Common.css&action=raw&ctype=text/css",
        .resource_wiki = "jvwiki", .resource_title = "MédhiaWiki:Common.css", .media_groups = true,
    };
    return null;
}

pub const max_snapshot_bytes = 2 * 1024 * 1024;

pub const Root = struct {
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: []const u8,
    page_id: u64,
    revision_id: u64,
};
pub const Proof = struct {
    snapshot_sha256: [64]u8,
    resource_sha256: [64]u8,
    page_id: u64 = 0,
    revision_id: u64 = 0,
    core: ?CoreProof = null,
    custom: ?CustomProof = null,
    url: []const u8 = leaf_url,
    joined: bool,
    sources: []const styles.SourceRange = &.{},
    pub fn jsonStringify(self: Proof, jw: anytype) !void {
        if (self.custom) |custom| {
            try jw.write(.{ .schema = "wikidict.custom-property-style-join.v1", .snapshot_sha256 = self.snapshot_sha256[0..], .joined = self.joined, .custom = custom, .sources = self.sources });
            return;
        }
        if (self.core) |core| {
            try jw.write(.{ .schema = "wikidict.core-default-style-join.v1",
                .snapshot_sha256 = self.snapshot_sha256[0..], .projection_sha256 = self.resource_sha256[0..],
                .joined = self.joined, .core = core, .sources = self.sources });
            return;
        }
        try jw.write(.{ .schema = "wikidict.stylesheet-import-join.v1",
            .snapshot_sha256 = self.snapshot_sha256[0..], .resource_sha256 = self.resource_sha256[0..],
            .page_id = self.page_id, .revision_id = self.revision_id, .url = self.url, .joined = self.joined, .sources = self.sources });
    }
};
pub const Joined = struct { profile: styles.Profile, proof: Proof, indexed_box: ?IndexedBoxSource = null };
const Snapshot = struct {
    schema: []const u8,
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: []const u8,
    root_css_sha256: []const u8,
    root_page_id: u64,
    root_revision_id: u64,
    import: struct { start: usize, end: usize, authored_url: []const u8, resolved_url: []const u8 },
    resource: struct {
        url: []const u8,
        base_url: []const u8,
        css_bytes: usize,
        css_sha256: []const u8,
        css: []const u8,
        revision: struct {
            wiki: []const u8,
            title: []const u8,
            page_id: u64,
            revision_id: u64,
            revision_timestamp: []const u8,
            content_model: []const u8,
            source_sha1: []const u8,
        },
    },
};
fn sha256(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn skipSpaceComments(css: []const u8, start: usize) ?usize {
    var at = start;
    while (at < css.len) {
        if (std.mem.indexOfScalar(u8, " \t\r\n\x0c", css[at]) != null) {
            at += 1;
        } else if (std.mem.startsWith(u8, css[at..], "/*")) {
            at = (std.mem.indexOfPos(u8, css, at + 2, "*/") orelse return null) + 2;
        } else break;
    }
    return at;
}
fn firstImportMatches(css: []const u8, selected: Snapshot, import_profile: ImportProfile) bool {
    const import = selected.import;
    if (import.start >= import.end or import.end > css.len or
        (skipSpaceComments(css, 0) orelse return false) != import.start) return false;
    var at = import.start;
    if (css.len - at < 8 or !std.ascii.eqlIgnoreCase(css[at..][0..7], "@import") or
        std.mem.indexOfScalar(u8, " \t\r\n\x0c", css[at + 7]) == null) return false;
    at = skipSpaceComments(css, at + 7) orelse return false;
    if (at >= css.len or (css[at] != '"' and css[at] != '\'')) return false;
    const quote = css[at];
    at += 1;
    const begin = at;
    while (at < css.len and css[at] != quote) : (at += 1) {
        if (css[at] < 32 or css[at] == '\\') return false;
    }
    if (at >= css.len or !std.mem.eql(u8, css[begin..at], import.authored_url)) return false;
    at = skipSpaceComments(css, at + 1) orelse return false;
    return at < css.len and css[at] == ';' and at + 1 == import.end and
        (std.mem.eql(u8, import.authored_url, import_profile.leaf_url) or
        std.mem.eql(u8, import.authored_url, import_profile.leaf_url[6..])) and
        std.mem.eql(u8, import.resolved_url, import_profile.leaf_url);
}
fn flatLeaf(css: []const u8) bool {
    return leafDependenciesKnown(css, false);
}
fn leafDependenciesKnown(css: []const u8, media_groups: bool) bool {
    // Unsupported at-rules, charset/namespace scopes and imports retain the
    // root dependency. Comments and strings do not manufacture import edges.
    // The explicit JV profile additionally carries media groups to the parser.
    var at: usize = 0;
    while (at < css.len) {
        if (std.mem.startsWith(u8, css[at..], "/*")) {
            at = (std.mem.indexOfPos(u8, css, at + 2, "*/") orelse return false) + 2;
        } else if (css[at] == '"' or css[at] == '\'') {
            const quote = css[at];
            at += 1;
            while (at < css.len and css[at] != quote) {
                if (css[at] == '\\') {
                    if (at + 1 >= css.len) return false;
                    at += 2;
                } else at += 1;
            }
            if (at == css.len) return false;
            at += 1;
        } else {
            if (css[at] == '@') {
                // JV's captured leaf contains media groups. The existing profile
                // parser keeps every conditional declaration uncertain; no media
                // condition is stripped or assumed. All other at-rules, including
                // nested imports, keep the original root import unresolved.
                if (!media_groups or css.len - at < 7 or !std.ascii.eqlIgnoreCase(css[at..][0..6], "@media") or
                    std.mem.indexOfScalar(u8, " \t\r\n\x0c", css[at + 6]) == null) return false;
                at += 6;
                continue;
            }
            at += 1;
        }
    }
    return true;
}

pub fn joinAlloc(a: A, root_css: []const u8, root: Root, snapshot_bytes: []const u8) !Joined {
    return joinForTargetAlloc(a, root_css, root, snapshot_bytes, .unknown);
}

pub fn joinForTargetAlloc(a: A, root_css: []const u8, root: Root, snapshot_bytes: []const u8, target: styles.ReadingTarget) !Joined {
    if (snapshot_bytes.len > max_snapshot_bytes) return error.InvalidStylesheetImports;
    const header = try std.json.parseFromSlice(struct { schema: []const u8 }, a, snapshot_bytes, .{ .ignore_unknown_fields = true });
    defer header.deinit();
    if (std.mem.eql(u8, header.value.schema, custom_schema)) return joinCustomAlloc(a, root_css, root, snapshot_bytes, target);
    if (std.mem.eql(u8, header.value.schema, core_schema)) return joinCoreAlloc(a, root_css, root, snapshot_bytes, target);
    return joinImportAlloc(a, root_css, root, snapshot_bytes, target);
}
fn joinImportAlloc(a: A, root_css: []const u8, root: Root, snapshot_bytes: []const u8, target: styles.ReadingTarget) !Joined {
    const import_profile = importProfile(root.wiki) orelse return error.InvalidStylesheetImports;
    if (snapshot_bytes.len > max_snapshot_bytes) return error.InvalidStylesheetImports;
    const parsed = try std.json.parseFromSlice(Snapshot, a, snapshot_bytes, .{});
    defer parsed.deinit();
    const value = parsed.value;
    const resource = value.resource;
    const revision = resource.revision;
    const root_hash = sha256(root_css);
    const leaf_hash = sha256(resource.css);
    var sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(resource.css, &sha1, .{});
    const expected_base = try std.fmt.allocPrint(a, "{s}&oldid={d}", .{ import_profile.leaf_url, revision.revision_id });
    defer a.free(expected_base);
    if (!std.mem.eql(u8, value.schema, "wikidict.stylesheet-imports.v1") or
        !std.mem.eql(u8, value.wiki, root.wiki) or !std.mem.eql(u8, value.dump_date, root.dump_date) or
        !std.mem.eql(u8, value.namespace_sha256, root.namespace_sha256) or
        !std.mem.eql(u8, value.root_css_sha256, &root_hash) or value.root_page_id != root.page_id or value.root_revision_id != root.revision_id or
        !std.mem.eql(u8, resource.url, import_profile.leaf_url) or !std.mem.eql(u8, resource.base_url, expected_base) or
        !std.mem.eql(u8, revision.wiki, import_profile.resource_wiki) or !std.mem.eql(u8, revision.title, import_profile.resource_title) or
        !std.mem.eql(u8, revision.content_model, "css") or revision.page_id == 0 or revision.revision_id == 0 or
        revision.revision_timestamp.len != 20 or !std.mem.eql(u8, revision.source_sha1, &std.fmt.bytesToHex(sha1, .lower)) or
        resource.css.len > 1024 * 1024 or resource.css_bytes != resource.css.len or
        !std.mem.eql(u8, resource.css_sha256, &leaf_hash) or !std.unicode.utf8ValidateSlice(resource.css) or
        !firstImportMatches(root_css, value, import_profile)) return error.InvalidStylesheetImports;
    var proof: Proof = .{ .snapshot_sha256 = sha256(snapshot_bytes), .resource_sha256 = leaf_hash,
        .page_id = revision.page_id, .revision_id = revision.revision_id, .url = import_profile.leaf_url, .joined = false };
    if (!leafDependenciesKnown(resource.css, import_profile.media_groups)) return .{ .profile = try styles.parseForTargetAlloc(a, root_css, target), .proof = proof };
    const segments = [_]styles.Source{
        .{ .css = root_css[0..value.import.start], .base_url = import_profile.root_url },
        .{ .css = resource.css, .base_url = resource.base_url },
        .{ .css = root_css[value.import.end..], .base_url = import_profile.root_url, .byte_start = value.import.end },
    };
    const profile = styles.parseSourcesForTargetAlloc(a, &segments, target) catch |err| switch (err) {
        error.StyleProfileLimit => return .{ .profile = try styles.parseForTargetAlloc(a, root_css, target), .proof = proof },
        else => return err,
    };
    proof.joined = true;
    proof.sources = profile.sources;
    return .{ .profile = profile, .proof = proof };
}

const StylesheetJoinFixture = struct {
    const css = @embedFile("testdata/pt-css-imports/root.css");
    const snapshot = @embedFile("testdata/pt-css-imports/snapshot.json");
    const root: Root = .{ .wiki = "ptwiktionary", .dump_date = "20261001",
        .namespace_sha256 = "0be9885f8402569c0f3195705b605628871f8c5e98e0f683cd3b6e72450f20a8",
        .page_id = 56264, .revision_id = 3258806 };
    fn replacement(a: A, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSlice(Snapshot, a, snapshot, .{});
        defer parsed.deinit();
        var value = parsed.value;
        value.resource.css = body;
        value.resource.css_bytes = body.len;
        const hash = sha256(body);
        value.resource.css_sha256 = &hash;
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(body, &digest, .{});
        const sha1 = std.fmt.bytesToHex(digest, .lower);
        value.resource.revision.source_sha1 = &sha1;
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
};

test "actual PT stylesheet snapshot binds exact root source revision and imported table paint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = StylesheetJoinFixture;
    var joined = try joinAlloc(a, F.css, F.root, F.snapshot);
    defer joined.profile.deinit();
    try std.testing.expect(joined.proof.joined);
    try std.testing.expect(!joined.profile.globally_unresolved);
    try std.testing.expectEqual(@as(u64, 93693), joined.proof.page_id);
    try std.testing.expectEqual(@as(u64, 8118810), joined.proof.revision_id);
    try std.testing.expectEqualStrings("46589d15c0d8d2d7835b084afae90188691ab029d9e4cb1c890a26031045722c", &joined.proof.resource_sha256);
    const table = try joined.profile.resolveTableWithContext(a, 0, "cmbox", .{ .ancestor_classes = "", .own_id = "" }, null, "");
    const unknown = try joined.profile.resolveTable(a, 0, "cmbox", null, "");
    try std.testing.expect(unknown.unresolved);
    try std.testing.expect(unknown.style == null or unknown.style.?.background == null);
    const matching = try joined.profile.resolveTableWithContext(a, 0, "cmbox", .{ .ancestor_classes = "", .own_id = "nsselect" }, null, "");
    try std.testing.expectEqualStrings("#f8fcff", matching.style.?.background.?);
    try std.testing.expectEqualStrings("#dfe8ff", table.style.?.background.?);
    try std.testing.expectEqual(@import("encoder").presentation_types.BorderCollapse.collapse, table.style.?.collapse.?);
    // Bind the authenticated imported rule through ordinary parsed table tags,
    // not only the explicit low-level context API. The reference adds only the
    // already-proved paint as an inline declaration, preserving IDs and actions.
    const encoder = @import("encoder");
    for ([_]struct { attrs: []const u8, color: []const u8 }{
        .{ .attrs = "class=cmbox", .color = "#dfe8ff" },
        .{ .attrs = "class=cmbox id=nsselect", .color = "#f8fcff" },
        .{ .attrs = "class=cmbox id=Nsselect", .color = "#dfe8ff" },
    }) |case| {
        errdefer std.debug.print("joined PT table attrs={s} paint={s}\n", .{ case.attrs, case.color });
        const source = try std.fmt.allocPrint(a, "{{| {s}\n| [[Visible|paint]] [https://example.test action]\n|}}", .{case.attrs});
        const reference = try std.fmt.allocPrint(a, "{{| {s} style='background:{s}!important'\n| [[Visible|paint]] [https://example.test action]\n|}}", .{case.attrs, case.color});
        var renderer: encoder.presentation_compile.Renderer = .{ .a = a, .context = .{ .table_styles = &joined.profile } };
        var control: encoder.presentation_compile.Renderer = .{ .a = a, .context = .{ .table_styles = &joined.profile } };
        const blocks = try renderer.renderBody(source);
        const control_blocks = try control.renderBody(reference);
        try std.testing.expectEqual(@as(usize, 1), blocks.len);
        const rendered = blocks[0].table.?;
        try std.testing.expectEqualStrings(case.color, rendered.style.?.background.?);
        try std.testing.expectEqual(encoder.presentation_types.BorderCollapse.collapse, rendered.style.?.collapse.?);
        try std.testing.expectEqual(@as(usize, 1), rendered.rows.len);
        try std.testing.expectEqual(@as(usize, 1), rendered.rows[0].cells.len);
        var internal: usize = 0;
        var external: usize = 0;
        var text: std.ArrayList(u8) = .empty;
        for (rendered.rows[0].cells[0].spans) |span| {
            try text.appendSlice(a, span.text);
            if (span.kind == .link) {
                try std.testing.expectEqualStrings("Visible", span.target);
                internal += 1;
            }
            if (span.kind == .external_link) {
                try std.testing.expectEqualStrings("https://example.test", span.target);
                external += 1;
            }
        }
        try std.testing.expectEqualStrings("paint action", text.items);
        try std.testing.expectEqual(@as(usize, 1), internal);
        try std.testing.expectEqual(@as(usize, 1), external);
        const Section = struct { level: u8 = 2, title: []const u8 = "Portuguese", blocks: @TypeOf(blocks) };
        const sections = [_]Section{.{ .blocks = blocks }};
        const reference_sections = [_]Section{.{ .blocks = control_blocks }};
        const bytes = try encoder.presentation_codec.encodeBuildAlloc(a, &[_]encoder.presentation_compile.Span{}, &sections, encoder.presentation_types.Layout{}, try renderer.finishReferences(), renderer.media.items);
        const reference_bytes = try encoder.presentation_codec.encodeBuildAlloc(a, &[_]encoder.presentation_compile.Span{}, &reference_sections, encoder.presentation_types.Layout{}, try control.finishReferences(), control.media.items);
        try std.testing.expectEqualSlices(u8, reference_bytes, bytes);
        const decoded = try encoder.presentation_codec.decodeAlloc(a, bytes, "joined paint", .language, .{ .code = "pt", .heading = "Portuguese" });
        try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(a, decoded));
    }

    var absent = try styles.parseAlloc(a, F.css);
    defer absent.deinit();
    try std.testing.expect(absent.globally_unresolved);
    try std.testing.expect((try absent.resolveTable(a, 0, "cmbox", null, "")).style == null);
}

test "stylesheet join rejects mismatched authority hashes and wrong exact import target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = StylesheetJoinFixture;
    var wrong_root = F.root;
    wrong_root.revision_id += 1;
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, wrong_root, F.snapshot));
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css[0 .. F.css.len - 1], F.root, F.snapshot));
    const parsed = try std.json.parseFromSlice(Snapshot, a, F.snapshot, .{});
    defer parsed.deinit();
    var value = parsed.value;
    value.resource.css = "changed without a matching digest";
    const changed = try std.json.Stringify.valueAlloc(a, value, .{});
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, F.root, changed));
    value = parsed.value;
    value.resource.url = "https://www.mediawiki.org/unrequested.css";
    const redirected = try std.json.Stringify.valueAlloc(a, value, .{});
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, F.root, redirected));
    value = parsed.value;
    value.import.start += 1;
    const moved = try std.json.Stringify.valueAlloc(a, value, .{});
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, F.root, moved));
}

test "nested missing conditional cyclic and sheet-local at rules keep original import unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = StylesheetJoinFixture;
    for ([_][]const u8{
        "@import 'missing.css'; table.cmbox{background:#ffffff;}",
        "@import '" ++ leaf_url ++ "'; table.cmbox{background:#ffffff;}",
        "@media print {table.cmbox{background:#ffffff;}}",
        "@namespace url(https://example.test/ns); table.cmbox{background:#ffffff;}",
        "@charset 'UTF-8'; table.cmbox{background:#ffffff;}",
    }) |body| {
        const synthetic = try F.replacement(a, body);
        var joined = try joinAlloc(a, F.css, F.root, synthetic);
        defer joined.profile.deinit();
        try std.testing.expect(!joined.proof.joined);
        try std.testing.expect(joined.profile.globally_unresolved);
    }
    try std.testing.expect(flatLeaf("/* @import 'not-an-edge'; */ table.X{background:#fff;}"));
    try std.testing.expect(flatLeaf("table.X{content:'@namespace';}"));
}

// This reviewed closure is an explicit build-input policy, not a renderer
// class-name rule. It admits only the immutable, variable-independent property
// projection whose complete source/dependency graph was reviewed. It makes no
// claim to implement a skin, LESS evaluation, or unrelated core properties.
const core_schema = "wikidict.core-default-styles.v1";
const core_revision = "79b81ba96674efc8a803fc956bc501d347d440d2";
const core_policy = "mediawiki-79b81-elements-literal-alignment-v1";
const core_url = "https://raw.githubusercontent.com/wikimedia/mediawiki/79b81ba96674efc8a803fc956bc501d347d440d2/resources/src/mediawiki.skinning/elements.less";
const core_siteinfo_hash = "c750bb9f3cfdf543d287ce2a45f87150b8ca35e1fe0944e0636c11a7bcc583bb";
const core_normalized_hash = "62c5d7bdbe3a9df80b178f5346075ac2e1265fbec423859166be439f509ada86";
const core_namespace_hash = "c27eaadbf67364c9eef4848466df97c439fcf36e780f7e47d795a359222e7641";
const core_projection_hash = "1bfe9721e23c539bf6a8c1312f447178cc0c90799f2888578af30313331497ea";
const CoreSourcePin = struct { path: []const u8, bytes: usize, sha256: []const u8 };
const core_source_pins = [_]CoreSourcePin{
    .{ .path = "resources/src/mediawiki.skinning/elements.less", .bytes = 5025, .sha256 = "91b3adb124ea39ea8d3c0f4b4ccabe0b4b407c92a5d4eca495e9f022ed44bb94" },
    .{ .path = "resources/src/mediawiki.less/mediawiki.mixins.less", .bytes = 7459, .sha256 = "3dc08902d9913935a32d341648ad08e856a723efea8f6706733fbd2daacea19a" },
    .{ .path = "resources/src/mediawiki.less/mediawiki.skin.variables.less", .bytes = 206, .sha256 = "a7e87080020f19b64470e7a61b9aa8267dcc0f74ca6a7fa714ea1bbb4a0ea32f" },
    .{ .path = "resources/src/mediawiki.less/mediawiki.skin.defaults.less", .bytes = 19027, .sha256 = "412516b776272f977dd5c54456a4782599b3668ed9bdd2d15ececd0ba119b8a6" },
};
const CoreSnapshot = struct {
    schema: []const u8,
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: []const u8,
    root_css_sha256: []const u8,
    root_page_id: u64,
    root_revision_id: u64,
    core_revision: []const u8,
    coverage_policy: []const u8,
    siteinfo_raw: []const u8,
    siteinfo_normalized: []const u8,
    sources: []const struct { path: []const u8, bytes: usize, sha256: []const u8, text: []const u8 },
    projection: struct { source_index: usize, start: usize, end: usize, sha256: []const u8 },
};
pub const CoreProof = struct {
    siteinfo_sha256: [64]u8,
    normalized_siteinfo_sha256: [64]u8,
    pub fn jsonStringify(self: CoreProof, jw: anytype) !void {
        try jw.write(.{ .kind = "reviewed-core-default-projection", .core_revision = core_revision,
            .coverage_policy = core_policy, .generator = "MediaWiki 1.47.0-wmf.22",
            .siteinfo_sha256 = self.siteinfo_sha256[0..], .normalized_siteinfo_sha256 = self.normalized_siteinfo_sha256[0..],
            .temporal_scope = "version observed 2026-10-06; not a claim of dump-date deployment or skin equivalence",
            .source_graph = core_source_pins,
            .projection = .{ .source_index = 0, .start = 4824, .end = 4927, .sha256 = core_projection_hash },
        });
    }
};
fn joinCoreAlloc(a: A, root_css: []const u8, root: Root, snapshot_bytes: []const u8, target: styles.ReadingTarget) !Joined {
    const parsed = try std.json.parseFromSlice(CoreSnapshot, a, snapshot_bytes, .{});
    defer parsed.deinit();
    const value = parsed.value;
    if (!std.mem.eql(u8, value.schema, core_schema) or !std.mem.eql(u8, value.wiki, root.wiki) or
        !std.mem.eql(u8, value.wiki, "euwiktionary") or !std.mem.eql(u8, value.dump_date, root.dump_date) or
        !std.mem.eql(u8, value.dump_date, "20261001") or !std.mem.eql(u8, value.namespace_sha256, root.namespace_sha256) or
        !std.mem.eql(u8, value.namespace_sha256, core_namespace_hash) or
        value.root_page_id != root.page_id or value.root_revision_id != root.revision_id or
        root.page_id == 0 or root.revision_id == 0 or !std.mem.eql(u8, value.root_css_sha256, &sha256(root_css)) or
        !std.mem.eql(u8, value.core_revision, core_revision) or !std.mem.eql(u8, value.coverage_policy, core_policy) or
        !std.mem.eql(u8, &sha256(value.siteinfo_raw), core_siteinfo_hash) or
        !std.mem.eql(u8, &sha256(value.siteinfo_normalized), core_normalized_hash) or
        value.sources.len != core_source_pins.len or value.projection.source_index != 0 or
        value.projection.start != 4824 or value.projection.end != 4927 or
        !std.mem.eql(u8, value.projection.sha256, core_projection_hash)) return error.InvalidStylesheetImports;
    // The complete immutable source graph, not caller-selected hashes/ranges,
    // determines the allowed projection. Raw and normalized metadata are pinned
    // separately from the namespace-registry hash used by the ordinary loader.
    for (value.sources, core_source_pins) |source, pin| {
        if (!std.mem.eql(u8, source.path, pin.path) or source.bytes != pin.bytes or source.text.len != pin.bytes or
            !std.mem.eql(u8, source.sha256, pin.sha256) or !std.mem.eql(u8, &sha256(source.text), pin.sha256))
            return error.InvalidStylesheetImports;
    }
    const projected = value.sources[0].text[value.projection.start..value.projection.end];
    if (!std.mem.eql(u8, &sha256(projected), core_projection_hash)) return error.InvalidStylesheetImports;
    const common_url = try std.fmt.allocPrint(a, "https://eu.wiktionary.org/w/index.php?title=MediaWiki:Common.css&action=raw&oldid={d}", .{root.revision_id});
    defer a.free(common_url);
    // Core defaults precede the COMPLETE actual Common.css. Unknown applicable
    // site declarations remain subject to the ordinary conservative profile.
    const segments = [_]styles.Source{
        .{ .css = projected, .base_url = core_url, .byte_start = value.projection.start },
        .{ .css = root_css, .base_url = common_url },
    };
    const profile = try styles.parseSourcesForTargetAlloc(a, &segments, target);
    return .{ .profile = profile, .proof = .{
        .snapshot_sha256 = sha256(snapshot_bytes), .resource_sha256 = sha256(projected),
        .joined = true, .sources = profile.sources, .url = core_url,
        .core = .{ .siteinfo_sha256 = sha256(value.siteinfo_raw), .normalized_siteinfo_sha256 = sha256(value.siteinfo_normalized) },
    } };
}

const CoreDefaultFixture = struct {
    const snapshot = @embedFile("testdata/core-default-styles/snapshot.json");
    const css = @embedFile("testdata/core-default-styles/common.css");
    const root: Root = .{ .wiki = "euwiktionary", .dump_date = "20261001",
        .namespace_sha256 = core_namespace_hash, .page_id = 4244, .revision_id = 409541 };
    fn withCss(a: A, css_bytes: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSlice(CoreSnapshot, a, snapshot, .{});
        defer parsed.deinit();
        var value = parsed.value;
        const hash = sha256(css_bytes);
        value.root_css_sha256 = &hash;
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
};

test "reviewed core defaults bind complete source closure before exact Common css" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = CoreDefaultFixture;
    var joined = try joinAlloc(a, F.css, F.root, F.snapshot);
    defer joined.profile.deinit();
    try std.testing.expect(joined.proof.joined and joined.proof.core != null);
    try std.testing.expectEqual(@as(usize, 2), joined.profile.sources.len);
    try std.testing.expectEqualStrings(core_url, joined.profile.sources[0].base_url);
    try std.testing.expectEqual(@as(usize, 4824), joined.profile.sources[0].byte_start);
    try std.testing.expectEqual(@as(usize, 103), joined.profile.sources[0].bytes);
    try std.testing.expectEqualStrings(core_projection_hash, &joined.profile.sources[0].css_sha256);
    try std.testing.expectEqualStrings(&sha256(F.css), &joined.profile.sources[1].css_sha256);
    try std.testing.expectEqual(@as(usize, 0), joined.profile.sources[1].byte_start);
    try std.testing.expect(joined.profile.sources[1].rule_begin >= joined.profile.sources[0].rule_end);
    const alignment = try joined.profile.resolveAlignment(a, "div", "center", "", null, "");
    try std.testing.expect(alignment.specified and !alignment.unresolved);
    try std.testing.expectEqual(@import("encoder").presentation_types.CellTextAlign.center, alignment.value.?);
    const proof = try std.json.Stringify.valueAlloc(a, joined.proof, .{});
    try std.testing.expect(std.mem.indexOf(u8, proof, "wikidict.core-default-style-join.v1") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "reviewed-core-default-projection") != null);
    // Core git authority must never be represented as an invented wiki page.
    try std.testing.expect(std.mem.indexOf(u8, proof, "\"page_id\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "\"revision_id\"") == null);
}

test "core default snapshot refuses altered versions dependencies projections and root joins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = CoreDefaultFixture;
    const parsed = try std.json.parseFromSlice(CoreSnapshot, a, F.snapshot, .{});
    defer parsed.deinit();
    for (0..7) |case| {
        var value = parsed.value;
        switch (case) {
            0 => value.core_revision = "unreviewed",
            1 => value.coverage_policy = "caller-claims-complete",
            2 => value.projection.start += 1,
            3 => value.projection.end -= 1,
            4 => value.siteinfo_raw = "{\"query\":{\"general\":{\"generator\":\"MediaWiki 1.48\"}}}",
            5 => value.siteinfo_normalized = "{}",
            6 => {
                const sources = try a.dupe(@TypeOf(value.sources[0]), value.sources);
                sources[1].text = "/* missing actual mixin dependency */";
                const forged_hash = sha256(sources[1].text);
                sources[1].sha256 = try a.dupe(u8, &forged_hash);
                sources[1].bytes = sources[1].text.len;
                value.sources = sources;
            },
            else => unreachable,
        }
        const forged = try std.json.Stringify.valueAlloc(a, value, .{});
        try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, F.root, forged));
    }
    for (0..5) |case| {
        var root = F.root;
        switch (case) {
            0 => root.wiki = "otherwiktionary",
            1 => root.dump_date = "20261002",
            2 => root.namespace_sha256 = core_normalized_hash,
            3 => root.page_id += 1,
            4 => root.revision_id += 1,
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, root, F.snapshot));
    }
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, "changed Common.css", F.root, F.snapshot));
}

test "site cascade overrides reviewed core defaults and matching unknown rules stay unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = CoreDefaultFixture;
    // Controlled site successors use the same verified core closure. These
    // declarations are synthetic cascade controls, not captured EU Common.css.
    for ([_]struct { css: []const u8, unresolved: bool }{
        .{ .css = ".center { text-align: right; }", .unresolved = false },
        .{ .css = ".center:hover { text-align: right; }", .unresolved = true },
    }) |case| {
        var joined = try joinAlloc(a, case.css, F.root, try F.withCss(a, case.css));
        defer joined.profile.deinit();
        const resolved = try joined.profile.resolveAlignment(a, "div", "center", "", null, "");
        try std.testing.expect(resolved.specified);
        try std.testing.expectEqual(case.unresolved, resolved.unresolved);
        if (case.unresolved) try std.testing.expect(resolved.value == null) else
            try std.testing.expectEqual(@import("encoder").presentation_types.CellTextAlign.right, resolved.value.?);
    }
    // Existing PT proof variant still has its original schema/page identity.
    var pt = try joinAlloc(a, StylesheetJoinFixture.css, StylesheetJoinFixture.root, StylesheetJoinFixture.snapshot);
    defer pt.profile.deinit();
    try std.testing.expect(pt.proof.core == null and pt.proof.joined);
    const json = try std.json.Stringify.valueAlloc(a, pt.proof, .{});
    try std.testing.expect(std.mem.indexOf(u8, json, "wikidict.stylesheet-import-join.v1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"page_id\":93693") != null);
}

const custom_schema = "wikidict.custom-property-styles.v1";
const article_styles_schema = "wikidict.stylesheet-imports.custom-properties-articles.v1";
const ArticleStyles = struct {
    schema: []const u8,
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: []const u8,
    root_css_sha256: []const u8,
    root_page_id: u64,
    root_revision_id: u64,
    temporal_scope: []const u8,
    articles: []const struct { page_id: u64, revision_id: u64, snapshot: []const u8 },
};
const custom_temporal_scope = "current anonymous screen stylesheet observation applied to retained source; not historical dump deployment";
const CustomSnapshot = struct {
    schema: []const u8,
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: []const u8,
    root_css_sha256: []const u8,
    root_page_id: u64,
    root_revision_id: u64,
    temporal_scope: []const u8,
    observed_utc: []const u8,
    page_url: []const u8,
    page_title: []const u8,
    page_html: []const u8,
    page_sha256: []const u8,
    generator: []const u8,
    skin: []const u8,
    dark: ?bool,
    ancestors: []const struct { tag: []const u8, classes: []const u8, id: []const u8, inline_css: []const u8, root: bool, start: usize, end: usize },
    sources: []const struct { url: []const u8, css: []const u8, bytes: usize, sha256: []const u8 },
};
pub const absent_custom_schema = "wikidict.stylesheet-imports.custom-properties-absent-root.v1";
const AbsentCustomSnapshot = struct {
    schema: []const u8,
    wiki: []const u8,
    dump_date: []const u8,
    namespace_sha256: []const u8,
    article_page_id: u64,
    article_revision_id: u64,
    root_absence: struct {
        namespace: i32, dbkey: []const u8, page_table_sha256: []const u8,
        page_table_bytes: u64, dumpstatus_sha256: []const u8, namespace_registry_sha256: []const u8,
    },
    temporal_scope: []const u8,
    observed_utc: []const u8,
    page_url: []const u8,
    page_title: []const u8,
    page_html: []const u8,
    page_sha256: []const u8,
    generator: []const u8,
    skin: []const u8,
    dark: ?bool,
    ancestors: []const struct { tag: []const u8, classes: []const u8, id: []const u8, inline_css: []const u8, root: bool, start: usize, end: usize },
    sources: []const struct { url: []const u8, css: []const u8, bytes: usize, sha256: []const u8 },
};
pub const CustomProof = struct {
    article: ?struct { page_id: u64, revision_id: u64 } = null,
    temporal_scope: []const u8,
    observed_utc: []const u8,
    page_url: []const u8,
    page_title: []const u8,
    page_sha256: [64]u8,
    generator: []const u8,
    skin: []const u8,
    dark: ?bool,
    source_hashes: []const [64]u8,
    pub fn jsonStringify(self: CustomProof, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("temporal_scope"); try jw.write(self.temporal_scope);
        try jw.objectField("observed_utc"); try jw.write(self.observed_utc);
        if (self.article) |article| { try jw.objectField("article"); try jw.write(article); }
        try jw.objectField("page_url"); try jw.write(self.page_url);
        try jw.objectField("page_title"); try jw.write(self.page_title);
        try jw.objectField("page_sha256"); try jw.write(self.page_sha256[0..]);
        try jw.objectField("generator"); try jw.write(self.generator);
        try jw.objectField("skin"); try jw.write(self.skin);
        try jw.objectField("dark"); try jw.write(self.dark);
        try jw.objectField("source_sha256"); try jw.beginArray();
        for (self.source_hashes) |hash| try jw.write(hash[0..]);
        try jw.endArray(); try jw.endObject();
    }
};
fn joinCustomAlloc(a: A, root_css: []const u8, root: Root, snapshot_bytes: []const u8, target: styles.ReadingTarget) !Joined {
    const parsed = try std.json.parseFromSlice(CustomSnapshot, a, snapshot_bytes, .{});
    defer parsed.deinit();
    const value = parsed.value;
    if (!std.mem.eql(u8, value.schema, custom_schema) or !matchesCustomRoot(value, root, &sha256(root_css)))
        return error.InvalidStylesheetImports;
    return buildCustomContext(a, root_css, snapshot_bytes, target, value, false);
}

fn matchesCustomRoot(value: anytype, root: Root, root_sha256: *const [64]u8) bool {
    return std.mem.eql(u8, value.wiki, root.wiki) and
        std.mem.eql(u8, value.dump_date, root.dump_date) and std.mem.eql(u8, value.namespace_sha256, root.namespace_sha256) and
        std.mem.eql(u8, value.root_css_sha256, root_sha256) and value.root_page_id == root.page_id and value.root_revision_id == root.revision_id and
        root.page_id != 0 and root.revision_id != 0;
}

pub fn deinitArticleStyles(a: A, articles: []Joined) void {
    for (articles) |*article| article.profile.deinit();
    a.free(articles);
}

pub fn joinIndexedArticleStylesAlloc(a: A, root_css: []const u8, root: Root, snapshot_bytes: []const u8,
    target: styles.ReadingTarget, namespaces: anytype, page_index: []const u8, titles: anytype) !?[]Joined
{
    if (snapshot_bytes.len > max_snapshot_bytes) return error.InvalidStylesheetImports;
    const header = try std.json.parseFromSlice(struct { schema: []const u8 }, a, snapshot_bytes, .{ .ignore_unknown_fields = true });
    defer header.deinit();
    if (!std.mem.eql(u8, header.value.schema, article_styles_schema)) return null;
    const parsed = try std.json.parseFromSlice(ArticleStyles, a, snapshot_bytes, .{});
    defer parsed.deinit();
    const root_sha256 = sha256(root_css);
    const value = parsed.value;
    if (target != .screen or value.articles.len == 0 or value.articles.len > 16 or
        !matchesCustomRoot(value, root, &root_sha256) or !std.mem.eql(u8, value.temporal_scope, custom_temporal_scope))
        return error.InvalidStylesheetImports;
    const results = try a.alloc(Joined, value.articles.len);
    var joined_count: usize = 0;
    errdefer {
        for (results[0..joined_count]) |*item| item.profile.deinit();
        a.free(results);
    }
    var last_page: u64 = 0;
    for (value.articles, results) |article, *result| {
        if (article.page_id <= last_page or article.revision_id == 0) return error.InvalidStylesheetImports;
        const child = try std.json.parseFromSlice(CustomSnapshot, a, article.snapshot, .{});
        defer child.deinit();
        const observed = child.value;
        if (!std.mem.eql(u8, observed.schema, custom_schema) or !matchesCustomRoot(observed, root, &root_sha256) or
            observed.ancestors.len < 2 or observed.ancestors[observed.ancestors.len - 1].end > observed.page_html.len or
            !styles.Profile.hasClass(observed.ancestors[0].classes, "client-nojs"))
            return error.InvalidStylesheetImports;
        try requireIndexedArticle(page_index, titles, article.page_id, article.revision_id, observed.page_title);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        try requireArticleUrl(sa, root.wiki, article.revision_id, observed);
        const prefix_end = observed.ancestors[observed.ancestors.len - 1].end;
        var path: [32]usize = undefined;
        if (observed.ancestors.len > path.len) return error.InvalidStylesheetImports;
        for (observed.ancestors, path[0..observed.ancestors.len]) |ancestor, *start| start.* = ancestor.start;
        const identity = @import("page_language_prefix.zig").observeStylesheetOldidAlloc(sa, observed.page_html[0..prefix_end],
            article.page_id, article.revision_id, observed.page_title, root.wiki, observed.generator, path[0..observed.ancestors.len]) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidStylesheetImports,
        };
        if (!std.mem.eql(u8, identity.root_language, namespaces.content_language)) return error.InvalidStylesheetImports;
        result.* = try buildCustomContext(a, root_css, article.snapshot, target, observed, identity.stylesheet_path_complete);
        if (identity.stylesheet_path_complete) {
            errdefer result.profile.deinit();
            result.indexed_box = try indexedBoxSource(&result.profile, observed, page_index, titles);
            const sheets = try sa.alloc(styles.Source, observed.sources.len);
            for (observed.sources, sheets) |leaf, *sheet| sheet.* = .{ .css = leaf.css, .base_url = leaf.url };
            const buttons = @import("figure_page_observations.zig").selectedIndexedArticlePhonosAlloc(
                sa, result.profile.arena.allocator(), namespaces, observed.page_html, observed.page_url, sheets,
                article.page_id, article.revision_id, observed.page_title, observed.generator,
            ) catch |err| switch (err) { error.OutOfMemory => return err, else => null };
            if (buttons) |present| @constCast(result.profile.custom_properties.?).phonos_article = .{
                .page_id = article.page_id, .revision_id = article.revision_id, .buttons = present,
            };
        }
        result.proof.custom.?.article = .{ .page_id = article.page_id, .revision_id = article.revision_id };
        joined_count += 1;
        last_page = article.page_id;
    }
    return results;
}

const article_encoder = @import("encoder");
const article_dump = @import("wikimedia_dump");
const article_namespaces = @import("namespace_registry");
const article_syntax = article_encoder.wikitext_syntax;
const BoxSheet = struct { src: []const u8, revision: u64 };
const IndexedBoxSource = struct {
    page_index: []const u8,
    titles: article_dump.PageTitleIndex,
    sources: []const styles.Source,
    sheets: []const BoxSheet,
    path: []const styles.CustomElement,
};

fn indexedBoxSource(profile: *styles.Profile, observed: CustomSnapshot, page_index: []const u8,
    titles: article_dump.PageTitleIndex) !?IndexedBoxSource
{
    const a = profile.arena.allocator();
    const root_end = observed.ancestors[observed.ancestors.len - 1].end;
    const html = observed.page_html;
    // The first literal box begins in section zero immediately after the
    // first emitted TemplateStyles operation or its empty transclusion span.
    const section = article_syntax.tagAt(html, root_end) orelse return null;
    if (!section.is("section") or section.closing or section.self_closing or
        !std.mem.eql(u8, section.attr("data-mw-section-id") orelse "", "0")) return null;
    const before_style = article_syntax.tagAt(html, section.end) orelse return null;
    const wrapped = before_style.is("span") and !before_style.closing and !before_style.self_closing and
        std.mem.eql(u8, before_style.attr("class") orelse "", "mw-empty-elt") and
        std.mem.eql(u8, before_style.attr("typeof") orelse "", "mw:Transclusion");
    const first = if (wrapped) before_style.end else section.end;
    var sheets: std.ArrayList(BoxSheet) = .empty;
    var css_index: usize = 0;
    while (css_index < observed.sources.len and std.mem.indexOf(u8, observed.sources[css_index].url, "#") == null) : (css_index += 1) {}
    if (css_index == 0 or css_index == observed.sources.len or observed.sources.len - css_index > 2) return null;
    var cursor = root_end;
    var outer: ?article_syntax.Tag = null;
    while (std.ascii.findIgnoreCase(html[cursor..], "<style")) |offset| {
        const at = cursor + offset;
        if (sheets.items.len == 0 and at != first) return null;
        if (css_index == observed.sources.len) return null;
        const tag = article_syntax.tagAt(html, at) orelse return null;
        if (!tag.is("style") or tag.closing or tag.self_closing or tag.attr("media") != null or tag.attr("scoped") != null or
            !std.mem.eql(u8, tag.attr("typeof") orelse "", "mw:Extension/templatestyles")) return null;
        const close_at = std.mem.indexOfPos(u8, html, tag.end, "</style>") orelse return null;
        const meta = tag.attr("data-mw") orelse return null;
        if (meta.len > 1024 or std.mem.indexOfScalar(u8, meta, '&') != null) return null;
        const Metadata = struct { name: []const u8, attrs: struct { src: []const u8 } };
        const parsed = std.json.parseFromSlice(Metadata, a, meta, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.name, "templatestyles") or parsed.value.attrs.src.len == 0) return null;
        const key = tag.attr("data-mw-deduplicate") orelse return null;
        const prefix = "TemplateStyles:r";
        if (!std.mem.startsWith(u8, key, prefix)) return null;
        const revision = std.fmt.parseInt(u64, key[prefix.len..], 10) catch return null;
        if (revision == 0) return null;
        for (sheets.items) |old| if (old.revision == revision or std.mem.eql(u8, old.src, parsed.value.attrs.src)) return null;
        const source = observed.sources[css_index];
        const url = try std.fmt.allocPrint(a, "{s}#inline-style-{d}", .{ observed.page_url, sheets.items.len });
        if (!std.mem.eql(u8, source.url, url) or !std.mem.eql(u8, source.css, html[tag.end..close_at])) return null;
        cursor = close_at + "</style>".len;
        if (sheets.items.len == 0) {
            var after = cursor;
            if (wrapped) {
                if (!std.mem.startsWith(u8, html[after..], "</span>")) return null;
                after += "</span>".len;
            }
            const child = article_syntax.tagAt(html, after) orelse return null;
            if (!child.is("div") or child.closing or child.self_closing) return null;
            outer = child;
        }
        try sheets.append(a, .{ .src = try a.dupe(u8, parsed.value.attrs.src), .revision = revision });
        css_index += 1;
    }
    const child = outer orelse return null;
    if (css_index != observed.sources.len or sheets.items.len == 0) return null;
    const path = try a.alloc(styles.CustomElement, observed.ancestors.len + 2);
    for (path[0..observed.ancestors.len], observed.ancestors) |*node, ancestor| node.* = .{
        .tag = try a.dupe(u8, ancestor.tag), .classes = try a.dupe(u8, ancestor.classes),
        .id = try a.dupe(u8, ancestor.id), .root = ancestor.root, .inline_css = try a.dupe(u8, ancestor.inline_css),
    };
    for (path[observed.ancestors.len..], [_]article_syntax.Tag{ section, child }) |*node, tag| {
        const classes = tag.attr("class") orelse "";
        const id = tag.attr("id") orelse "";
        const css = tag.attr("style") orelse "";
        if (std.mem.indexOfScalar(u8, classes, '&') != null or std.mem.indexOfScalar(u8, id, '&') != null or
            std.mem.indexOfScalar(u8, css, '&') != null) return null;
        node.* = .{ .tag = try a.dupe(u8, tag.name), .classes = try a.dupe(u8, classes),
            .id = try a.dupe(u8, id), .inline_css = try a.dupe(u8, css) };
    }
    const sources = try a.alloc(styles.Source, observed.sources.len);
    for (sources, observed.sources) |*target, input| target.* = .{
        .css = try a.dupe(u8, input.css), .base_url = try a.dupe(u8, input.url),
    };
    return .{ .page_index = page_index, .titles = titles, .sources = sources, .sheets = sheets.items, .path = path };
}

fn indexedStyleOperand(a: A, held: IndexedBoxSource, ns: *const article_namespaces.Registry,
    src: []const u8, expected: BoxSheet) !bool
{
    if (!std.mem.eql(u8, src, expected.src) or src.len > 512 or
        std.mem.indexOfAny(u8, src, "<>&#?%{}[]|\\\"'\r\n") != null) return false;
    const title = ns.normalizeTitle(a, src, 10, .only_default) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (ns.ofTitle(title).id != 10) return false;
    const ref = (try held.titles.lookup(held.page_index, title)) orelse return false;
    const at = article_dump.pageRowRefOffset(ref);
    if (at >= held.page_index.len or (at != 0 and held.page_index[at - 1] != '\n')) return false;
    const end = std.mem.indexOfScalarPos(u8, held.page_index, at, '\n') orelse held.page_index.len;
    const row = try article_dump.parsePageIndexLine(held.titles.kind, held.page_index[at..end]);
    return row.ns == 10 and row.has_source and row.redirect == null and row.page_id != 0 and
        row.revision_id == expected.revision and std.mem.eql(u8, row.title, title) and
        std.mem.eql(u8, row.content_model, "sanitized-css");
}

// Only root-level operations in the same bounded expanded source may
// introduce the captured sheets. Comments and opaque text cannot place one.
fn indexedStyleOperations(expanded: []const u8) ?struct { positions: [2]usize, len: usize } {
    var positions: [2]usize = undefined;
    var count: usize = 0;
    var html: [64][]const u8 = undefined;
    var depth: usize = 0;
    var tables: usize = 0;
    var external = false;
    var scan: article_syntax.OpaqueScan = .{};
    var at: usize = 0;
    while (at < expanded.len) {
        const tail = expanded[at..];
        if (external) switch (tail[0]) {
            ']' => external = false,
            '[', '\r', '\n' => return null,
            else => {},
        };
        if (std.mem.startsWith(u8, tail, "{{")) return null;
        if (std.mem.startsWith(u8, tail, "[[")) {
            const pair = article_syntax.balancedWithOpaqueScan(expanded, at, &scan) orelse return null;
            if (std.ascii.findIgnoreCase(expanded[at..pair.end], "<templatestyles") != null) return null;
            at = pair.end;
            continue;
        }
        if (std.mem.startsWith(u8, tail, "[//") or std.ascii.startsWithIgnoreCase(tail, "[http://") or
            std.ascii.startsWithIgnoreCase(tail, "[https://"))
        {
            external = true;
            at += 1;
            continue;
        }
        if (std.mem.startsWith(u8, tail, "{|")) {
            // Only the ordinary unindented table opener is recognized.
            if (at != 0 and expanded[at - 1] != '\n') return null;
            tables += 1;
        }
        if (std.mem.startsWith(u8, tail, "|}")) {
            if (tables == 0 or at == 0 or expanded[at - 1] != '\n') return null;
            tables -= 1;
        }
        if (tail[0] != '<') {
            at += 1;
            continue;
        }
        if (std.mem.startsWith(u8, tail, "<!--")) {
            const end = std.mem.indexOfPos(u8, expanded, at + 4, "-->") orelse return null;
            at = end + 3;
            continue;
        }
        const tag = scan.tagAt(expanded, at, null) orelse return null;
        if (tag.is("templatestyles")) {
            if (tag.closing or !tag.self_closing or depth != 0 or tables != 0 or external or count == positions.len) return null;
            positions[count] = at;
            count += 1;
        } else if (tag.is("nowiki") and !tag.closing) {
            at = (scan.pair(expanded, tag) orelse return null).end;
            continue;
        } else if (tag.is("br") or tag.is("hr") or tag.is("wbr")) {
            if (tag.closing) return null;
        } else {
            if (!article_syntax.wikiTableArmoredTag(tag) or tag.isOpaque() or tag.self_closing or
                tag.is("link") or tag.is("meta")) return null;
            if (tag.closing) {
                if (tag.attrs.len != 0 or depth == 0 or !tag.is(html[depth - 1])) return null;
                depth -= 1;
            } else {
                if (depth == html.len) return null;
                html[depth] = tag.name;
                depth += 1;
            }
        }
        at = tag.end;
    }
    if (depth != 0 or tables != 0 or external) return null;
    return .{ .positions = positions, .len = count };
}

pub fn selectIndexedArticleBox(raw_join: *const anyopaque, a: A, ns: *const article_namespaces.Registry,
    expanded: []const u8) !?styles.IndexedArticleBox
{
    const joined: *const Joined = @ptrCast(@alignCast(raw_join));
    const held = joined.indexed_box orelse return null;
    if (expanded.len > 1024 * 1024) return null;
    const observed = held.path[held.path.len - 1];
    const operations = indexedStyleOperations(expanded) orelse return null;
    if (operations.len != held.sheets.len) return null;
    var opening: ?[]const u8 = null;
    // Anchor the first key before any body content. Every active operation,
    // including a repeated one, must account for the next captured sheet.
    for (operations.positions[0..operations.len], held.sheets, 0..) |at, sheet, index| {
        if ((index == 0 and at != 0) or (at != 0 and expanded[at - 1] != '\n')) return null;
        const tag = article_syntax.tagAt(expanded, at) orelse return null;
        if (!tag.is("templatestyles") or tag.closing or !tag.self_closing) return null;
        const src = tag.attr("src") orelse return null;
        const attr = std.mem.trim(u8, tag.attrs, " \t");
        if (attr.len < 6 or !std.mem.startsWith(u8, attr, "src=") or
            (attr[4] != '"' and attr[4] != 39) or attr[attr.len - 1] != attr[4] or
            !std.mem.eql(u8, attr[5..attr.len - 1], src) or !try indexedStyleOperand(a, held, ns, src, sheet)) return null;
        const following = article_syntax.tagAt(expanded, tag.end) orelse return null;
        if (!following.is("div") or following.closing or following.self_closing or
            article_syntax.matchingTag(expanded, following) == null) return null;
        if (index == 0) {
            if (!std.mem.eql(u8, following.attr("class") orelse "", observed.classes) or
                !std.mem.eql(u8, following.attr("style") orelse "", observed.inline_css) or
                following.attr("id") != null) return null;
            opening = expanded[tag.end..following.end];
        }
    }
    const bound = opening orelse return null;
    if (std.ascii.findIgnoreCase(expanded, "<style") != null or
        std.ascii.findIgnoreCase(expanded, "<link") != null) return null;

    var profile = styles.parseSourcesForTargetAlloc(a, held.sources, .screen) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer profile.deinit();
    const custom = joined.profile.custom_properties orelse return null;
    var environment = custom.root_environment;
    const length = held.path.len;
    var nodes: [34]styles.TextElement = undefined;
    for (nodes[0..length], held.path, 0..) |*node, item, i| {
        node.* = .{ .tag = item.tag, .classes = item.classes, .id = item.id,
            .parent = if (i == 0) null else &nodes[i - 1],
            .ancestry_complete = true, .physical_ancestry_complete = true };
        if (i >= length - 2) environment = try custom.element(a, environment, item, item.inline_css);
    }
    // The captured prefix includes every ancestor from HTML through section
    // zero. The class/ID inventory only refutes necessary selector facts.
    var classes: [33][]const u8 = undefined;
    var ids: [33][]const u8 = undefined;
    for (held.path[0 .. length - 1], 0..) |ancestor, index| {
        // Captured IDs are lexical HTML attributes. An entity can encode a
        // matching CSS ID and cannot certify absence from the physical path.
        if (std.mem.indexOfScalar(u8, ancestor.id, '&') != null) return null;
        classes[index] = ancestor.classes;
        ids[index] = ancestor.id;
    }
    const subject = &nodes[length - 1];
    const ancestor_classes = try std.mem.join(a, " ", classes[0 .. length - 1]);
    defer a.free(ancestor_classes);
    const ancestor_ids = try std.mem.join(a, " ", ids[0 .. length - 1]);
    defer a.free(ancestor_ids);
    subject.complete_ancestor_classes = ancestor_classes;
    subject.complete_ancestor_ids = ancestor_ids;
    const resolved = try profile.resolveContainerInWithInheritance(a, subject, observed.inline_css, environment, false);
    if (resolved.unresolved or resolved.style.layout != .flex_row) return null;
    const band = resolved.style.screen_max_width orelse return null;
    if (band.layout != .flow or band.following_rules.len != 0) return null;
    const owned: article_encoder.presentation_types.ContainerStyle = .{
        .layout = resolved.style.layout, .float_side = resolved.style.float_side,
        .margins = resolved.style.margins, .screen_max_width = band,
    };
    var expected = owned;
    expected.background = resolved.style.background;
    expected.border = resolved.style.border;
    if (!std.meta.eql(expected, resolved.style)) return null;
    return .{ .source = expanded, .opening = bound, .geometry = owned };
}

fn requireArticleUrl(a: A, wiki: []const u8, revision_id: u64, observed: CustomSnapshot) !void {
    const suffix = "wiktionary";
    if (!std.mem.endsWith(u8, wiki, suffix) or wiki.len <= suffix.len) return error.InvalidStylesheetImports;
    const prefix = try std.fmt.allocPrint(a, "https://{s}.wiktionary.org/w/index.php?", .{wiki[0 .. wiki.len - suffix.len]});
    if (!std.mem.startsWith(u8, observed.page_url, prefix)) return error.InvalidStylesheetImports;
    var query = std.mem.splitScalar(u8, observed.page_url[prefix.len..], '&');
    const revision = try std.fmt.allocPrint(a, "{d}", .{revision_id});
    var has_title = false;
    var has_revision = false;
    var has_skin = false;
    while (query.next()) |part| {
        const split = std.mem.indexOfScalar(u8, part, '=') orelse return error.InvalidStylesheetImports;
        const key = part[0..split];
        const raw_value = part[split + 1 ..];
        if (!has_title and std.mem.eql(u8, key, "title")) {
            var at: usize = 0;
            while (at < raw_value.len) : (at += 1) {
                if (raw_value[at] != '%') continue;
                if (raw_value.len - at < 3 or !std.ascii.isHex(raw_value[at + 1]) or !std.ascii.isHex(raw_value[at + 2]))
                    return error.InvalidStylesheetImports;
                at += 2;
            }
            const encoded = try a.dupe(u8, raw_value);
            std.mem.replaceScalar(u8, encoded, '+', ' ');
            if (!std.mem.eql(u8, std.Uri.percentDecodeInPlace(encoded), observed.page_title)) return error.InvalidStylesheetImports;
            has_title = true;
        } else if (!has_revision and std.mem.eql(u8, key, "oldid") and std.mem.eql(u8, raw_value, revision)) {
            has_revision = true;
        } else if (!has_skin and std.mem.eql(u8, key, "useskin") and std.mem.eql(u8, raw_value, observed.skin)) {
            has_skin = true;
        } else return error.InvalidStylesheetImports;
    }
    if (!has_title or !has_revision or !has_skin) return error.InvalidStylesheetImports;
}

/// A custom-property snapshot may describe a current page unrelated to the
/// dump revision. Only an indexed oldid with a matching complete served
/// structural prefix can additionally issue a scalable root-font metric.
pub fn bindIndexedCustomRootFont(a: A, profile: *styles.Profile, root_css: []const u8, snapshot: []const u8, namespaces: anytype, page_index: []const u8, titles: anytype) !void {
    const custom = profile.custom_properties orelse return;
    const title = custom.page_title orelse return;
    const parsed = try std.json.parseFromSlice(CustomSnapshot, a, snapshot, .{});
    defer parsed.deinit();
    const value = parsed.value;
    const ref = (try titles.lookup(page_index, title)) orelse return;
    const dump = @import("wikimedia_dump");
    const at = dump.pageRowRefOffset(ref);
    if (at >= page_index.len or (at != 0 and page_index[at - 1] != '\n')) return error.InvalidStylesheetImports;
    const end = std.mem.indexOfScalarPos(u8, page_index, at, '\n') orelse page_index.len;
    const row = try dump.parsePageIndexLine(titles.kind, page_index[at..end]);
    if (row.ns != 0 or row.page_id == 0 or row.revision_id == 0 or !row.has_source or row.redirect != null or
        !std.mem.eql(u8, row.content_model, "wikitext") or !std.mem.eql(u8, row.title, title)) return;
    const question = std.mem.indexOfScalar(u8, value.page_url, '?') orelse return;
    var query = std.mem.tokenizeScalar(u8, value.page_url[question + 1 ..], '&');
    var oldid: ?u64 = null;
    while (query.next()) |parameter| if (std.mem.startsWith(u8, parameter, "oldid=")) {
        if (oldid != null) return;
        oldid = std.fmt.parseInt(u64, parameter["oldid=".len..], 10) catch return;
    };
    if (oldid == null or oldid.? != row.revision_id) return;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const sa = arena.allocator();
    const sources = try sa.alloc(styles.Source, value.sources.len + 1);
    for (value.sources, 0..) |leaf, i| sources[i] = .{ .css = leaf.css, .base_url = leaf.url };
    const nodes = @import("figure_page_observations.zig").selectedArticleFontAncestors(sa, namespaces, value.page_html, value.page_url, sources[0..value.sources.len], row.page_id, row.revision_id, title) catch |err| switch (err) {
        error.OutOfMemory => return err, else => return,
    };
    // The indexed oldid and ordered source set are already authenticated. The
    // presence of an inline control is independent of any computed font metric.
    const buttons = @import("figure_page_observations.zig").selectedPhonosAlloc(sa, profile.arena.allocator(), namespaces, value.page_html, value.page_url)
        catch |err| switch (err) { error.OutOfMemory => return err, else => null };
    if (buttons) |present| @constCast(custom).phonos_article = .{
        .page_id = row.page_id, .revision_id = row.revision_id, .buttons = present,
    };
    sources[value.sources.len] = .{ .css = root_css, .base_url = "" };
    var full = styles.parseSourcesForTargetAlloc(sa, sources, .screen) catch |err| switch (err) {
        error.OutOfMemory => return err, else => return,
    };
    defer full.deinit();
    const descriptions = @import("figure_page_observations.zig").selectedDescriptionsAlloc(sa,profile.arena.allocator(),namespaces,value.page_html,nodes,&full,buttons orelse &.{})
        catch |err| switch(err){error.OutOfMemory=>return err,else=>&.{}};
    if (descriptions.len!=0) @constCast(custom).description_article=.{.page_id=row.page_id,.revision_id=row.revision_id,.examples=descriptions};
    const terms=@import("figure_page_observations.zig").selectedTermsAlloc(sa,profile.arena.allocator(),namespaces,value.page_html,nodes,&full)
        catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.UnrepresentableTermThemeLayout => refused: {
                @constCast(custom).term_article = .{ .page_id = row.page_id, .revision_id = row.revision_id,
                    .terms = &.{}, .theme_layout_conflict = true };
                break :refused &.{};
            },
            else => &.{},
        };
    if(terms.len!=0)@constCast(custom).term_article=.{.page_id=row.page_id,.revision_id=row.revision_id,.terms=terms};
    const ratio = styles.selectedPageRootPerBody(sa, &full, nodes) catch |err| switch (err) {
        error.OutOfMemory => return err, else => return,
    };
    const known = ratio orelse return;
    @constCast(custom).font_article = .{ .page_id = row.page_id, .revision_id = row.revision_id, .root_per_body = known };
    const heading = @import("figure_page_observations.zig").selectedWrappedHeadingAlloc(sa, namespaces, value.page_html, nodes, title) catch |err| switch(err){error.OutOfMemory=>return err,else=>return};
    if (heading) |owned| {
        const schemes = (try @import("figure_page_observations.zig").selectedArticleSchemeNodes(sa, value.page_html, namespaces.wiki, owned.nodes)) orelse return;
        @constCast(custom).font_article.?.heading = styles.selectedWrappedHeadingSchemes(sa, profile.arena.allocator(), &full, owned, schemes, known)
            catch |err| switch (err) { error.OutOfMemory => return err, else => null };
    }
}


/// Explicit input to a separately selected ID root-font-only path. Hashes are
/// pins from the caller's authenticated capture graph, not origin proofs made
/// by this struct. The caller must retain the fresh raw site-info HTTP triple,
/// its source/observation join, and the separate native-HTML/CSS generation.
/// The defaults digest selects the historical reviewed policy only; it cannot
/// substitute for the new raw observation or grant any other Figure role.
pub const IdWmf6RootFontObservation = struct {
    reviewed_defaults_sha256: [32]u8,
    siteinfo_raw: []const u8,
    siteinfo_sha256: [64]u8,
    stylesheet_snapshot_sha256: [64]u8,
};

fn validateIdWmf6RootFontObservation(a: A, ns: anytype, observation: IdWmf6RootFontObservation) !void {
    if (!ns.isCurrentIdFigureDefaults(observation.reviewed_defaults_sha256)) return error.InvalidStylesheetImports;
    const core = ns.currentFigureDefaultsCore(observation.reviewed_defaults_sha256, true) orelse return error.InvalidStylesheetImports;
    if (!std.mem.eql(u8, core, "2cc57e980dd9a87e4317e8bc149645123deaaed3") or
        observation.siteinfo_raw.len == 0 or observation.siteinfo_raw.len > 1024 * 1024 or
        !std.mem.eql(u8, &sha256(observation.siteinfo_raw), &observation.siteinfo_sha256)) return error.InvalidStylesheetImports;
    const Response = struct { query: struct { general: struct {
        wikiid: []const u8, lang: []const u8, server: []const u8,
        generator: []const u8, @"git-hash": []const u8, @"git-branch": []const u8,
        rtl: bool, case: []const u8,
    } } };
    const parsed = std.json.parseFromSlice(Response, a, observation.siteinfo_raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err, else => return error.InvalidStylesheetImports,
    };
    defer parsed.deinit();
    const general = parsed.value.query.general;
    if (!std.mem.eql(u8, general.wikiid, "idwiktionary") or !std.mem.eql(u8, general.lang, "id") or
        !std.mem.eql(u8, general.server, "//id.wiktionary.org") or
        !std.mem.eql(u8, general.generator, "MediaWiki 1.48.0-wmf.6") or
        !std.mem.eql(u8, general.@"git-hash", core) or
        !std.mem.eql(u8, general.@"git-branch", "wmf/1.48.0-wmf.6") or general.rtl or
        !std.mem.eql(u8, general.case, "case-sensitive")) return error.InvalidStylesheetImports;
}

fn idWmf6AncestorAttribute(node: styles.ObservedStyleNode, name: []const u8) ![]const u8 {
    var selected: ?[]const u8 = null;
    for (node.attributes) |attribute| {
        if (!std.ascii.eqlIgnoreCase(attribute.name, name)) continue;
        if (selected != null) return error.InvalidStylesheetImports;
        selected = attribute.value;
    }
    return selected orelse "";
}

// Only the freshly validated FPO path can discharge ancestor-class absence.
// Equality covers every ordered CSS-relevant tuple; snapshot opening offsets
// and raw attributes are still checked by buildCustomContext before return.
fn requireIdWmf6AncestorSequence(ancestors: anytype, nodes: []const styles.ObservedStyleNode) !void {
    if (ancestors.len < 2 or ancestors.len > 32 or ancestors.len != nodes.len)
        return error.InvalidStylesheetImports;
    for (ancestors, nodes, 0..) |ancestor, node, i| {
        const parent: ?u32 = if (i == 0) null else @intCast(i - 1);
        if (node.parent != parent or ancestor.root != (i == 0) or
            !std.mem.eql(u8, ancestor.tag, node.tag) or
            !std.mem.eql(u8, ancestor.classes, try idWmf6AncestorAttribute(node, "class")) or
            !std.mem.eql(u8, ancestor.id, try idWmf6AncestorAttribute(node, "id")) or
            !std.mem.eql(u8, ancestor.inline_css, try idWmf6AncestorAttribute(node, "style")))
            return error.InvalidStylesheetImports;
    }
}

/// Separately selected constructor after the caller authenticates the new
/// observation. No incoming Joined/profile or mutable currentness claim is
/// accepted. The returned profile is constructed from these exact inputs and
/// receives its metric before exposure. The caller owns this single result.
/// The legacy binder stays intact; no phonos, descriptions, terms, headings,
/// paint values, or body-equivalence proof is issued here.
pub fn joinIndexedIdWmf6RootFontAlloc(a: A, root_css: []const u8, snapshot: []const u8,
    namespaces: anytype, page_index: []const u8, titles: anytype, observation: IdWmf6RootFontObservation) !Joined
{
    if (snapshot.len > max_snapshot_bytes or
        !std.mem.eql(u8, &sha256(snapshot), &observation.stylesheet_snapshot_sha256)) return error.InvalidStylesheetImports;
    try validateIdWmf6RootFontObservation(a, namespaces, observation);
    const parsed = try std.json.parseFromSlice(CustomSnapshot, a, snapshot, .{});
    defer parsed.deinit();
    const value = parsed.value;
    const root: Root = .{ .wiki = namespaces.wiki, .dump_date = namespaces.dump_date,
        .namespace_sha256 = "cffb635401039a36753b9e11d7c101631f238460578c5d6ca6bcabda8c54e082",
        .page_id = 9841, .revision_id = 1461245 };
    if (!std.mem.eql(u8, value.schema, custom_schema) or !matchesCustomRoot(value, root, &sha256(root_css)) or
        !std.mem.eql(u8, &sha256(root_css), "c94c6f82363ace5b7ac8fc39335ad44eef9f9c0e5674b2f9cbcf73a8ffe0041e") or
        !std.mem.eql(u8, value.page_title, "kamus") or
        !std.mem.eql(u8, value.generator, "MediaWiki 1.48.0-wmf.6") or
        !std.mem.eql(u8, value.skin, "vector-2022") or value.dark != null or
        !std.mem.eql(u8, value.temporal_scope, custom_temporal_scope)) return error.InvalidStylesheetImports;
    // Bound the unconstructed snapshot before the selected FPO validation.
    // buildCustomContext retains all original hash/UTF8/opening checks.
    if (value.page_html.len > 1024 * 1024 or value.sources.len == 0 or value.sources.len > 32 or
        value.ancestors.len < 2 or value.ancestors.len > 32) return error.InvalidStylesheetImports;
    const ref = (try titles.lookup(page_index, value.page_title)) orelse return error.InvalidStylesheetImports;
    const dump = @import("wikimedia_dump");
    const at = dump.pageRowRefOffset(ref);
    if (at >= page_index.len or (at != 0 and page_index[at - 1] != '\n')) return error.InvalidStylesheetImports;
    const end = std.mem.indexOfScalarPos(u8, page_index, at, '\n') orelse page_index.len;
    const row = try dump.parsePageIndexLine(titles.kind, page_index[at..end]);
    if (row.ns != 0 or row.page_id != 883 or row.revision_id != 1117726 or !row.has_source or row.redirect != null or
        !std.mem.eql(u8, row.content_model, "wikitext") or !std.mem.eql(u8, row.title, value.page_title)) return error.InvalidStylesheetImports;
    try requireArticleUrl(a, namespaces.wiki, row.revision_id, value);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sa = arena.allocator();
    const sources = try sa.alloc(styles.Source, value.sources.len + 1);
    for (value.sources, 0..) |leaf, i| sources[i] = .{ .css = leaf.css, .base_url = leaf.url };
    const nodes = @import("figure_page_observations.zig").selectedIdWmf6RootFontAncestors(sa, namespaces,
        value.page_html, value.page_url, sources[0..value.sources.len], row.page_id, row.revision_id, row.title,
        observation.reviewed_defaults_sha256) catch |err| switch (err) {
        error.OutOfMemory => return err, else => return error.InvalidStylesheetImports,
    };
    // FPO authenticated this complete physical path and stylesheet order.
    // Join every snapshot ancestor before constructing the only returned owner.
    try requireIdWmf6AncestorSequence(value.ancestors, nodes);
    var joined = try buildCustomContext(a, root_css, snapshot, .screen, value, true);
    errdefer joined.profile.deinit();
    sources[value.sources.len] = .{ .css = root_css, .base_url = "" };
    var full = try styles.parseSourcesForTargetAlloc(sa, sources, .screen);
    defer full.deinit();
    const ratio = (try styles.selectedPageRootPerBody(sa, &full, nodes)) orelse return joined;
    const custom = joined.profile.custom_properties orelse return error.InvalidStylesheetImports;
    @constCast(custom).font_article = .{ .page_id = row.page_id, .revision_id = row.revision_id, .root_per_body = ratio };
    return joined;
}

pub fn joinIndexedAbsentCustomAlloc(a: A, snapshot_bytes: []const u8, target: styles.ReadingTarget, namespaces: anytype, page_index: []const u8, titles: anytype) !Joined {
    if (target != .screen or snapshot_bytes.len > max_snapshot_bytes) return error.InvalidStylesheetImports;
    const parsed = try std.json.parseFromSlice(AbsentCustomSnapshot, a, snapshot_bytes, .{});
    defer parsed.deinit();
    const value = parsed.value;
    const ns_hash = std.fmt.bytesToHex(namespaces.source_sha256, .lower);
    const absence = value.root_absence;
    if (!std.mem.eql(u8, value.schema, absent_custom_schema) or !std.mem.eql(u8, value.wiki, namespaces.wiki) or
        !std.mem.eql(u8, value.dump_date, namespaces.dump_date) or !std.mem.eql(u8, value.namespace_sha256, &ns_hash) or
        !std.mem.eql(u8, absence.namespace_registry_sha256, &ns_hash) or absence.namespace != 8 or !std.mem.eql(u8, absence.dbkey, "Common.css") or
        absence.page_table_bytes == 0 or value.article_page_id == 0 or value.article_revision_id == 0) return error.InvalidStylesheetImports;
    for ([_][]const u8{absence.page_table_sha256, absence.dumpstatus_sha256}) |hash| {
        if (hash.len != 64) return error.InvalidStylesheetImports;
        for (hash) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return error.InvalidStylesheetImports;
    }
    try requireIndexedArticle(page_index, titles, value.article_page_id, value.article_revision_id, value.page_title);
    var result = try buildCustomContext(a, null, snapshot_bytes, target, value, false);
    result.proof.custom.?.article = .{ .page_id = value.article_page_id, .revision_id = value.article_revision_id };
    return result;
}

fn requireIndexedArticle(page_index: []const u8, titles: anytype, page_id: u64, revision_id: u64, title: []const u8) !void {
    const dump_source = @import("wikimedia_dump");
    const ref = (try titles.lookup(page_index, title)) orelse return error.InvalidStylesheetImports;
    const at = dump_source.pageRowRefOffset(ref);
    if (at >= page_index.len or (at != 0 and page_index[at - 1] != '\n')) return error.InvalidStylesheetImports;
    const end = std.mem.indexOfScalarPos(u8, page_index, at, '\n') orelse page_index.len;
    const row = try dump_source.parsePageIndexLine(titles.kind, page_index[at..end]);
    if (row.ns != 0 or !row.has_source or row.redirect != null or !std.mem.eql(u8, row.content_model, "wikitext") or
        !std.mem.eql(u8, row.title, title) or row.page_id != page_id or row.revision_id != revision_id) return error.InvalidStylesheetImports;
}

fn buildCustomContext(a: A, css: ?[]const u8, snapshot_bytes: []const u8, target: styles.ReadingTarget, value: anytype, ancestor_path_complete: bool) !Joined {
    const scope = if (css != null) custom_temporal_scope else "current anonymous server-emitted screen styles before client scripts applied to retained source; not historical dump deployment";
    if (!std.mem.eql(u8, value.temporal_scope, scope) or
        value.observed_utc.len < 20 or value.generator.len == 0 or value.skin.len == 0 or value.page_title.len == 0 or
        !std.mem.startsWith(u8, value.page_url, "https://") or
        value.page_html.len > 1024 * 1024 or !std.mem.eql(u8, value.page_sha256, &sha256(value.page_html)) or
        value.sources.len == 0 or value.sources.len > 32 or value.ancestors.len < 2 or value.ancestors.len > 32)
        return error.InvalidStylesheetImports;
    if (css == null and !styles.Profile.hasClass(value.ancestors[0].classes, "client-nojs")) return error.InvalidStylesheetImports;
    var profile = if (css) |raw| try styles.parseForTargetAlloc(a, raw, target) else try styles.parseSourcesForTargetAlloc(a, &.{}, target);
    errdefer profile.deinit();
    const pa = profile.arena.allocator();
    const syntax = @import("encoder").wikitext_syntax;
    const ancestors = try pa.alloc(styles.CustomElement, value.ancestors.len);
    var preceding: usize = 0;
    for (value.ancestors, 0..) |item, i| {
        if (item.start < preceding or item.start >= item.end or item.end > value.page_html.len or
            item.root != (i == 0) or (i == 0 and !std.mem.eql(u8, item.tag, "html")) or
            (i == 1 and !std.mem.eql(u8, item.tag, "body"))) return error.InvalidStylesheetImports;
        const tag = syntax.tagAt(value.page_html, item.start) orelse return error.InvalidStylesheetImports;
        if (tag.end != item.end or tag.closing or tag.self_closing or !std.mem.eql(u8, tag.name, item.tag) or
            !std.mem.eql(u8, tag.attr("class") orelse "", item.classes) or !std.mem.eql(u8, tag.attr("id") orelse "", item.id) or
            !std.mem.eql(u8, tag.attr("style") orelse "", item.inline_css))
            return error.InvalidStylesheetImports;
        ancestors[i] = .{ .tag = try pa.dupe(u8, item.tag), .classes = try pa.dupe(u8, item.classes), .id = try pa.dupe(u8, item.id), .root = item.root, .inline_css = try pa.dupe(u8, item.inline_css) };
        preceding = item.end;
    }
    const sources = try pa.alloc(styles.Source, value.sources.len + @intFromBool(css != null));
    const hashes = try pa.alloc([64]u8, value.sources.len);
    var total: usize = if (css) |raw| raw.len else 0;
    for (value.sources, 0..) |source, i| {
        total = std.math.add(usize, total, source.css.len) catch return error.InvalidStylesheetImports;
        if (source.bytes != source.css.len or source.css.len > 1024 * 1024 or total > 1024 * 1024 or
            !std.unicode.utf8ValidateSlice(source.css) or !std.mem.eql(u8, source.sha256, &sha256(source.css)) or
            !std.mem.startsWith(u8, source.url, "https://")) return error.InvalidStylesheetImports;
        sources[i] = .{ .css = try pa.dupe(u8, source.css), .base_url = try pa.dupe(u8, source.url) };
        hashes[i] = sha256(source.css);
    }
    // The retained source's complete Common.css is still consulted; the selected
    // external context does not replace or silently rewrite the dump's input.
    if (css) |raw| sources[value.sources.len] = .{ .css = raw, .base_url = "" };
    try styles.attachCustomProperties(&profile, sources, .{ .dark = value.dark, .ancestors = ancestors, .ancestor_path_complete = ancestor_path_complete });
    @constCast(profile.custom_properties.?).page_title = try pa.dupe(u8, value.page_title);
    return .{ .profile = profile, .proof = .{
        .snapshot_sha256 = sha256(snapshot_bytes), .resource_sha256 = sha256(snapshot_bytes), .joined = true,
        .sources = profile.sources, .url = try pa.dupe(u8, value.page_url),
        .custom = .{ .temporal_scope = try pa.dupe(u8, value.temporal_scope), .observed_utc = try pa.dupe(u8, value.observed_utc),
            .page_url = try pa.dupe(u8, value.page_url), .page_title = try pa.dupe(u8, value.page_title), .page_sha256 = sha256(value.page_html),
            .generator = try pa.dupe(u8, value.generator), .skin = try pa.dupe(u8, value.skin), .dark = value.dark, .source_hashes = hashes },
    } };
}

const EsCustomPropertyFixture = struct {
    const snapshot = @embedFile("testdata/es-custom-properties/snapshot.json");
    const css = @embedFile("testdata/es-ousia/es-common.css");
    const root: Root = .{ .wiki = "eswiktionary", .dump_date = "20261001", .namespace_sha256 = "2aa89ef33ec87dd31c0f5b43a4cc2e56efd890764a958eab8d49249432bc8fde", .page_id = 20385, .revision_id = 5909987 };
};
test "ordinary selected stylesheet join resolves observed Spanish day token without authored fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const F = EsCustomPropertyFixture;
    var joined = try joinAlloc(a, F.css, F.root, F.snapshot); defer joined.profile.deinit();
    try std.testing.expect(joined.proof.joined and joined.proof.custom != null);
    try std.testing.expectEqualStrings("MediaWiki 1.48.0-wmf.3", joined.proof.custom.?.generator);
    try std.testing.expectEqualStrings("vector-2022", joined.proof.custom.?.skin);
    try std.testing.expect(joined.proof.custom.?.dark == null);
    const custom = joined.profile.custom_properties.?;
    try std.testing.expect(custom.appliesTo("ataujía") and !custom.appliesTo("another title"));
    const value = try styles.customColorValue(a, custom.root_environment, "var(--color-option-lime,#ff00ff)");
    try std.testing.expect(value == .known);
    try std.testing.expectEqualStrings("#1f7a39", value.known);
    const proof = try std.json.Stringify.valueAlloc(a, joined.proof, .{});
    try std.testing.expect(std.mem.indexOf(u8, proof, "not historical dump deployment") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "current anonymous screen") != null);
}
test "ordinary custom stylesheet join refuses changed root source context and property bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const F = EsCustomPropertyFixture;
    const parsed = try std.json.parseFromSlice(CustomSnapshot, a, F.snapshot, .{}); defer parsed.deinit();
    for (0..5) |case| {
        var value = parsed.value;
        switch (case) {
            0 => value.root_revision_id += 1,
            1 => value.namespace_sha256 = "wrong",
            2 => value.page_html = "<html></html>",
            3 => {
                const sources = try a.dupe(@TypeOf(value.sources[0]), value.sources);
                sources[0].css = ":root{--color-option-lime:#ff0000}";
                value.sources = sources;
            },
            4 => {
                const ancestors = try a.dupe(@TypeOf(value.ancestors[0]), value.ancestors);
                ancestors[0].classes = "skin-theme-clientpref-night";
                value.ancestors = ancestors;
            },
            else => unreachable,
        }
        const invalid = try std.json.Stringify.valueAlloc(a, value, .{});
        try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, F.root, invalid));
    }
}

test "targeted import join preserves selected source order and media on root and fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const F = StylesheetJoinFixture;
    const css = try std.fmt.allocPrint(a, "{s}\n@media print{{.readingOnly{{display:none}}}}@media screen{{.readingOnly{{text-align:right}}}}", .{F.css});
    const parsed = try std.json.parseFromSlice(Snapshot, a, F.snapshot, .{}); defer parsed.deinit();
    var value = parsed.value;
    const root_hash = sha256(css); value.root_css_sha256 = &root_hash;
    const snapshot = try std.json.Stringify.valueAlloc(a, value, .{});
    var screen = try joinForTargetAlloc(a, css, F.root, snapshot, .screen); defer screen.profile.deinit();
    try std.testing.expect(screen.proof.joined and !screen.profile.globally_unresolved);
    try std.testing.expectEqual(styles.ReadingTarget.screen, screen.profile.reading_target);
    try std.testing.expectEqual(@as(usize, 3), screen.profile.sources.len);
    const align_value = try screen.profile.resolveAlignment(a, "div", "readingOnly", "", null, "");
    try std.testing.expect(!align_value.unresolved and align_value.value.? == .right);
    var legacy = try joinAlloc(a, css, F.root, snapshot); defer legacy.profile.deinit();
    try std.testing.expect((try legacy.profile.resolveAlignment(a, "div", "readingOnly", "", null, "")).unresolved);
    const altered_leaf = try F.replacement(a, "@media screen{.other{display:none}}");
    const fallback_parsed = try std.json.parseFromSlice(Snapshot, a, altered_leaf, .{}); defer fallback_parsed.deinit();
    var fallback_value = fallback_parsed.value; fallback_value.root_css_sha256 = &root_hash;
    const fallback_snapshot = try std.json.Stringify.valueAlloc(a, fallback_value, .{});
    var fallback = try joinForTargetAlloc(a, css, F.root, fallback_snapshot, .screen); defer fallback.profile.deinit();
    try std.testing.expect(!fallback.proof.joined and fallback.profile.globally_unresolved);
    try std.testing.expectEqual(styles.ReadingTarget.screen, fallback.profile.reading_target);
    var rules = fallback.profile.displayRules("div", "readingOnly", "");
    const only = rules.next().?;
    try std.testing.expect(!only.uncertain and std.mem.indexOf(u8, only.css, "text-align:right") != null);
    try std.testing.expect(rules.next() == null);
    // The retained unresolved import still refuses an otherwise known alignment.
    try std.testing.expect((try fallback.profile.resolveAlignment(a, "div", "readingOnly", "", null, "")).unresolved);
}

test "targeted reviewed core join evaluates medium without changing source closure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const F = CoreDefaultFixture;
    const css = try std.fmt.allocPrint(a, "{s}\n@media print{{.readingOnly{{text-align:left}}}}@media screen{{.readingOnly{{text-align:right}}}}", .{F.css});
    const snapshot = try F.withCss(a, css);
    for ([_]styles.ReadingTarget{ .screen, .print }) |target| {
        var joined = try joinForTargetAlloc(a, css, F.root, snapshot, target); defer joined.profile.deinit();
        try std.testing.expect(joined.proof.joined and joined.proof.core != null);
        try std.testing.expectEqual(target, joined.profile.reading_target);
        try std.testing.expectEqualStrings(core_projection_hash, &joined.profile.sources[0].css_sha256);
        try std.testing.expectEqualStrings(&sha256(css), &joined.profile.sources[1].css_sha256);
        const result = try joined.profile.resolveAlignment(a, "div", "readingOnly", "", null, "");
        try std.testing.expect(!result.unresolved);
        try std.testing.expectEqual(if (target == .screen) @import("encoder").presentation_types.CellTextAlign.right else .left, result.value.?);
    }
    var legacy = try joinAlloc(a, css, F.root, snapshot); defer legacy.profile.deinit();
    try std.testing.expect((try legacy.profile.resolveAlignment(a, "div", "readingOnly", "", null, "")).unresolved);
}

test "targeted custom join preserves independent screen theme authority and refuses print attachment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const F = EsCustomPropertyFixture;
    const css = try std.fmt.allocPrint(a, "{s}\n@media print{{.readingOnly{{display:none}}}}", .{F.css});
    const parsed = try std.json.parseFromSlice(CustomSnapshot, a, F.snapshot, .{}); defer parsed.deinit();
    var value = parsed.value; const hash = sha256(css); value.root_css_sha256 = &hash;
    const snapshot = try std.json.Stringify.valueAlloc(a, value, .{});
    var joined = try joinForTargetAlloc(a, css, F.root, snapshot, .screen); defer joined.profile.deinit();
    try std.testing.expectEqual(styles.ReadingTarget.screen, joined.profile.reading_target);
    var rules = joined.profile.displayRules("div", "readingOnly", "");
    try std.testing.expect(rules.next() == null);
    const custom = joined.profile.custom_properties.?;
    const paint = try styles.customColorValue(a, custom.root_environment, "var(--color-option-lime,#ff00ff)");
    try std.testing.expect(paint == .known);
    try std.testing.expectEqualStrings("#1f7a39", paint.known);
    try std.testing.expect(custom.appliesTo("ataujía") and !custom.appliesTo("another title"));
    try std.testing.expectError(error.InvalidStyleProfile, joinForTargetAlloc(a, css, F.root, snapshot, .print));
}


const MaiObservedCustomFixture = struct {
    const snapshot = @embedFile("testdata/de-mai-palette/context-snapshot.json");
    const css = @embedFile("testdata/de-polish-states/common.css");
    const root: Root = .{ .wiki = "dewiktionary", .dump_date = "20261001", .namespace_sha256 = "c83026f854b69c0e7157a2c8ef850d4a803c3f2155d2affdd3eac692235e70b8", .page_id = 18861, .revision_id = 10743844 };
};

test "normal Mai stylesheet join binds actual day context and retained Common aliases without fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator(); const F = MaiObservedCustomFixture;
    var joined = try joinForTargetAlloc(a, F.css, F.root, F.snapshot, .screen); defer joined.profile.deinit();
    try std.testing.expect(joined.proof.joined and joined.proof.custom != null);
    const proof = joined.proof.custom.?;
    try std.testing.expectEqualStrings("MediaWiki 1.48.0-wmf.4", proof.generator);
    try std.testing.expectEqualStrings("vector-2022", proof.skin);
    try std.testing.expect(proof.dark == false);
    try std.testing.expectEqualStrings("Mai", proof.page_title);
    try std.testing.expectEqualStrings("https://de.wiktionary.org/w/index.php?title=Mai&oldid=10777072&useskin=vector-2022", proof.page_url);
    try std.testing.expectEqualStrings("2c30aac1fd1ea02a05528647a99cf2ac650f51e30b848014af3b01b316edd387", &proof.page_sha256);
    try std.testing.expectEqual(@as(usize, 3), proof.source_hashes.len);
    try std.testing.expectEqualStrings("04f054a2123759416e4f7934df96d14ef63945e80f04ab831a8c77d170a99922", &proof.source_hashes[0]);
    try std.testing.expectEqualStrings("3d2b0b96116abbbbc0c1777ff54f5ee1a2d62d6cebce8125136b887e46479d29", &proof.source_hashes[1]);
    try std.testing.expectEqualStrings("3ba3d0aad75479a1b521d9d937ed01b21157c2ddfc8592a0e5636712ad32406c", &proof.source_hashes[2]);
    const custom = joined.profile.custom_properties.?;
    try std.testing.expect(custom.appliesTo("Mai") and !custom.appliesTo("another page"));
    for ([_]struct { expression: []const u8, value: []const u8 }{
        .{ .expression = "var(--border-color-base,#ff00ff)", .value = "#a2a9b1" },
        .{ .expression = "var(--border-color-divider,#ff00ff)", .value = "#a2a9b1" },
        .{ .expression = "var(--background-color-neutral,#ff00ff)", .value = "#eaecf0" },
        .{ .expression = "var(--background-color-base,#ff00ff)", .value = "#fff" },
        .{ .expression = "var(--hintergrundfarbe2,#ff00ff)", .value = "#fff" },
        .{ .expression = "var(--rahmenfarbe1,#ff00ff)", .value = "#a2a9b1" },
    }) |expected| {
        const value = try styles.customColorValue(a, custom.root_environment, expected.expression);
        try std.testing.expect(value == .known);
        try std.testing.expectEqualStrings(expected.value, value.known);
    }
    // The current GET is context evidence only; its parsed body never replaces
    // the retained source or grants TemplateStyles geometry/full-page rendering.
    const encoded = try std.json.Stringify.valueAlloc(a, joined.proof, .{});
    try std.testing.expect(std.mem.indexOf(u8, encoded, "not historical dump deployment") != null);
}

test "normal Mai custom context rejects stale bytes and retains a possible palette override as unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator(); const F = MaiObservedCustomFixture;
    const parsed = try std.json.parseFromSlice(CustomSnapshot, a, F.snapshot, .{}); defer parsed.deinit();
    for (0..4) |mode| {
        var changed = parsed.value;
        switch (mode) {
            0 => changed.root_revision_id += 1,
            1 => changed.page_html = "<html><body>different context</body></html>",
            2 => {
                const ancestors = try a.dupe(@TypeOf(changed.ancestors[0]), changed.ancestors);
                ancestors[0].classes = "skin-theme-clientpref-night"; changed.ancestors = ancestors;
            },
            3 => {
                const sources = try a.dupe(@TypeOf(changed.sources[0]), changed.sources);
                sources[0].css = ":root{--border-color-base:red}"; changed.sources = sources;
            },
            else => unreachable,
        }
        const snapshot = try std.json.Stringify.valueAlloc(a, changed, .{});
        try std.testing.expectError(error.InvalidStylesheetImports, joinForTargetAlloc(a, F.css, F.root, snapshot, .screen));
    }
    // A controlled, reauthenticated source contrast is not served evidence.
    // Unproved applicability must not select the authored magenta fallback.
    var changed = parsed.value;
    const sources = try a.dupe(@TypeOf(changed.sources[0]), changed.sources);
    sources[2].css = try std.mem.concat(a, u8, &.{ sources[2].css, "html:future-palette{--border-color-base:red!important}" });
    sources[2].bytes = sources[2].css.len;
    const digest = sha256(sources[2].css); sources[2].sha256 = &digest; changed.sources = sources;
    var unknown = try joinForTargetAlloc(a, F.css, F.root, try std.json.Stringify.valueAlloc(a, changed, .{}), .screen); defer unknown.profile.deinit();
    const color = try styles.customColorValue(a, unknown.profile.custom_properties.?.root_environment, "var(--border-color-base,#ff00ff)");
    try std.testing.expect(color == .unknown);
}


const JvStylesheetJoinFixture = struct {
    const css = @embedFile("testdata/jv-css-imports/root.css");
    const snapshot = @embedFile("testdata/jv-css-imports/snapshot.json");
    const root: Root = .{ .wiki = "jvwiktionary", .dump_date = "20261001",
        .namespace_sha256 = "2b85c196fee979c1205821943a9a9b41b6058e6cb52a5e25014aa3b347dfb4d8",
        .page_id = 2634, .revision_id = 111278 };
    fn replacement(a: A, body: []const u8) ![]const u8 {
        const parsed = try std.json.parseFromSlice(Snapshot, a, snapshot, .{});
        defer parsed.deinit();
        var value = parsed.value;
        value.resource.css = body;
        value.resource.css_bytes = body.len;
        const hash = sha256(body); value.resource.css_sha256 = &hash;
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(body, &digest, .{});
        const sha1 = std.fmt.bytesToHex(digest, .lower); value.resource.revision.source_sha1 = &sha1;
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
};

test "actual JV imported stylesheet preserves source order table paint media uncertainty and codec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const F = JvStylesheetJoinFixture;
    try std.testing.expectEqual(@as(usize, 517), F.css.len);
    try std.testing.expectEqualStrings("b6b63e49daaff945308beb48a2aa069e9574b4eefc3c39476ff6b01321ef66da", &sha256(F.css));
    try std.testing.expectEqualStrings("f03ba0d96e360d7b9dc216f5c171d7966082fa8f5b323f3e74805011e623e382", &sha256(F.snapshot));
    var joined = try joinAlloc(a, F.css, F.root, F.snapshot); defer joined.profile.deinit();
    try std.testing.expect(joined.proof.joined and !joined.profile.globally_unresolved);
    try std.testing.expect(joined.profile.has_unsupported_rules);
    try std.testing.expectEqual(@as(u64, 4259), joined.proof.page_id);
    try std.testing.expectEqual(@as(u64, 1737301), joined.proof.revision_id);
    try std.testing.expectEqualStrings("02923edddf2833e25353180e85fc5ec20c666a61c4256540a3cc7e845a10081a", &joined.proof.resource_sha256);
    try std.testing.expectEqualStrings("https://jv.wikipedia.org/w/index.php?title=MediaWiki:Common.css&action=raw&ctype=text/css", joined.proof.url);
    try std.testing.expectEqual(@as(usize, 3), joined.profile.sources.len);
    try std.testing.expectEqual(@as(usize, 0), joined.profile.sources[0].bytes);
    try std.testing.expectEqual(@as(usize, 35148), joined.profile.sources[1].bytes);
    try std.testing.expectEqualStrings("https://jv.wikipedia.org/w/index.php?title=MediaWiki:Common.css&action=raw&ctype=text/css&oldid=1737301", joined.profile.sources[1].base_url);
    const parsed = try std.json.parseFromSlice(Snapshot, a, F.snapshot, .{}); defer parsed.deinit();
    try std.testing.expectEqual(parsed.value.import.end, joined.profile.sources[2].byte_start);
    try std.testing.expectEqual(F.css.len - parsed.value.import.end, joined.profile.sources[2].bytes);
    const unknown = try joined.profile.resolveTableWithContext(a, 0, "portal-column-left", .{ .ancestor_classes = "", .own_id = "" }, null, "");
    try std.testing.expect(unknown.unresolved);
    // The retained width-dependent media rule can override float:left. No
    // viewport or media condition has been proved by this source-only join.
    try std.testing.expect(unknown.style == null or unknown.style.?.float_side == null);
    const encoder = @import("encoder");
    for ([_]struct { classes: []const u8, color: []const u8 }{
        .{ .classes = "cmbox", .color = "#dfe8ff" },
        .{ .classes = "cmbox cmbox-notice", .color = "#d8e8ff" },
    }) |case| {
        errdefer std.debug.print("JV imported table classes={s}, background={s}\n", .{ case.classes, case.color });
        const resolved = try joined.profile.resolveTableWithContext(a, 0, case.classes, .{ .ancestor_classes = "", .own_id = "" }, null, "");
        try std.testing.expectEqualStrings(case.color, resolved.style.?.background.?);
        try std.testing.expectEqual(encoder.presentation_types.BorderCollapse.collapse, resolved.style.?.collapse.?);
        const source = try std.fmt.allocPrint(a, "{{| class='{s}'\n| [[Visible|paint]] [https://example.test action]\n|}}", .{case.classes});
        const reference = try std.fmt.allocPrint(a, "{{| class='{s}' style='background:{s}!important'\n| [[Visible|paint]] [https://example.test action]\n|}}", .{ case.classes, case.color });
        var renderer: encoder.presentation_compile.Renderer = .{ .a = a, .context = .{ .table_styles = &joined.profile } };
        var control: encoder.presentation_compile.Renderer = .{ .a = a, .context = .{ .table_styles = &joined.profile } };
        const blocks = try renderer.renderBody(source); const reference_blocks = try control.renderBody(reference);
        try std.testing.expectEqual(@as(usize, 1), blocks.len);
        const table = blocks[0].table.?;
        try std.testing.expectEqualStrings(case.color, table.style.?.background.?);
        try std.testing.expectEqual(encoder.presentation_types.BorderCollapse.collapse, table.style.?.collapse.?);
        try std.testing.expectEqual(@as(usize, 1), table.rows.len);
        try std.testing.expectEqual(@as(usize, 1), table.rows[0].cells.len);
        var internal: usize = 0; var external: usize = 0; var visible: std.ArrayList(u8) = .empty;
        for (table.rows[0].cells[0].spans) |span| {
            try visible.appendSlice(a, span.text);
            if (span.kind == .link) { internal += 1; try std.testing.expectEqualStrings("Visible", span.target); }
            if (span.kind == .external_link) { external += 1; try std.testing.expectEqualStrings("https://example.test", span.target); }
        }
        try std.testing.expectEqualStrings("paint action", visible.items);
        try std.testing.expectEqual(@as(usize, 1), internal); try std.testing.expectEqual(@as(usize, 1), external);
        const Section = struct { level: u8 = 2, title: []const u8 = "Unclassified", blocks: @TypeOf(blocks) };
        const sections = [_]Section{.{ .blocks = blocks }}; const reference_sections = [_]Section{.{ .blocks = reference_blocks }};
        const bytes = try encoder.presentation_codec.encodeBuildAlloc(a, &[_]encoder.presentation_compile.Span{}, &sections, encoder.presentation_types.Layout{}, try renderer.finishReferences(), renderer.media.items);
        const expected_bytes = try encoder.presentation_codec.encodeBuildAlloc(a, &[_]encoder.presentation_compile.Span{}, &reference_sections, encoder.presentation_types.Layout{}, try control.finishReferences(), control.media.items);
        try std.testing.expectEqualSlices(u8, expected_bytes, bytes);
        const decoded = try encoder.presentation_codec.decodeAlloc(a, bytes, "JV imported paint", .language, .{ .code = "", .heading = "Unclassified" });
        try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(a, decoded));
        try std.testing.expectEqual(@as(usize, 0), decoded.entry.media.len); try std.testing.expectEqual(@as(usize, 0), decoded.entry.references.len);
    }
}

test "JV imported media admission retains unresolved dependency and cross-profile guards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator(); const F = JvStylesheetJoinFixture;
    const media = "@media only screen and (max-width:800px) { table.cmbox { background:#ffffff; } }";
    try std.testing.expect(!flatLeaf(media));
    try std.testing.expect(leafDependenciesKnown(media, true));
    var conditional = try joinAlloc(a, F.css, F.root, try F.replacement(a, media)); defer conditional.profile.deinit();
    try std.testing.expect(conditional.proof.joined and !conditional.profile.globally_unresolved);
    const unknown = try conditional.profile.resolveTableWithContext(a, 0, "cmbox", .{ .ancestor_classes = "", .own_id = "" }, null, "");
    try std.testing.expect(unknown.unresolved and (unknown.style == null or unknown.style.?.background == null));
    for ([_][]const u8{
        "@import 'missing.css'; table.cmbox{background:#fff;}",
        "@import 'https://jv.wikipedia.org/w/index.php?title=MediaWiki:Common.css&action=raw&ctype=text/css'; table.cmbox{background:#fff;}",
        "@media screen { @import 'nested.css'; table.cmbox{background:#fff;} }",
        "@supports (display:grid) { table.cmbox{background:#fff;} }",
        "@namespace svg 'https://example.test'; table.cmbox{background:#fff;}",
        "@mediax screen { table.cmbox{background:#fff;} }",
    }) |body| {
        try std.testing.expect(!leafDependenciesKnown(body, true));
        var missing = try joinAlloc(a, F.css, F.root, try F.replacement(a, body)); defer missing.profile.deinit();
        try std.testing.expect(!missing.proof.joined and missing.profile.globally_unresolved);
    }
    // Preserve the current normal ReadingTarget contract through the new
    // profile: medium selection is proved independently of captured ownership.
    const target_snapshot = try F.replacement(a,
        "@media screen{.readingOnly{text-align:right}}@media print{.readingOnly{text-align:left}}");
    var screen = try joinForTargetAlloc(a, F.css, F.root, target_snapshot, .screen); defer screen.profile.deinit();
    var print = try joinForTargetAlloc(a, F.css, F.root, target_snapshot, .print); defer print.profile.deinit();
    var target_unknown = try joinAlloc(a, F.css, F.root, target_snapshot); defer target_unknown.profile.deinit();
    try std.testing.expect(screen.proof.joined and print.proof.joined and target_unknown.proof.joined);
    try std.testing.expectEqual(styles.ReadingTarget.screen, screen.profile.reading_target);
    try std.testing.expectEqual(styles.ReadingTarget.print, print.profile.reading_target);
    const screen_alignment = try screen.profile.resolveAlignment(a, "div", "readingOnly", "", null, "");
    const print_alignment = try print.profile.resolveAlignment(a, "div", "readingOnly", "", null, "");
    try std.testing.expect(!screen_alignment.unresolved and screen_alignment.value.? == .right);
    try std.testing.expect(!print_alignment.unresolved and print_alignment.value.? == .left);
    try std.testing.expect((try target_unknown.profile.resolveAlignment(a, "div", "readingOnly", "", null, "")).unresolved);
    var unresolved_screen = try joinForTargetAlloc(a, F.css, F.root,
        try F.replacement(a, "@supports(display:grid){.readingOnly{text-align:right}}"), .screen);
    defer unresolved_screen.profile.deinit();
    try std.testing.expect(!unresolved_screen.proof.joined and unresolved_screen.profile.globally_unresolved);
    try std.testing.expectEqual(styles.ReadingTarget.screen, unresolved_screen.profile.reading_target);
    var wrong_root = F.root; wrong_root.wiki = "ptwiktionary";
    try std.testing.expectError(error.InvalidStylesheetImports, joinAlloc(a, F.css, wrong_root, F.snapshot));
    var absent = try styles.parseAlloc(a, F.css); defer absent.deinit();
    try std.testing.expect(absent.globally_unresolved);
}

test "indexed article wrapper checks active sheets ancestor authority and inline flex children" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try article_namespaces.Registry.init(a, article_namespaces.english_test_fixture);
    defer ns.deinit();

    const badge_sheet = "Template:Badge/style.css";
    const note_sheet = "Template:Note/style.css";
    const badge_tag = "<templatestyles src=\"" ++ badge_sheet ++ "\"/>";
    const note_tag = "<templatestyles src=\"" ++ note_sheet ++ "\"/>";
    const badge_opening = "<div class=\"badge\" style=\"background:#fff; border:1px solid #aaa\">";
    const badge = badge_tag ++ badge_opening ++ "Badge</div>\n";
    const note = note_tag ++ "<div>Note</div>";
    const expanded = badge ++ note;
    const index_rows = article_dump.page_index_v3_header ++ "\n" ++
        "0\t0\t1\t" ++ badge_sheet ++ "\t\t1\t11\t2026-10-01T00:00:00Z\tA\tsanitized-css\t10\t1\t0\n" ++
        "0\t1\t1\t" ++ note_sheet ++ "\t\t2\t22\t2026-10-01T00:00:00Z\tB\tsanitized-css\t10\t1\t0\n";
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const temporary_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    const rows_path = try std.fs.path.join(a, &.{ temporary_root, "page-index.tsv" });
    const title_path = try std.fs.path.join(a, &.{ temporary_root, "page-titles.bin" });
    try temporary.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = index_rows });
    try article_dump.buildPageTitleIndex(io, a, rows_path, title_path);
    const title_bytes = try temporary.dir.readFileAlloc(io, "page-titles.bin", a, .limited(4096));

    var path = [_]styles.CustomElement{
        .{ .tag = "html", .root = true },
        .{ .tag = "body" },
        .{ .tag = "div", .classes = "mw-parser-output" },
        .{ .tag = "section" },
        .{ .tag = "div", .classes = "badge", .inline_css = "background:#fff; border:1px solid #aaa" },
    };
    const author_sheets: []const styles.Source = &.{
        .{ .base_url = "", .css =
            "#subtitle > div:not(:empty){width:auto;margin:2px}" ++
            ".night .mw-parser-output :not(a){border-color:#111!important}" ++
            ".message>:where(div,ul):last-child{padding:1px}" ++
            "[type='button']::-moz-focus-inner{padding:0}" },
        .{ .base_url = "", .css =
            ".mw-parser-output .badge{display:flex;float:right;margin:0 0 1em 1em}" ++
            "@media(max-width:600px){.mw-parser-output .badge{display:block;float:none;margin:1em 0;width:100%;max-width:100%;box-sizing:border-box}}" },
        .{ .base_url = "", .css = ".mw-parser-output .note{font-weight:bold}" },
    };
    var joined: Joined = .{
        .profile = try styles.parseSourcesForTargetAlloc(a, &.{}, .screen),
        .proof = .{ .snapshot_sha256 = @splat('0'), .resource_sha256 = @splat('0'), .joined = true },
        .indexed_box = .{
            .page_index = index_rows,
            .titles = try article_dump.PageTitleIndex.init(title_bytes),
            .sources = author_sheets,
            .sheets = &.{ .{ .src = badge_sheet, .revision = 11 }, .{ .src = note_sheet, .revision = 22 } },
            .path = &path,
        },
    };
    defer joined.profile.deinit();
    try styles.attachCustomProperties(&joined.profile, &.{}, .{ .ancestors = path[0..3], .ancestor_path_complete = true });
    const placed = (try selectIndexedArticleBox(&joined, a, &ns, expanded)) orelse return error.TestUnexpectedResult;
    const T = article_encoder.presentation_types;
    try std.testing.expectEqualStrings(badge_opening, placed.opening);
    try std.testing.expect(placed.opening.ptr == expanded[badge_tag.len..].ptr);
    try std.testing.expect(placed.geometry.layout == .flex_row and placed.geometry.float_side == .right);
    try std.testing.expect((try T.resolveContainerScreen(placed.geometry, 601)) == null);
    const band = (try T.resolveContainerScreen(placed.geometry, 600)).?;
    try std.testing.expect(band.layout == .flow and band.float_side == .none);
    try std.testing.expectEqual(@as(f32, 100), band.width.?.length.value);
    try std.testing.expectEqual(@as(f32, 1), band.margins.?.top.length.value);

    try std.testing.expect((try selectIndexedArticleBox(&joined, a, &ns, badge ++ "<!--\n" ++ note ++ "\n-->")) == null);
    try std.testing.expect((try selectIndexedArticleBox(&joined, a, &ns, badge ++ "<nowiki>\n" ++ note ++ "\n</nowiki>")) == null);
    try std.testing.expect((try selectIndexedArticleBox(&joined, a, &ns, badge ++ "<div>\n" ++ note ++ "\n</div>")) == null);
    for ([_][]const u8{ "subtitle", "sub&#116;itle" }) |id| {
        path[3].id = id;
        try std.testing.expect((try selectIndexedArticleBox(&joined, a, &ns, expanded)) == null);
    }
    path[3].id = "elsewhere";
    try std.testing.expect((try selectIndexedArticleBox(&joined, a, &ns, expanded)) != null);
    for ([_][]const u8{ "night", "message" }) |class| {
        path[3].classes = class;
        // Night also needs the observed parser-output ancestor after it.
        if (std.mem.eql(u8, class, "night")) {
            path[1].classes = class;
            path[3].classes = "";
        }
        try std.testing.expect((try selectIndexedArticleBox(&joined, a, &ns, expanded)) == null);
        path[1].classes = "";
    }

    const Compiler = article_encoder.presentation_compile;
    const flex_opening = "<div style=\"display:flex; align-items:center; background:#f8f9fa\">";
    const inline_items = "[[File:Badge.png|20px]]<span style=\"margin-left:0.5em\">Badge</span>";
    const FileFixture = struct {
        fn canonical(_: ?*const anyopaque, _: A, authored: []const u8) A.Error!?[]const u8 {
            if (std.mem.eql(u8, authored, "File:Badge.png") or std.mem.eql(u8, authored, "Badge.png")) return "Badge.png";
            return null;
        }
        fn sizing(_: ?*const anyopaque, _: A, _: []const u8, _: T.FigureFormat, _: ?u32, _: ?u32) A.Error!?T.FigureSizingPolicy {
            return null;
        }
    };
    const context: Compiler.Context = .{
        .namespace_catalog = &ns,
        .table_styles = &joined.profile,
        .figure_sizing = .{
            .resolve_fn = FileFixture.sizing,
            .resolve_canonical_file_fn = FileFixture.canonical,
            .source_context = .{ .namespace_sha256 = ns.source_sha256, .defaults = .{ .rtl = false } },
        },
    };
    var renderer: Compiler.Renderer = .{ .a = a, .context = context, .content_root = .parser_output };
    const blocks = try renderer.renderBody(flex_opening ++ inline_items ++ "</div>");
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    const flex = blocks[0].container orelse return error.TestUnexpectedResult;
    try std.testing.expect(flex.style.layout == .flex_row and flex.style.align_items == .center);
    try std.testing.expectEqual(@as(usize, 2), flex.blocks.len);
    const logo = flex.blocks[0].container.?.blocks[0].spans;
    try std.testing.expectEqual(@as(usize, 1), logo.len);
    try std.testing.expectEqualStrings("Badge.png", logo[0].image.?.file);
    try std.testing.expectEqual(@as(?u32, 20), logo[0].image.?.width_px);
    const label = flex.blocks[1].container.?;
    try std.testing.expectEqual(@as(f32, 0.5), label.style.margins.?.left.value);
    try std.testing.expectEqualStrings("Badge", label.blocks[0].spans[0].text);
    var extra_child: Compiler.Renderer = .{ .a = a, .context = context, .content_root = .parser_output };
    const unsupported = try extra_child.renderBody(flex_opening ++ inline_items ++ "<span>Other</span></div>");
    try std.testing.expect(extra_child.fallbacks.unsupported_element);
    for (unsupported) |item| {
        if (item.container) |box| try std.testing.expect(box.style.layout != .flex_row);
    }
}


test "ID WMF6 root font observation requires exact core bytes and refuses generator-only authority" {
    const a = std.testing.allocator;
    var ns = try @import("namespace_registry").Registry.init(a, @embedFile("testdata/id-swadesh-jawa/namespace-registry.tsv"));
    defer ns.deinit();
    var defaults: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&defaults, "9c6c1c15ab73bdc67d818e1d6f6c0d8572518b7cd3e08f6d34f33f7dcde33254");
    // Synthetic semantic control only: not a fresh HTTP or full binding proof.
    const raw =
        \\{"query":{"general":{"wikiid":"idwiktionary","lang":"id","server":"//id.wiktionary.org","generator":"MediaWiki 1.48.0-wmf.6","git-hash":"2cc57e980dd9a87e4317e8bc149645123deaaed3","git-branch":"wmf/1.48.0-wmf.6","rtl":false,"case":"case-sensitive"}}}
    ;
    const observation: IdWmf6RootFontObservation = .{ .reviewed_defaults_sha256 = defaults, .siteinfo_raw = raw,
        .siteinfo_sha256 = sha256(raw), .stylesheet_snapshot_sha256 = sha256("unissued snapshot") };
    try validateIdWmf6RootFontObservation(a, &ns, observation);
    var wrong_pin = observation;
    wrong_pin.siteinfo_sha256[0] ^= 1;
    try std.testing.expectError(error.InvalidStylesheetImports, validateIdWmf6RootFontObservation(a, &ns, wrong_pin));
    for ([_][2][]const u8{
        .{ "2cc57e980dd9a87e4317e8bc149645123deaaed3", "0000000000000000000000000000000000000000" },
        .{ "MediaWiki 1.48.0-wmf.6", "MediaWiki 1.48.0-wmf.5" },
        .{ "MediaWiki 1.48.0-wmf.6", "MediaWiki 1.48.0-wmf.7" },
        .{ "idwiktionary", "gomwiktionary" },
        .{ "//id.wiktionary.org", "//gom.wiktionary.org" },
        .{ "\"lang\":\"id\"", "\"lang\":\"gom\"" },
        .{ "\"rtl\":false", "\"rtl\":true" },
        .{ "\"git-hash\"", "\"unproved-core\"" },
    }) |pair| {
        const changed = try std.mem.replaceOwned(u8, a, raw, pair[0], pair[1]);
        defer a.free(changed);
        try std.testing.expect(!std.mem.eql(u8, changed, raw));
        var crossed = observation;
        crossed.siteinfo_raw = changed;
        crossed.siteinfo_sha256 = sha256(changed);
        try std.testing.expectError(error.InvalidStylesheetImports, validateIdWmf6RootFontObservation(a, &ns, crossed));
    }
    var crossed = ns;
    crossed.dump_date = "20260901";
    try std.testing.expectError(error.InvalidStylesheetImports, validateIdWmf6RootFontObservation(a, &crossed, observation));
}

const IdWmf6AncestorFixture = struct {
    // Exact CSS-relevant nine-node path projected from retained Kamus75 HTML
    // 0ba288fbd5f9519497c65a4a5294f79b09b404712832ed71d4bfa5bf73643898.
    // Portable operand controls, not a substitute for full capture authentication.
    const day = [_]styles.CustomElement{
        .{ .tag = "html", .root = true, .classes = "client-nojs vector-feature-language-in-header-enabled vector-feature-language-in-main-menu-disabled vector-feature-language-in-main-page-header-disabled vector-feature-page-tools-pinned-disabled vector-feature-toc-pinned-clientpref-1 vector-feature-main-menu-pinned-disabled vector-feature-limited-width-clientpref-1 vector-feature-limited-width-content-enabled vector-feature-custom-font-size-clientpref-1 vector-feature-appearance-pinned-clientpref-1 skin-theme-clientpref-day vector-sticky-header-enabled vector-toc-available skin-thumbsize-clientpref-standard skin-underline-clientpref-browser" },
        .{ .tag = "body", .classes = "mediawiki ltr sitedir-ltr mw-hide-empty-elt action-view skin-vector-2022 ns-0 ns-subject mw-editable page-kamus rootpage-kamus skin--responsive skin-vector skin-vector-search-vue" },
        .{ .tag = "div", .classes = "mw-page-container" },
        .{ .tag = "div", .classes = "mw-page-container-inner" },
        .{ .tag = "div", .classes = "mw-content-container" },
        .{ .tag = "main", .classes = "mw-body", .id = "content" },
        .{ .tag = "div", .classes = "vector-body", .id = "bodyContent" },
        .{ .tag = "div", .classes = "mw-body-content", .id = "mw-content-text" },
        .{ .tag = "div", .classes = "mw-content-ltr mw-parser-output" },
    };
    // The relevant declarations/selectors from retained Common c94c;
    // formatting is compacted solely for this portable semantic control.
    const palette =
        ":root,html,body,.vector-body{--faded-font:#333}" ++
        ".skin-theme-clientpref-night,.skin-theme-clientpref-night body," ++
        ".skin-theme-clientpref-night .vector-body{--faded-font:#E0E0E0}";

    fn nodes(a: A, path: []const styles.CustomElement) ![]styles.ObservedStyleNode {
        const result = try a.alloc(styles.ObservedStyleNode, path.len);
        for (path, result, 0..) |element, *node, i| {
            const attributes = try a.alloc(styles.FigureObservedAttribute, 3);
            attributes[0] = .{ .name = "class", .value = element.classes };
            attributes[1] = .{ .name = "id", .value = element.id };
            attributes[2] = .{ .name = "style", .value = element.inline_css };
            node.* = .{ .tag = element.tag, .attributes = attributes,
                .parent = if (i == 0) null else @intCast(i - 1) };
        }
        return result;
    }

    fn profile(a: A, path: []const styles.CustomElement, css: []const u8, complete: bool) !styles.Profile {
        var result = try styles.parseForTargetAlloc(a, "", .screen);
        errdefer result.deinit();
        try styles.attachCustomProperties(&result, &.{.{ .css = css, .base_url = "" }},
            .{ .ancestors = path, .ancestor_path_complete = complete });
        return result;
    }
};

test "ID WMF6 custom ancestry requires the exact ordered retained day sequence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = IdWmf6AncestorFixture;
    const path = F.day[0..];
    const observed = try F.nodes(a, path);
    try requireIdWmf6AncestorSequence(path, observed);
    try std.testing.expectError(error.InvalidStylesheetImports,
        requireIdWmf6AncestorSequence(path, observed[0 .. observed.len - 1]));
    {
        const changed = try a.dupe(styles.ObservedStyleNode, observed);
        const saved = changed[2];
        changed[2] = changed[3];
        changed[3] = saved;
        try std.testing.expectError(error.InvalidStylesheetImports, requireIdWmf6AncestorSequence(path, changed));
    }
    {
        const changed = try a.dupe(styles.ObservedStyleNode, observed);
        changed[3].parent = 1;
        try std.testing.expectError(error.InvalidStylesheetImports, requireIdWmf6AncestorSequence(path, changed));
    }
    for ([_]usize{ 0, 1, 2 }) |field| {
        const changed = try F.nodes(a, path);
        const attributes = try a.dupe(styles.FigureObservedAttribute, changed[6].attributes);
        attributes[field].value = "changed";
        changed[6].attributes = attributes;
        try std.testing.expectError(error.InvalidStylesheetImports, requireIdWmf6AncestorSequence(path, changed));
    }
    {
        const changed = try a.dupe(styles.CustomElement, path);
        changed[6].classes = "vector-body skin-theme-clientpref-night";
        try std.testing.expectError(error.InvalidStylesheetImports, requireIdWmf6AncestorSequence(changed, observed));
    }
    {
        const changed = try a.dupe(styles.CustomElement, path);
        changed[0].root = false;
        try std.testing.expectError(error.InvalidStylesheetImports, requireIdWmf6AncestorSequence(changed, observed));
    }
    {
        const changed = try F.nodes(a, path);
        const attributes = try a.alloc(styles.FigureObservedAttribute, 4);
        @memcpy(attributes[0..3], changed[6].attributes);
        attributes[3] = .{ .name = "CLASS", .value = path[6].classes };
        changed[6].attributes = attributes;
        try std.testing.expectError(error.InvalidStylesheetImports, requireIdWmf6AncestorSequence(path, changed));
    }
}

test "ID WMF6 custom ancestry resolves day faded font without excluding night or unknown selectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = IdWmf6AncestorFixture;
    try requireIdWmf6AncestorSequence(F.day[0..], try F.nodes(a, &F.day));
    var day = try F.profile(a, &F.day, F.palette, true);
    defer day.deinit();
    const known = try styles.customColorValue(a, day.custom_properties.?.root_environment, "var(--faded-font,#333)");
    try std.testing.expect(known == .known);
    try std.testing.expectEqualStrings("#333", known.known);
    // Legacy incomplete ancestry must retain its prior uncertainty.
    var legacy = try F.profile(a, &F.day, F.palette, false);
    defer legacy.deinit();
    try std.testing.expect((try styles.customColorValue(a, legacy.custom_properties.?.root_environment,
        "var(--faded-font,#333)")) == .unknown);

    const night_path = try a.dupe(styles.CustomElement, &F.day);
    night_path[0].classes = "client-nojs skin-theme-clientpref-night";
    try requireIdWmf6AncestorSequence(night_path, try F.nodes(a, night_path));
    var night = try F.profile(a, night_path, F.palette, true);
    defer night.deinit();
    // A present necessary ancestor does not prove the complex selector matched.
    // It must not be excluded to recover the day default or the var fallback.
    try std.testing.expect((try styles.customColorValue(a, night.custom_properties.?.root_environment,
        "var(--faded-font,#333)")) == .unknown);

    var unknown = try F.profile(a, &F.day,
        ":root{--faded-font:#333}:has(.unobserved) body{--faded-font:#E0E0E0}", true);
    defer unknown.deinit();
    try std.testing.expect((try styles.customColorValue(a, unknown.custom_properties.?.root_environment,
        "var(--faded-font,#333)")) == .unknown);
}

// The exact paired original remains build-time data. Its compact envelope is
// independently bounded from the decoded witness and keeps the site cap intact.
pub fn decodeWrappedPhonosSnapshotAlloc(a: A, encoded: []const u8) ![]u8 {
    const zipped_bytes = 51464;
    if (encoded.len != std.base64.standard.Encoder.calcSize(zipped_bytes)) return error.InvalidStylesheetImports;
    const count = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.InvalidStylesheetImports;
    if (count != zipped_bytes) return error.InvalidStylesheetImports;
    const zipped = try a.alloc(u8, zipped_bytes);
    defer a.free(zipped);
    std.base64.standard.Decoder.decode(zipped, encoded) catch return error.InvalidStylesheetImports;
    if (!std.mem.eql(u8, &sha256(zipped), "1620a1cfcc42919cc51a1bd146d31f5987edc678af7b1380555b8fd323963b68")) return error.InvalidStylesheetImports;
    const Gzip = @import("figure_raw_gzip.zig");
    const witness = try a.alloc(u8, 365505);
    errdefer a.free(witness);
    var input: std.Io.Reader = .fixed(zipped);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var stream = Gzip.init(&input, &window, witness.len);
    if ((Gzip.readAt(&stream, witness, 0) catch return error.InvalidStylesheetImports) != witness.len)
        return error.InvalidStylesheetImports;
    // Force its EOF/CRC check even when the exact output buffer filled.
    var eof: [1]u8 = undefined;
    if ((Gzip.readAt(&stream, &eof, witness.len) catch return error.InvalidStylesheetImports) != 0 or
        !stream.done or !std.mem.eql(u8, &sha256(witness), "d1652f0848fcb9b7303157d4eb5521cab2e890eaaa4f5b8c9f2d8e1042f97538"))
        return error.InvalidStylesheetImports;
    return witness;
}

