//! Ordinary Reader pane navigation, after modal and page-specific key handling.
const std = @import("std");
const term = @import("terminal.zig");

pub const Focus = enum {
    search,
    matches,
    entry,

    const Action = enum { handled, read, search, insert };

    pub fn searchField(self: Focus, allocator: std.mem.Allocator, query: []const u8, cursor: usize, cells: usize) !?QueryDisplay {
        if (self != .search) return null;
        return try queryDisplay(allocator, query, cursor, cells);
    }

    // State owns the dictionary, query, and visit history. A null action leaves
    // the key for its normal pane command (list movement, shortcuts, etc.).
    pub fn route(self: *Focus, event: term.Event, has_results: bool) ?Action {
        switch (event.key) {
            .escape => {
                if (self.* != .entry) return .search;
                self.* = .matches;
            },
            .tab => switch (self.*) {
                .search => self.* = .matches,
                .matches => {
                    self.* = .entry;
                    return .read;
                },
                .entry => self.* = .search,
            },
            .enter => if (has_results) {
                self.* = .entry;
                return .read;
            },
            .up, .down => {
                if (self.* != .search or !has_results) return null;
                self.* = .matches;
            },
            .text => {
                if (self.* != .search and !event.pasted) return null;
                self.* = .search;
                return .insert;
            },
            else => return null,
        }
        return .handled;
    }
};

pub fn insertQuery(buffer: []u8, len: *usize, cursor: *usize, text: []const u8) bool {
    if (text.len > buffer.len - len.*) return false;
    std.mem.copyBackwards(u8, buffer[cursor.* + text.len .. len.* + text.len], buffer[cursor.*..len.*]);
    @memcpy(buffer[cursor.*..][0..text.len], text);
    len.* += text.len;
    cursor.* += text.len;
    return true;
}

// The query retains its original bytes for search and editing. Measure the
// exact escaped display, and scroll only past complete original clusters.
pub const QueryDisplay = struct {
    text: []u8,
    caret_cells: usize,

    pub fn showCaret(self: QueryDisplay, writer: *std.Io.Writer, row: usize, column: usize) !void {
        try writer.print("\x1b[{d};{d}H\x1b[?25h", .{ row, column + self.caret_cells });
    }
};
pub fn queryDisplay(a: std.mem.Allocator, query: []const u8, cursor: usize, cells: usize) !QueryDisplay {
    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    var boundaries: std.ArrayList(usize) = .empty;
    defer boundaries.deinit(a);
    try boundaries.append(a, 0);
    var raw: usize = 0;
    while (raw < cursor) {
        const end = @min(cursor, term.nextClusterEnd(query, raw));
        try term.writeSafeText(&rendered.writer, query[raw..end]);
        try boundaries.append(a, rendered.written().len);
        raw = end;
    }
    const rendered_cursor = rendered.written().len;
    try term.writeSafeText(&rendered.writer, query[cursor..]);
    // Match the single-line field's existing whitespace presentation.
    for (rendered.written()) |*byte| if (byte.* == '\n' or byte.* == '\t') {
        byte.* = ' ';
    };
    const visible = fitQuery(rendered.written()[0..rendered_cursor], boundaries.items, @max(cells, 1));
    return .{ .text = try a.dupe(u8, rendered.written()[visible.start..]), .caret_cells = visible.caret_cells };
}

fn fitQuery(prefix: []const u8, boundaries: []const usize, cells: usize) struct { start: usize, caret_cells: usize } {
    // The escaped field contains text only, so each measured atom is a cluster.
    var remaining = term.cellWidth(prefix);
    var pos: usize = 0;
    for (boundaries) |start| {
        while (pos < start) {
            const end = term.nextClusterEnd(prefix, pos);
            remaining -= term.clusterWidth(prefix, pos, end);
            pos = end;
        }
        // Scrolling starts on a raw editing boundary. Escaping can change the
        // rendered cluster there, so only subtract entire rendered clusters.
        const width = if (start == pos) remaining else term.cellWidth(prefix[start..]);
        if (width < cells) return .{ .start = start, .caret_cells = width };
    }
    unreachable; // The final boundary is the cursor, with zero remaining cells.
}

test "Reader field scrolls at the first fitting raw editing boundary" {
    term.initLocale();
    const a = std.testing.allocator;
    for ([_][]const u8{
        "",                "abcdefghij",
        "a\t猫\nb",
        "x\u{9b}\u{301}y",
        "का\u{93e}x",
        "🇦🇺🇳🇿🇯x",
        "a👩\u{200d}💻b",
        "x👩\u{200d}",
        "a\u{200e}\u{200d}猫z",
    }) |query| {
        for (0..query.len + 1) |cursor| {
            if (cursor < query.len and query[cursor] & 0xc0 == 0x80) continue;
            for ([_]usize{ 0, 1, 2, 3, 4, 6, 7, 10, 25 }) |cells| {
                const field = try queryDisplay(a, query, cursor, cells);
                defer a.free(field.text);
                // Independently measure every eligible suffix, including when
                // the cursor is between scalars of an unfinished input cluster.
                var start: usize = 0;
                while (true) {
                    var expected: std.Io.Writer.Allocating = .init(a);
                    defer expected.deinit();
                    try term.writeSafeText(&expected.writer, query[start..cursor]);
                    const caret = expected.written().len;
                    try term.writeSafeText(&expected.writer, query[cursor..]);
                    for (expected.written()) |*byte| if (byte.* == '\n' or byte.* == '\t') {
                        byte.* = ' ';
                    };
                    const width = term.cellWidth(expected.written()[0..caret]);
                    if (width < @max(cells, 1)) {
                        try std.testing.expectEqual(width, field.caret_cells);
                        try std.testing.expectEqualStrings(expected.written(), field.text);
                        break;
                    }
                    start = @min(cursor, term.nextClusterEnd(query, start));
                }
            }
        }
    }

    // An offset inside a rendered join must be measured from that offset.
    const joined = "x👩\u{200d}💻";
    const visible = fitQuery(joined, &.{ 0, "x👩".len, joined.len }, 2);
    try std.testing.expectEqual(joined.len, visible.start);
    try std.testing.expectEqual(@as(usize, 0), visible.caret_cells);
    const laptop = "x👩\u{200d}".len;
    const interior = fitQuery(joined, &.{ 0, laptop, joined.len }, 3);
    try std.testing.expectEqual(laptop, interior.start);
    try std.testing.expectEqual(term.cellWidth("💻"), interior.caret_cells);
}

test "Reader Back then a delayed paste returns literal input to the search field" {
    term.initLocale();
    const a = std.testing.allocator;
    var input: term.Input = .{};
    var focus: Focus = .search;
    var buffer: [32]u8 = undefined;
    var len: usize = 0;
    var cursor: usize = 0;
    try std.testing.expect(insertQuery(&buffer, &len, &cursor, "c猫"));
    cursor = 1;
    for ("\x1b[") |byte| try std.testing.expect(input.feed(byte) == null);
    try std.testing.expectEqual(.handled, focus.route(input.feed('B').?, true).?);
    try std.testing.expectEqual(Focus.matches, focus);
    try std.testing.expectEqual(.read, focus.route(input.feed('\r').?, true).?);
    try std.testing.expectEqual(Focus.entry, focus);
    try std.testing.expect(try focus.searchField(a, buffer[0..len], cursor, 25) == null);

    try std.testing.expect(input.feed(0x1b) == null);
    try std.testing.expectEqual(.handled, focus.route(input.flushEscape().?, true).?);
    try std.testing.expectEqual(Focus.matches, focus);
    try std.testing.expect(try focus.searchField(a, buffer[0..len], cursor, 25) == null);

    for ("\x1b[20") |byte| try std.testing.expect(input.feed(byte) == null);
    try std.testing.expect(input.flushEscape() == null);
    try std.testing.expect(input.flushEscape() == null);
    for ("0~") |byte| try std.testing.expect(input.feed(byte) == null);
    try std.testing.expectEqual(Focus.matches, focus);
    for ("q/") |byte| {
        const event = input.feed(byte).?;
        try std.testing.expect(event.pasted);
        try std.testing.expectEqualStrings(&.{byte}, event.bytes[0..event.len]);
        try std.testing.expectEqual(.insert, focus.route(event, true).?);
        try std.testing.expect(insertQuery(&buffer, &len, &cursor, event.bytes[0..event.len]));
        try std.testing.expectEqual(Focus.search, focus);
    }
    for ("\x1b[201~") |byte| try std.testing.expect(input.feed(byte) == null);
    try std.testing.expectEqualStrings("cq/猫", buffer[0..len]);
    try std.testing.expectEqual(@as(usize, 3), cursor);
    const field = (try focus.searchField(a, buffer[0..len], cursor, 25)).?;
    defer a.free(field.text);
    try std.testing.expectEqualStrings("cq/猫", field.text);
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try field.showCaret(&output.writer, 4, 13);
    try std.testing.expectEqualStrings("\x1b[4;16H\x1b[?25h", output.written());
    try std.testing.expectEqual(.handled, focus.route(input.feed('\t').?, true).?);
    try std.testing.expectEqual(Focus.matches, focus);
    try std.testing.expect(focus.route(input.feed('q').?, true) == null);
}

test "Reader Back immediately followed by the paste opener delivers each event once" {
    const opener = "\x1b[200~";
    for (2..opener.len) |split| {
        var input: term.Input = .{};
        var focus: Focus = .entry;
        try std.testing.expect(input.feed(0x1b) == null);
        const back = input.feed(opener[0]).?;
        try std.testing.expectEqual(term.Key.escape, back.key);
        try std.testing.expectEqual(.handled, focus.route(back, true).?);
        for (opener[1..split]) |byte| try std.testing.expect(input.feed(byte) == null);
        try std.testing.expect(input.flushEscape() == null);
        for (opener[split..]) |byte| try std.testing.expect(input.feed(byte) == null);
        try std.testing.expectEqual(Focus.matches, focus);
        const text = input.feed('q').?;
        try std.testing.expect(text.pasted);
        try std.testing.expectEqual(.insert, focus.route(text, true).?);
        try std.testing.expectEqual(Focus.search, focus);
    }
}

test "Reader ignores an incomplete unrelated control without moving focus" {
    var input: term.Input = .{};
    var focus: Focus = .entry;
    for ("\x1b[99") |byte| try std.testing.expect(input.feed(byte) == null);
    try std.testing.expect(input.flushEscape() == null);
    const command = input.feed('q').?;
    try std.testing.expect(!command.pasted);
    try std.testing.expect(focus.route(command, true) == null);
    try std.testing.expectEqual(Focus.entry, focus);
}
