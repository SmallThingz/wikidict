//! Terminal editor for a compiled page-creation action.
const std = @import("std");
const term = @import("terminal.zig");
const links = @import("body_links.zig");
const library = @import("library.zig");
const A = std.mem.Allocator;

pub fn matchesSource(scope: []const u8, endpoint: []const u8) bool {
    const wiki = library.editionWiki(scope) orelse return false;
    const label = wiki[0 .. wiki.len - "wiktionary".len];
    const start = "https://";
    const end = ".wiktionary.org/w/index.php";
    if (label.len == 0 or endpoint.len != start.len + label.len + end.len or
        !std.mem.startsWith(u8, endpoint, start) or !std.mem.endsWith(u8, endpoint, end)) return false;
    for (label, endpoint[start.len..][0..label.len]) |byte, actual|
        if ((if (byte == '_') @as(u8, '-') else byte) != actual) return false;
    return true;
}

fn component(w: *std.Io.Writer, text: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "*-._", byte) != null) {
            try w.writeByte(byte);
        } else if (byte == ' ') {
            try w.writeByte('+');
        } else {
            try w.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
    }
}

pub const Editor = struct {
    id: links.Identity,
    title: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    button_focused: bool = false,
    submitted: ?[]u8 = null,

    pub fn clearTarget(self: *Editor, a: A) void {
        if (self.submitted) |target| a.free(target);
        self.submitted = null;
    }
    pub fn deinit(self: *Editor, a: A) void {
        self.clearTarget(a);
        self.title.deinit(a);
    }
    pub fn edit(self: *Editor, a: A, event: term.Event) !void {
        if (self.button_focused) return;
        const bytes = self.title.items;
        switch (event.key) {
            .text => {
                try self.title.insertSlice(a, self.cursor, event.bytes[0..event.len]);
                self.cursor += event.len;
            },
            .clear => { self.title.clearRetainingCapacity(); self.cursor = 0; },
            .backspace, .delete => {
                const start = if (event.key == .delete) self.cursor else term.previousClusterStart(bytes, self.cursor);
                const end = if (event.key == .backspace) self.cursor else term.nextClusterEnd(bytes, self.cursor);
                std.mem.copyForwards(u8, bytes[start..][0 .. bytes.len - end], bytes[end..]);
                self.title.shrinkRetainingCapacity(bytes.len - (end - start));
                self.cursor = start;
            },
            .left => { self.cursor = term.previousClusterStart(bytes, self.cursor); return; },
            .right => { self.cursor = term.nextClusterEnd(bytes, self.cursor); return; },
            .home => { self.cursor = 0; return; },
            .end => { self.cursor = bytes.len; return; },
            else => return,
        }
        self.clearTarget(a);
    }
    pub fn submit(self: *Editor, a: A, link: links.Occurrence) !bool {
        const field = link.title_field orelse return error.InvalidPresentation;
        if (field.required and self.title.items.len == 0) {
            self.button_focused = false;
            return false;
        }
        var url: std.Io.Writer.Allocating = .init(a);
        defer url.deinit();
        try url.writer.writeAll(link.target);
        try url.writer.writeAll("?action=edit&title=");
        try component(&url.writer, self.title.items);
        try url.writer.writeAll("&create=");
        try component(&url.writer, link.label);
        const target = try a.dupe(u8, url.written());
        self.clearTarget(a);
        self.submitted = target;
        return true;
    }
};

test "terminal form activation collects an optional cell field and uses HTML form bytes" {
    const a = std.testing.allocator;
    var focus: links.State = .{};
    defer focus.deinit();
    focus.begin(a);
    const path: @import("disclosure_state.zig").Path = .{ .section = 0, .block = 1 };
    const field = @import("model.zig").Span{ .inputbox_create = .{
        .action_url = "https://zh-min-nan.wiktionary.org/w/index.php", .title_label = "Page", .placeholder = "Title",
        .required = false, .size_chars = 2, .button_label = "Create +",
    } };
    try focus.block(.{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{field} }} }} } }, path, &.{});
    try std.testing.expect(focus.move(true));
    const item = focus.current().?;
    try std.testing.expect(item.id.field == .cell_spans and item.id.path.steps[0].kind == .table_cell);
    try std.testing.expectEqualStrings("Title", item.title_field.?.placeholder.?);
    try std.testing.expect(matchesSource("zh_min_nanwiktionary-20261001", item.target));
    try std.testing.expect(!matchesSource("tiwiktionary-20261001", item.target));
    var edit: Editor = .{ .id = item.id };
    defer edit.deinit(a);
    try std.testing.expect(try edit.submit(a, item));
    try std.testing.expectEqualStrings("https://zh-min-nan.wiktionary.org/w/index.php?action=edit&title=&create=Create+%2B", edit.submitted.?);
    var input: term.Input = .{};
    for ("x\u{0301}y") |byte| if (input.feed(byte)) |event| try edit.edit(a, event);
    try edit.edit(a, .{ .key = .left });
    try edit.edit(a, .{ .key = .backspace });
    try std.testing.expectEqualStrings("y", edit.title.items);
    try std.testing.expect(edit.submitted == null);
}
