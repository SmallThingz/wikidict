//! Semantic keyboard navigation over source-owned occurrences. No screen-text matching.
const std = @import("std");
const model = @import("model.zig");
const T = @import("blob_encoder").presentation_types;
const disclosure = @import("disclosure_state.zig");
const reader_media = @import("reader_media.zig");
const A = std.mem.Allocator;

pub const Field = enum { block_spans, table_caption, cell_spans, figure_content, figure_caption, flow_spans, figure_video };
pub const Identity = struct {
    path: disclosure.Path,
    field: Field,
    span: usize,
    // Maintained visual-fallback emission within this exact source span, never a rendered row ordinal.
    leaf: usize,
    pub fn equal(a: Identity, b: Identity) bool {
        return disclosure.Path.equal(a.path, b.path) and a.field == b.field and a.span == b.span and a.leaf == b.leaf;
    }
};
pub const Action = enum { internal, external, media, video_source, video_play, create_page };
pub const TitleField = struct {
    label: ?[]const u8,
    placeholder: ?[]const u8,
    required: bool,
    size_chars: u32,
};
pub const Occurrence = struct {
    id: Identity,
    label: []const u8,
    target: []const u8,
    language: []const u8,
    fragment: ?[]const u8,
    action: Action,
    video: ?reader_media.VideoAction = null,
    title_field: ?TitleField = null,
    direct_definition: bool = false,
};
pub const max_links = 4096;
pub const max_owned_bytes = 2 * 1024 * 1024;

fn optionalLength(value: ?[]const u8) usize {
    return if (value) |text| text.len else 0;
}

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    items: std.ArrayList(Occurrence) = .empty,
    focused: ?Identity = null,
    section: usize = 0,
    unavailable: bool = false,
    owned_bytes: usize = 0,
    remaining: usize = T.max_presentation_items,
    // Optional read-only media query follows exactly this visibility walk.
    // It never creates navigation identities or owns borrowed Entry strings.
    media_query: ?struct { catalogue: []const model.Media, visible: []bool } = null,
    projection: enum { interactive, complete } = .interactive,

    pub fn deinit(self: *State) void { self.reset(); }
    pub fn reset(self: *State) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }
    pub fn begin(self: *State, a: A) void {
        const focus = self.focused;
        self.reset();
        self.arena = std.heap.ArenaAllocator.init(a);
        self.focused = focus;
    }
    fn refuse(self: *State) void {
        self.unavailable = true;
        if (self.media_query) |query| @memset(query.visible, false);
        self.items.clearRetainingCapacity();
        self.focused = null;
    }
    fn charge(self: *State) bool {
        if (self.unavailable) return false;
        if (self.remaining == 0) { self.refuse(); return false; }
        self.remaining -= 1;
        return true;
    }
    pub fn focusedIndex(self: State) ?usize {
        if (self.focused) |id| for (self.items.items, 0..) |item, i| if (Identity.equal(id, item.id)) return i;
        return null;
    }
    pub fn current(self: State) ?Occurrence {
        return if (self.focusedIndex()) |i| self.items.items[i] else null;
    }
    pub fn end(self: *State) void {
        if (self.focusedIndex() == null) self.focused = null;
    }
    pub fn move(self: *State, forward: bool) bool {
        if (self.unavailable or self.items.items.len == 0) return false;
        const n = self.items.items.len;
        const next = if (self.focusedIndex()) |i| (if (forward) (i + 1) % n else (i + n - 1) % n)
            else if (forward) @as(usize, 0) else n - 1;
        self.focused = self.items.items[next].id;
        return true;
    }
    pub fn clearFocus(self: *State) bool {
        const changed = self.focused != null;
        self.focused = null;
        return changed;
    }
    fn observe(self: *State, id: Identity, span: model.Span) !void {
        if (self.media_query) |query| {
            for (query.catalogue, query.visible) |item, *visible| {
                if (spanOwnsMedia(span, item.file)) visible.* = true;
            }
            return;
        }
        const form = span.inputbox_create;
        if (form != null) {
            if (!T.validSpanInputBoxCreate(span)) return error.InvalidPresentation;
        } else {
            if (span.kind != .link and span.kind != .external_link) return;
            if (span.target.len == 0 and span.target_fragment == null) return;
        }
        const label = if (form) |f| f.button_label else if (span.text.len == 0 and span.trail.len == 0) "[media or empty label]" else span.text;
        const target = if (form) |f| f.action_url else span.target;
        const field_bytes = if (form) |f| optionalLength(f.title_label) + optionalLength(f.placeholder) else 0;
        const size = field_bytes + label.len + span.trail.len + target.len + span.language.len + (if (span.target_fragment) |fragment| fragment.len else 0);
        if (self.items.items.len == max_links or size > max_owned_bytes - self.owned_bytes) { self.refuse(); return; }
        const a = (if (self.arena) |*arena| arena.allocator() else return error.InvalidPresentation);
        for (self.items.items) |old| if (Identity.equal(old.id, id)) return error.InvalidPresentation;
        try self.items.append(a, .{ .id = id, .label = try std.mem.concat(a, u8, &.{ label, span.trail }),
            .target = try a.dupe(u8, target), .language = try a.dupe(u8, span.language),
            .fragment = if (span.target_fragment) |fragment| try a.dupe(u8, fragment) else null,
            .action = if (form != null) .create_page else action(span),
            .title_field = if (form) |f| .{
                .label = if (f.title_label) |v| try a.dupe(u8, v) else null,
                .placeholder = if (f.placeholder) |v| try a.dupe(u8, v) else null,
                .required = f.required, .size_chars = f.size_chars,
            } else null });
        self.owned_bytes += size;
    }
    fn collectInlineActionGroup(self: *State, owner: model.Span, id: Identity) !void {
        const a = (if (self.arena) |*arena| arena.child_allocator else return error.InvalidPresentation);
        const Label = struct {
            state: *State,
            allocator: A,
            text: std.ArrayList(u8) = .empty,

            fn emit(label: *@This(), leaf: model.Span) !void {
                if (!label.state.charge()) return;
                const size = label.text.items.len +| leaf.text.len +| leaf.trail.len;
                if (size > max_owned_bytes - label.state.owned_bytes) {
                    label.state.refuse();
                    return;
                }
                try label.text.appendSlice(label.allocator, leaf.text);
                try label.text.appendSlice(label.allocator, leaf.trail);
            }
        };
        var label: Label = .{ .state = self, .allocator = a };
        defer label.text.deinit(a);
        // Visual leaves supply the label and validate the tree. The stored
        // group, rather than each painted leaf, owns the keyboard action.
        try T.visitRubyVisualFallback(&[_]model.Span{owner}, &label, Label.emit);
        if (self.unavailable) return;
        var occurrence = owner;
        occurrence.text = label.text.items;
        try self.observe(id, occurrence);
    }

    pub fn spans(self: *State, values: []const model.Span, path: disclosure.Path, field: Field) anyerror!void {
        for (values, 0..) |span, index| {
            if (!self.charge()) return;
            if (span.inline_action_group != null and self.media_query == null) {
                try self.collectInlineActionGroup(span, .{ .path = path, .field = field, .span = index, .leaf = 0 });
                continue;
            }
            const Emit = struct {
                state: *State, path: disclosure.Path, field: Field, span: usize, leaf: usize = 0,
                fn emit(context: *@This(), value: model.Span) !void {
                    const id: Identity = .{ .path = context.path, .field = context.field, .span = context.span, .leaf = context.leaf };
                    context.leaf += 1;
                    if (context.state.charge()) try context.state.observe(id, value);
                }
            };
            var context: Emit = .{ .state = self, .path = path, .field = field, .span = index };
            // Same terminal fallback as output.zig: inherited actions retained, clipped absolute children omitted.
            const one: []const model.Span = &.{span};
            try T.visitRubyVisualFallback(one, &context, Emit.emit);
        }
    }
    pub fn collectBlock(self: *State, value: model.Block, path: disclosure.Path, controls: *const disclosure.State) !void {
        const first = self.items.items.len;
        self.block(value, path, controls) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => self.refuse(), // Navigation cannot suppress an otherwise readable body.
        };
        if (self.unavailable or value.kind != .definition or path.len != 0) return;
        for (self.items.items[first..]) |*item| {
            if (item.action != .internal or item.id.path.len != 0 or item.id.field != .block_spans or item.id.leaf != 0) continue;
            const source = value.spans[item.id.span];
            item.direct_definition = source.kind == .link and source.language.len == 0 and source.target_fragment == null and
                source.ruby == null and source.inline_box_group == null and source.inline_action_group == null and
                source.inline_padding_group == null and source.clipped_absolute == null and std.mem.eql(u8, source.target, item.target);
        }
    }
    pub fn block(self: *State, value: model.Block, path: disclosure.Path, controls: *const disclosure.State) anyerror!void {
        if (path.section != self.section or !self.charge()) return;
        if (T.contentBox(value)) |box| {
            const edge: disclosure.Edge = if (value.description_body != null) .description else .container;
            for (box.blocks, 0..) |child, i| {
                if (self.projection == .interactive) if (box.disclosure) |policy| if (i == policy.content_index and controls.closed(path, policy.initially_collapsed)) continue;
                try self.block(child, try path.child(edge, i, 0), controls);
            }
            return;
        }
        if (value.table) |table_value| return self.table(table_value, path, controls);
        if (value.flow) |parts| return self.flow(parts, path, controls);
        if (value.figure) |figure_value| return self.figure(figure_value, path, controls);
        try self.spans(value.spans, path, .block_spans);
    }
    fn table(self: *State, value: model.Table, path: disclosure.Path, controls: *const disclosure.State) anyerror!void {
        if (!self.charge()) return;
        if (!T.validTableCaptionDisclosure(value)) return error.InvalidPresentation;
        if (value.caption_blocks) |blocks| {
            for (blocks, 0..) |child, i| try self.block(child, try path.child(.table_caption, i, 0), controls);
        } else try self.spans(value.caption, path, .table_caption);
        if (self.projection == .interactive) if (value.caption_disclosure) |policy| if (controls.closed(path, policy.initially_collapsed)) return;
        for (value.rows, 0..) |row, r| for (row.cells, 0..) |cell, c| {
            if (!self.charge()) return;
            const cell_path = try path.child(.table_cell, r, c);
            if (cell.blocks) |blocks| {
                for (blocks, 0..) |child, i| try self.block(child, try cell_path.child(.cell_block, i, 0), controls);
            } else {
                try self.spans(cell.spans, cell_path, .cell_spans);
                if (cell.nested_table) |nested| try self.table(nested, try cell_path.child(.nested_table, 0, 0), controls);
            }
        };
    }
    fn observeVideo(self: *State, path: disclosure.Path, value: T.Figure) !void {
        if (self.media_query != null) return;
        if (!T.validFigure(value)) return error.InvalidPresentation;
        const video = value.content.video;
        if (video.screen_max_width != null or video.layout != null) return error.UnsupportedVideoGeometry;
        const a = (if (self.arena) |*arena| arena.allocator() else return error.InvalidPresentation);
        const actions = try reader_media.videoActions(a, video.control);
        const label = try std.fmt.allocPrint(a, "Open source file: {s}", .{video.action.text});
        try self.appendVideo(a, .{ .path = path, .field = .figure_content, .span = 0, .leaf = 0 },
            label, video.action.target, actions.source, .video_source);
        try self.appendVideo(a, .{ .path = path, .field = .figure_video, .span = 0, .leaf = 0 },
            "Play video clip", video.action.target, actions.play, .video_play);
    }

    fn appendVideo(self: *State, a: A, id: Identity, label: []const u8, target: []const u8, video: reader_media.VideoAction, tag: Action) !void {
        if (!self.charge()) return;
        const size = label.len + target.len + video.url().len;
        if (self.items.items.len == max_links or size > max_owned_bytes - self.owned_bytes) {
            self.refuse();
            return;
        }
        for (self.items.items) |old| if (Identity.equal(old.id, id)) return error.InvalidPresentation;
        try self.items.append(a, .{
            .id = id, .label = label, .target = try a.dupe(u8, target),
            .language = "", .fragment = null, .action = tag,
            .video = video.withUrl(try a.dupe(u8, video.url())),
        });
        self.owned_bytes += size;
    }

    fn figure(self: *State, value: T.Figure, path: disclosure.Path, controls: *const disclosure.State) anyerror!void {
        if (!self.charge()) return;
        if (value.content == .video) try self.observeVideo(path, value)
        else try self.spans(&.{value.content.span()}, path, .figure_content);
        if (value.caption_blocks) |blocks| {
            for (blocks, 0..) |child, i| try self.block(child, try path.child(.figure_caption, i, 0), controls);
        } else try self.spans(value.caption, path, .figure_caption);
    }
    fn flow(self: *State, values: []const T.FlowPart, path: disclosure.Path, controls: *const disclosure.State) anyerror!void {
        for (values, 0..) |part, i| {
            if (!self.charge()) return;
            const part_path = try path.child(.flow, i, 0);
            switch (part.kind) {
                .@"inline" => try self.spans(part.spans, part_path, .flow_spans),
                .figure => try self.figure(part.figure orelse return error.InvalidPresentation, part_path, controls),
                .scope => try self.flow((part.scope orelse return error.InvalidPresentation).parts, try part_path.child(.scope, 0, 0), controls),
            }
        }
    }
};


// The catalogue is not a visibility grant. Match real typed visible occurrences,
// using the maintained source-owner class before the legacy File target spelling.
fn spanOwnsMedia(span: model.Span, file: []const u8) bool {
    if (span.image) |image| return std.mem.eql(u8, image.file, file);
    const prefix = "wikidict-media-file-";
    var tokens = std.mem.tokenizeAny(u8, span.classes, " \t\r\n\x0b\x0c");
    var marked = false;
    var owned: ?[]const u8 = null;
    var count: usize = 0;
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "wikidict-media")) marked = true;
        if (std.mem.startsWith(u8, token, prefix)) { count += 1; owned = token[prefix.len..]; }
    }
    if (count != 0) {
        if (!marked or count != 1 or owned.?.len / 2 != file.len or owned.?.len % 2 != 0) return false;
        const hex = "0123456789abcdef";
        for (file, 0..) |byte, i| if (owned.?[i * 2] != hex[byte >> 4] or owned.?[i * 2 + 1] != hex[byte & 15]) return false;
        return true;
    }
    if (span.kind != .link or action(span) != .media) return false;
    const colon = std.mem.indexOfScalar(u8, span.target, ':') orelse return false;
    const ns = span.target[0..colon];
    if (!std.ascii.eqlIgnoreCase(ns, "File") and !std.ascii.eqlIgnoreCase(ns, "Image") and !std.ascii.eqlIgnoreCase(ns, "Media")) return false;
    const target = span.target[colon + 1 ..];
    if (target.len != file.len) return false;
    for (target, file) |x, y| if ((if (x == '_') @as(u8, ' ') else x) != (if (y == '_') @as(u8, ' ') else y)) return false;
    return true;
}

/// Caller owns the bool slice. The same typed paths gate navigation, media and
/// nested controls; references use the renderer's complete noninteractive mode.
pub fn visibleMedia(a: A, entry: model.Entry, controls: *const disclosure.State) ![]bool {
    if (entry.media.len > max_links) return error.InvalidPresentation;
    const visible = try a.alloc(bool, entry.media.len);
    errdefer a.free(visible);
    @memset(visible, false);
    var state: State = .{ .media_query = .{ .catalogue = entry.media, .visible = visible } };
    defer state.deinit();
    const root: disclosure.Path = .{ .section = 0, .block = 0 };
    try state.spans(entry.display_title, root, .block_spans);
    try state.spans(entry.preamble_spans, root, .block_spans);
    for (entry.sections, 0..) |section, s| {
        state.section = s;
        for (section.blocks, 0..) |block_value, b| try state.collectBlock(block_value, .{ .section = s, .block = b }, controls);
    }
    // entryMetadataProjected renders reference blocks completely, without controls.
    state.projection = .complete;
    state.section = entry.sections.len;
    for (entry.references, 0..) |reference, r| {
        if (reference.blocks) |blocks| {
            if (reference.spans.len != 0) return error.InvalidPresentation;
            const ref_path: disclosure.Path = .{ .section = state.section, .block = r };
            for (blocks, 0..) |block_value, b| try state.collectBlock(block_value, try ref_path.child(.container, b, 0), controls);
        } else try state.spans(reference.spans, root, .block_spans);
    }
    if (state.unavailable) return error.InvalidPresentation;
    return visible;
}

pub fn action(span: model.Span) Action {
    if (span.image != null or span.audio_control != null) return .media;
    var classes = std.mem.tokenizeAny(u8, span.classes, " \t\r\n\x0c");
    while (classes.next()) |name| if (std.mem.eql(u8, name, "wikidict-media") or std.mem.startsWith(u8, name, "wikidict-media-file-")) return .media;
    if (std.ascii.startsWithIgnoreCase(span.target, "File:") or std.ascii.startsWithIgnoreCase(span.target, "Image:") or std.ascii.startsWithIgnoreCase(span.target, "Media:")) return .media;
    if (span.kind == .external_link) return .external;
    return .internal;
}


test "TUI body links01 typed occurrences survive aliasing bidi and snapshot replacement" {
    const a = std.testing.allocator;
    const repeated = [_]model.Span{.{ .kind = .link, .text = "same", .target = "target", .language = "it", .target_fragment = "part" }};
    const nested: model.Block = .{ .kind = .paragraph, .flow = &.{.{ .kind = .scope, .scope = .{
        .mode = .isolate, .resolved_direction = .rtl, .parts = &.{.{ .kind = .@"inline", .spans = &repeated }},
    } }} };
    const table: model.Block = .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{
        .{ .blocks = &.{nested} }, .{ .blocks = &.{nested} },
    } }} } };
    var controls: disclosure.State = .{}; defer controls.deinit(a);
    var state: State = .{}; defer state.deinit();
    state.begin(a); state.section = 9;
    try state.block(table, .{ .section = 9, .block = 3 }, &controls); state.end();
    try std.testing.expectEqual(@as(usize, 2), state.items.items.len);
    try std.testing.expect(!Identity.equal(state.items.items[0].id, state.items.items[1].id));
    try std.testing.expect(state.move(true)); try std.testing.expect(state.move(true));
    const selected = state.focused.?;
    // A new arena/snapshot may move all addresses; typed identity remains fixed.
    state.begin(a); state.section = 9;
    try state.block(table, .{ .section = 9, .block = 3 }, &controls); state.end();
    try std.testing.expect(Identity.equal(selected, state.focused.?));
    try std.testing.expectEqualStrings("it", state.current().?.language);
    try std.testing.expectEqualStrings("part", state.current().?.fragment.?);
    try std.testing.expectEqualStrings("target", state.current().?.target);
    state.reset(); try std.testing.expect(state.current() == null and state.focused == null);
}

test "TUI body links01 collapsed ancestry removes only descendants and keeps caption occurrences" {
    const a = std.testing.allocator;
    const caption: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "caption", .target = "caption" }} };
    const child: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "child", .target = "child" }} };
    const owner: model.Block = .{ .kind = .container, .container = .{ .blocks = &.{ caption, child }, .disclosure = .{
        .content_index = 1, .initially_collapsed = true, .expand_label = "show", .collapse_label = "hide",
    } } };
    const path: disclosure.Path = .{ .section = 9, .block = 1 };
    var controls: disclosure.State = .{}; defer controls.deinit(a);
    var state: State = .{}; defer state.deinit();
    state.begin(a); state.section = 9; try state.block(owner, path, &controls); state.end();
    try std.testing.expectEqual(@as(usize, 1), state.items.items.len);
    try std.testing.expectEqualStrings("caption", state.items.items[0].target);
    try controls.observe(a, .{ .path = path, .initially_collapsed = true, .offset = 0 });
    try std.testing.expect(controls.move(true)); try std.testing.expect(try controls.toggle(a));
    state.begin(a); state.section = 9; try state.block(owner, path, &controls); state.end();
    try std.testing.expect(state.move(false)); try std.testing.expectEqualStrings("child", state.current().?.target);
    try std.testing.expect(try controls.toggle(a));
    state.begin(a); state.section = 9; try state.block(owner, path, &controls); state.end();
    try std.testing.expectEqual(@as(usize, 1), state.items.items.len);
    try std.testing.expect(state.focused == null);
}

test "TUI body links01 literal targets fragments media and borrowed bytes remain distinct" {
    const a = std.testing.allocator;
    var state: State = .{}; defer state.deinit();
    state.begin(a);
    {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const scratch = arena.allocator();
        const spans = [_]model.Span{
            .{ .kind = .link, .text = "legacy", .target = try scratch.dupe(u8, "word#literal") },
            .{ .kind = .link, .text = "explicit", .target = try scratch.dupe(u8, "word"), .target_fragment = try scratch.dupe(u8, "anchor"), .language = "it" },
            .{ .kind = .external_link, .text = "external", .target = "https://example.invalid/" },
            .{ .kind = .link, .text = "media", .target = "File:Voice.ogg" },
        };
        try state.spans(&spans, .{ .section = 0, .block = 0 }, .block_spans);
    }
    state.end();
    try std.testing.expectEqualStrings("word#literal", state.items.items[0].target);
    try std.testing.expect(state.items.items[0].fragment == null);
    try std.testing.expectEqualStrings("word", state.items.items[1].target);
    try std.testing.expectEqualStrings("anchor", state.items.items[1].fragment.?);
    try std.testing.expectEqual(Action.external, state.items.items[2].action);
    try std.testing.expectEqual(Action.media, state.items.items[3].action);
    state.remaining = 0;
    try state.spans(&.{.{ .kind = .link, .text = "not partial", .target = "x" }}, .{ .section = 0, .block = 0 }, .block_spans);
    try std.testing.expect(state.unavailable and state.items.items.len == 0 and state.focused == null);
}


test "table caption visibility shares row link media and nested action ownership" {
    const a = std.testing.allocator;
    const caption = [_]model.Span{.{ .kind = .link, .text = "caption", .target = "caption" },
        .{ .kind = .link, .text = "caption media", .target = "File:Caption.ogg" }};
    const nested: model.Table = .{ .caption = &.{.{ .kind = .link, .text = "nested caption", .target = "nested" }},
        .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .kind = .link, .text = "nested media", .target = "File:Nested.ogg" }} }} }} };
    const owner: model.Block = .{ .kind = .table, .table = .{
        .caption_disclosure = .{ .initially_collapsed = true, .expand_label = "Tèmprakin", .collapse_label = "Gulung" },
        .caption = &caption, .rows = &.{.{ .cells = &.{
            .{ .header = true, .spans = &.{.{ .kind = .link, .text = "header action", .target = "header" }} },
            .{ .spans = &.{.{ .image = .{ .file = "Row.png", .width_px = 20 } },
                .{ .kind = .external_link, .text = "external row", .target = "https://example.invalid/row" }}, .nested_table = nested },
        } }} } };
    const entry: model.Entry = .{ .title = "fixture", .kind = .citations, .sections = &.{.{ .title = "S", .level = 2, .blocks = &.{owner} }},
        .media = &.{.{ .file = "Caption.ogg", .kind = .audio, .caption = "" },
            .{ .file = "Row.png", .kind = .image, .caption = "" }, .{ .file = "Nested.ogg", .kind = .audio, .caption = "" }} };
    const path: disclosure.Path = .{ .section = 0, .block = 0 };
    var controls: disclosure.State = .{}; defer controls.deinit(a);
    try controls.observe(a, .{ .path = path, .initially_collapsed = true, .offset = 0 });
    try std.testing.expect(controls.move(true));
    var state: State = .{}; defer state.deinit();
    var caption_id: ?Identity = null;
    for ([_]bool{true, false, true}) |closed| {
        state.begin(a); try state.block(owner, path, &controls); state.end();
        try std.testing.expectEqual(@as(usize, if (closed) 2 else 6), state.items.items.len);
        if (caption_id) |id| try std.testing.expect(Identity.equal(id, state.items.items[0].id))
        else caption_id = state.items.items[0].id;
        const visible = try visibleMedia(a, entry, &controls); defer a.free(visible);
        try std.testing.expectEqualSlices(bool, &.{true, !closed, !closed}, visible);
        if (!closed) { try std.testing.expect(state.move(false)); try std.testing.expectEqualStrings("File:Nested.ogg", state.current().?.target); }
        if (closed) try std.testing.expect(state.focused == null);
        try std.testing.expect(try controls.toggle(a));
    }
    // A second typed owner with shared source slices remains independently open.
    var second = owner; second.table.?.caption_disclosure.?.initially_collapsed = false;
    var independent: disclosure.State = .{}; defer independent.deinit(a);
    state.begin(a); try state.block(second, .{ .section = 0, .block = 1 }, &independent); state.end();
    try std.testing.expectEqual(@as(usize, 6), state.items.items.len);
}


test "caption media visibility retains maintained VT owner boundaries and refuses malformed owners" {
    const owner = "wikidict-media-file-566f6963652e6f6767";
    var span: model.Span = .{ .kind = .link, .text = "voice", .target = "File:Voice.ogg",
        .classes = "wikidict-media " ++ owner ++ "\x0b" };
    try std.testing.expect(spanOwnsMedia(span, "Voice.ogg"));
    span.classes = "wikidict-media\x0bIPA\x0b" ++ owner;
    try std.testing.expect(spanOwnsMedia(span, "Voice.ogg"));
    for ([_][]const u8{
        "wikidict-media " ++ owner ++ "\x0b" ++ owner,
        "wikidict-media wikidict-media-file-566f6963652e6f676",
        "wikidict-media wikidict-media-file-566f6963652e6f676z",
        owner,
    }) |classes| { span.classes = classes; try std.testing.expect(!spanOwnsMedia(span, "Voice.ogg")); }
    span.classes = "wikidict-media " ++ owner;
    try std.testing.expect(!spanOwnsMedia(span, "Other.ogg"));
}


test "reference media follows complete renderer while section rows stay collapsed" {
    const a = std.testing.allocator;
    const sound: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "voice", .target = "File:Voice.ogg" }} };
    const owner: model.Block = .{ .kind = .container, .container = .{
        .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "caption" }} }, sound},
        .disclosure = .{ .content_index = 1, .initially_collapsed = true, .expand_label = "show", .collapse_label = "hide" },
    } };
    var entry: model.Entry = .{ .title = "reference", .kind = .citations,
        .sections = &.{.{ .title = "S", .level = 2, .blocks = &.{owner} }},
        .media = &.{.{ .file = "Voice.ogg", .kind = .audio, .caption = "" }} };
    var controls: disclosure.State = .{}; defer controls.deinit(a);
    const hidden = try visibleMedia(a, entry, &controls); defer a.free(hidden);
    try std.testing.expect(!hidden[0]);
    entry.references = &.{.{ .number = 1, .group_number = 1, .blocks = &.{owner} }};
    const visible = try visibleMedia(a, entry, &controls); defer a.free(visible);
    try std.testing.expect(visible[0]);
}
