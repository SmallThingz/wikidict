const std = @import("std");
const registry = @import("namespace_registry");
const missing = @import("missing_dependency");
const src = @import("source_inputbox_create.zig");

const Case = struct { title: []const u8, raw: []const u8, expanded: []const u8, at: usize };
const pages = [_]Case{
    .{ .title = "Old Main Page", .raw = @embedFile("testdata/dv-inputbox-create/old.wikitext"), .expanded = @embedFile("testdata/dv-inputbox-create/old.expanded"), .at = 4700 },
    .{ .title = "Future Main Page", .raw = @embedFile("testdata/dv-inputbox-create/future.wikitext"), .expanded = @embedFile("testdata/dv-inputbox-create/future.expanded"), .at = 1429 },
};
const token = "<inputbox>\nbgcolor=#F0F0FF\ntype=create\n</inputbox>";

test "indexed Divehi form binds both genuine Worker frames and preserves the owned occurrence" {
    var ns = try registry.Registry.init(std.testing.allocator, @embedFile("testdata/dv-inputbox-create/namespace-registry.tsv"));
    defer ns.deinit();
    for (pages) |page| {
        const rooted = missing.Text.untracked(page.expanded);
        const owned = src.bind(&ns, page.title, page.raw, rooted) orelse return error.MissingBinding;
        try std.testing.expectEqual(page.at, owned.start);
        try std.testing.expectEqualStrings(token, owned.source());
        const value = owned.current(&ns, page.title, page.expanded[page.at..][0..token.len]) orelse return error.MissingControl;
        try std.testing.expectEqualStrings("https://dv.wiktionary.org/w/index.php", value.action_url);
        try std.testing.expectEqualStrings("މަޒުމޫނެއް ފައްޓަވާ", value.button_label);
        try std.testing.expectEqualStrings("#F0F0FF", value.background.?);
        try std.testing.expectEqualStrings("rtl", value.direction.?);
        try std.testing.expect(value.required and value.size_chars == 50 and value.placeholder.?.len == 0);
        const prepared = try std.testing.allocator.dupe(u8, page.expanded);
        defer std.testing.allocator.free(prepared);
        const projected = owned.projected(.untracked(prepared), page.at) orelse return error.MissingProjection;
        try std.testing.expect(projected.current(&ns, page.title, prepared[page.at..][0..token.len]) != null);
        try std.testing.expect(owned.current(&ns, page.title, prepared[page.at..][0..token.len]) == null);
    }
}

test "indexed Divehi form withholds crossed owners changed source and unknown or overlapping ranges" {
    var ns = try registry.Registry.init(std.testing.allocator, @embedFile("testdata/dv-inputbox-create/namespace-registry.tsv"));
    defer ns.deinit();
    for (pages, 0..) |page, i| {
        const peer = pages[1 - i];
        const rooted = missing.Text.untracked(page.expanded);
        try std.testing.expect(src.bind(&ns, peer.title, page.raw, rooted) == null);
        try std.testing.expect(src.bind(&ns, page.title, peer.raw, rooted) == null);
        try std.testing.expect(src.bind(&ns, page.title, page.raw, .untracked(peer.expanded)) == null);
        try std.testing.expect(src.bind(null, page.title, page.raw, rooted) == null);
        try std.testing.expect(src.bind(&ns, page.title, null, rooted) == null);
        try std.testing.expect(src.bind(&ns, page.title, page.raw, .transformed(page.expanded)) == null);
        const conflict = [_]missing.Range{.{ .start = @intCast(page.at), .end = @intCast(page.at + 1), .occurrence = 1 }};
        try std.testing.expect(src.bind(&ns, page.title, page.raw, .{ .bytes = page.expanded, .ranges = &conflict }) == null);
    }
}

test "indexed Divehi form retains the dated Tigrinya homepage binding" {
    var ns = try registry.Registry.init(std.testing.allocator, @embedFile("testdata/ti-greeting-linked-gloss/namespace-registry.tsv"));
    defer ns.deinit();
    const raw = @embedFile("testdata/ti-inputbox-create/original.wikitext");
    const owned = src.bind(&ns, src.title, raw, .untracked(raw)) orelse return error.MissingTigrinyaBinding;
    const control = owned.current(&ns, src.title, owned.source()) orelse return error.MissingTigrinyaControl;
    try std.testing.expectEqualStrings("https://ti.wiktionary.org/w/index.php", control.action_url);
    try std.testing.expectEqualStrings("ገጽ ፍጠር", control.button_label);
    try std.testing.expect(control.background == null);
    try std.testing.expectEqualStrings("ltr", control.direction.?);
    try std.testing.expect(src.bind(&ns, pages[0].title, pages[0].raw, .untracked(pages[0].expanded)) == null);
}
