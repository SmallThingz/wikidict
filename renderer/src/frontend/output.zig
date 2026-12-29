const std = @import("std");
const model = @import("model.zig");
const args = @import("args.zig");
const store = @import("store.zig");
const terminal = @import("terminal.zig");
pub const Match = struct { title: []const u8 };
pub const Response = struct {
    schema: []const u8 = "dict.results.v1",
    operation: args.Command,
    query: []const u8,
    kind: store.Kind,
    language: ?[]const u8,
    match_mode: []const u8 = "exact-utf8-prefix",
    record_count: usize,
    total_matches: usize,
    offset: usize = 0,
    has_more: bool = false,
    matches: []const Match = &.{},
    entries: []const model.Entry = &.{},
};

pub const terminalText = terminal.writeSafeText;

// Display metadata stays outside lexical spans and serialized DPR2 text.
const PoemInfo = struct {
    marked: bool = false,
    depth: u8 = 0,
    rtl: bool = false,
    invalid_depth: bool = false,
    invalid_direction: bool = false,

    fn parse(classes: []const u8) PoemInfo {
        var result: PoemInfo = .{};
        var depth_seen = false;
        var direction_seen = false;
        var tokens = std.mem.tokenizeAny(u8, classes, " \t\r\n\x0b\x0c");
        while (tokens.next()) |token| {
            if (std.mem.eql(u8, token, "wikidict-poem")) result.marked = true;
            if (std.mem.startsWith(u8, token, "wikidict-poem-indent")) {
                const digits = if (std.mem.startsWith(u8, token, "wikidict-poem-indent-")) token["wikidict-poem-indent-".len..] else "";
                const depth = if (digits.len > 0 and digits.len <= 2 and digits[0] != '0') std.fmt.parseInt(u8, digits, 10) catch 0 else 0;
                var decimal = true;
                for (digits) |digit| if (digit < '0' or digit > '9') {
                    decimal = false;
                };
                if (depth_seen or !decimal or depth == 0 or depth > 32) result.invalid_depth = true;
                depth_seen = true;
                result.depth = depth;
            }
            if (std.mem.startsWith(u8, token, "wikidict-poem-dir")) {
                if (direction_seen) result.invalid_direction = true;
                direction_seen = true;
                if (std.mem.eql(u8, token, "wikidict-poem-dir-rtl")) result.rtl = true else if (!std.mem.eql(u8, token, "wikidict-poem-dir-ltr")) result.invalid_direction = true;
            }
        }
        if (!result.marked) return .{};
        if (result.invalid_depth) result.depth = 0;
        if (result.invalid_direction) result.rtl = false;
        return result;
    }
    fn merge(self: *PoemInfo, other: PoemInfo) void {
        self.invalid_depth = self.invalid_depth or other.invalid_depth or self.depth != other.depth or self.marked != other.marked;
        self.invalid_direction = self.invalid_direction or other.invalid_direction or self.rtl != other.rtl or self.marked != other.marked;
        self.marked = self.marked or other.marked;
        if (self.invalid_depth) self.depth = 0;
        if (self.invalid_direction) self.rtl = false;
    }
};

/// Offsets refer to the formatted buffer, never to padded replacements of link text.
pub const BodyLinkState = @import("body_links.zig").State;

pub const PoemProjection = struct {
    // Borrowed semantic collector; no body bytes or geometry are changed.
    body_links: ?*BodyLinkState = null,
    // Set only by the interactive TUI; null keeps existing CLI/export projection.
    disclosures: ?*DisclosureState = null,
    // Borrowed state survives scratch projections; never allocate it from their arena.
    disclosure_allocator: ?std.mem.Allocator = null,
    viewport_columns: ?usize = null,
    dark_theme: ?bool = null,
    remaining_container_cells: usize = 4 * 1024 * 1024,
    float_flow: ?*FloatProjection = null,
    // Borrowed report-only sink for staged text. It grants no active float
    // layout and uses the enclosing output frame's current source offset.
    geometry_report: ?*FloatProjection = null,
    frame: *std.Io.Writer.Allocating,
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(terminal.PoemLine),
    // Optional TUI body width; absent for the existing unbounded CLI.
    table_columns: ?usize = null,
    list_marker: ?struct { end: usize, cells: usize } = null,
    scanned: usize = 0,
    line_start: usize = 0,
    fn record(self: *PoemProjection, info: PoemInfo) !void {
        const text = self.frame.written();
        for (text[self.scanned..], self.scanned..) |byte, offset| if (byte == '\n') {
            self.line_start = offset + 1;
        };
        self.scanned = text.len;
        if (!info.marked) {
            if (self.list_marker) |marker| {
                const first = self.line_start < marker.end;
                try self.lines.append(self.allocator, .{
                    .offset = self.line_start,
                    .lead_bytes = if (first) marker.end - self.line_start else 0,
                    .lead_cells = if (first) marker.cells else 0,
                    .left = if (first) 0 else marker.cells,
                    .continuation_left = marker.cells,
                    .wrap_prose = true,
                });
            }
            return;
        }
        const prefix = terminal.cellWidth(text[self.line_start..]);
        const line: terminal.PoemLine = .{
            .offset = self.line_start,
            .lead_bytes = text.len - self.line_start,
            .lead_cells = prefix,
            .left = if (info.rtl) 0 else info.depth,
            .continuation_left = prefix + (if (info.rtl) @as(usize, 0) else info.depth),
            .right = if (info.rtl) info.depth else 0,
        };
        if (self.lines.items.len > 0 and self.lines.items[self.lines.items.len - 1].offset == line.offset) {
            const previous = &self.lines.items[self.lines.items.len - 1];
            if (previous.left != line.left or previous.right != line.right) {
                previous.left = 0;
                previous.right = 0;
                previous.continuation_left = prefix;
            }
        } else try self.lines.append(self.allocator, line);
    }
};

const RubyTypes = @import("blob_encoder").presentation_types;
fn hasRecursiveSpans(values: []const model.Span) bool {
    for (values) |span| if (span.ruby != null or span.inline_padding_group != null or span.inline_action_group != null or RubyTypes.spanHasInlineBoxGroup(span) or RubyTypes.spanHasClippedAbsolute(span)) return true;
    return false;
}
// A transient semantic leaf view for Ruby, padding, inline boxes and action groups.
// Padding and empty decorative overlays contribute no text. Overlay bodies retain
// their logical text, with positioned geometry explicitly unavailable in a terminal.
// Preserve the whole-array line grouping and state machine across child boundaries.
const RubyFallbackView = struct {
    allocator: std.mem.Allocator,
    values: []const model.Span,
    owned: bool = false,
    fn init(a: std.mem.Allocator, values: []const model.Span) !RubyFallbackView {
        if (!hasRecursiveSpans(values)) return .{ .allocator = a, .values = values };
        const Collect = struct {
            a: std.mem.Allocator,
            spans: std.ArrayList(model.Span) = .empty,
            fn emit(self: *@This(), span: model.Span) !void { try self.spans.append(self.a, span); }
        };
        var collect: Collect = .{ .a = a };
        errdefer collect.spans.deinit(a);
        // Show the authored RGB in its own fill using normal terminal contrast
        // selection. Copy and semantic text retain the original empty body.
        var display: ?[]model.Span = null;
        defer if (display) |items| a.free(items);
        for (values, 0..) |span, i| if (span.clipped_absolute) |box| {
            if (box.swatch) |paint| {
                try RubyTypes.validateClippedAbsoluteInlineTree(span, 0, 0);
                if (display == null) display = try a.dupe(model.Span, values);
                display.?[i] = .{ .text = paint.fill, .background = paint.fill };
            }
        };
        const visible: []const model.Span = if (display) |items| items else values;
        try RubyTypes.visitRubyVisualFallback(visible, &collect, Collect.emit);
        return .{ .allocator = a, .values = try collect.spans.toOwnedSlice(a), .owned = true };
    }
    fn deinit(self: *RubyFallbackView) void {
        if (self.owned) self.allocator.free(self.values);
        self.* = undefined;
    }
};
const RubyOwnerNotices = struct {
    inline_style: bool = false,
    css_font: bool = false,
    inline_padding: bool = false,
    inline_action: bool = false,
    inline_box: bool = false,
    ruby_annotation_margins: bool = false,
    fn merge(self: *@This(), other: @This()) void {
        self.inline_style = self.inline_style or other.inline_style;
        self.css_font = self.css_font or other.css_font;
        self.inline_padding = self.inline_padding or other.inline_padding;
        self.inline_action = self.inline_action or other.inline_action;
        self.inline_box = self.inline_box or other.inline_box;
        self.ruby_annotation_margins = self.ruby_annotation_margins or other.ruby_annotation_margins;
    }
};
fn rubyOwnerNotices(values: []const model.Span, depth: usize) error{InvalidPresentation}!RubyOwnerNotices {
    var result: RubyOwnerNotices = .{};
    for (values) |span| {
        if (span.inline_action_group) |group| {
            if (depth >= RubyTypes.max_content_depth or !RubyTypes.validInlineActionGroupOwner(span) or
                !RubyTypes.validInlineActionGroup(group.*)) return error.InvalidPresentation;
            result.inline_action = true;
            result.inline_style = result.inline_style or span.inline_style != null;
            result.css_font = result.css_font or span.font_scale_basis == .css_px;
            result.merge(try rubyOwnerNotices(group.spans, depth + 1));
        }
        if (span.inline_box_group) |group| {
            if (depth >= RubyTypes.max_content_depth or !RubyTypes.validInlineBoxGroupOwner(span)) return error.InvalidPresentation;
            // The shared fallback visitor has already validated the full tree.
            result.inline_box = true;
            result.inline_style = result.inline_style or span.inline_style != null;
            result.css_font = result.css_font or span.font_scale_basis == .css_px;
            result.merge(try rubyOwnerNotices(group.spans, depth + 1));
            for (group.overlays) |overlay| if (overlay.content) |content| {
                if (depth + 1 >= RubyTypes.max_content_depth) return error.InvalidPresentation;
                result.inline_style = result.inline_style or content.line_height != null;
                result.css_font = result.css_font or content.owner_font.font_scale_basis == .css_px;
                result.merge(try rubyOwnerNotices(content.spans, depth + 2));
            };
        }
        if (span.inline_padding_group) |group| {
            if (depth >= RubyTypes.max_content_depth or !RubyTypes.validInlinePaddingGroupOwner(span) or
                !RubyTypes.validInlinePaddingGroup(group.*)) return error.InvalidPresentation;
            result.inline_padding = true;
            result.inline_style = result.inline_style or span.inline_style != null;
            result.css_font = result.css_font or span.font_scale_basis == .css_px;
            result.merge(try rubyOwnerNotices(group.spans, depth + 1));
        }
        if (span.ruby) |ruby| {
            if (depth >= RubyTypes.max_ruby_depth) return error.InvalidPresentation;
            // Empty semantic text cannot establish whether authored RT margins
            // have native geometry. Still suppress the legacy typography notices
            // for entirely empty Ruby, retaining only this new geometry debt.
            const present = try spansPresent(&.{span});
            var subtree: RubyOwnerNotices = .{};
            subtree.inline_style = subtree.inline_style or span.inline_style != null;
            subtree.css_font = subtree.css_font or span.font_scale_basis == .css_px;
            for (ruby.segments) |segment| {
                subtree.merge(try rubyOwnerNotices(segment.gap_before, depth + 1));
                for (segment.bases) |base| {
                    subtree.inline_style = subtree.inline_style or base.owner.inline_style != null;
                    subtree.css_font = subtree.css_font or base.owner.font.font_scale_basis == .css_px;
                    subtree.merge(try rubyOwnerNotices(base.gap_before, depth + 1));
                    subtree.merge(try rubyOwnerNotices(base.spans, depth + 1));
                }
                for (segment.annotations) |annotation| {
                    if (annotation.margins) |margins| {
                        subtree.ruby_annotation_margins = subtree.ruby_annotation_margins or
                            margins.top.value != 0 or margins.bottom.value != 0;
                    }
                    subtree.inline_style = subtree.inline_style or annotation.owner.inline_style != null;
                    subtree.css_font = subtree.css_font or annotation.owner.font.font_scale_basis == .css_px;
                    subtree.merge(try rubyOwnerNotices(annotation.gap_before, depth + 1));
                    subtree.merge(try rubyOwnerNotices(annotation.fallback_before, depth + 1));
                    subtree.merge(try rubyOwnerNotices(annotation.spans, depth + 1));
                    subtree.merge(try rubyOwnerNotices(annotation.fallback_after, depth + 1));
                }
            }
            if (present) result.merge(subtree) else
                result.ruby_annotation_margins = result.ruby_annotation_margins or subtree.ruby_annotation_margins;
        }
    }
    return result;
}
// Study clues previously wrote exactly text then trail, without style or image
// labels. Keep that policy, expanding recursive semantic children through the shared walk.
pub fn spansPlainText(w: *std.Io.Writer, values: []const model.Span) !void {
    const Emit = struct {
        writer: *std.Io.Writer,
        fn span(self: *@This(), value: model.Span) !void {
            try terminalText(self.writer, value.text);
            try terminalText(self.writer, value.trail);
        }
    };
    var emit: Emit = .{ .writer = w };
    if (hasRecursiveSpans(values)) return RubyTypes.visitRubyVisualFallback(values, &emit, Emit.span);
    for (values) |span| try emit.span(span);
}
// Metadata/accessible descriptions retain logical text even when visual paint is clipped.
fn spansSemanticPlainText(w: *std.Io.Writer, values: []const model.Span) !void {
    const Emit = struct { writer: *std.Io.Writer,
        fn span(self: *@This(), value: model.Span) !void {
            try terminalText(self.writer, value.text); try terminalText(self.writer, value.trail);
        }
    };
    var emit: Emit = .{ .writer = w };
    return RubyTypes.visitRubyFallback(values, &emit, Emit.span);
}
fn spansPresent(values: []const model.Span) error{InvalidPresentation}!bool {
    return spansPresentIn(values, true);
}
fn spansPresentIn(values: []const model.Span, comptime visual: bool) error{InvalidPresentation}!bool {
    const Present = struct {
        value: bool = false,
        fn span(self: *@This(), value: model.Span) error{InvalidPresentation}!void {
            self.value = self.value or value.image != null or value.inputbox_create != null or value.kind == .line_break or
                value.text.len != 0 or value.trail.len != 0;
        }
    };
    var present: Present = .{};
    if (hasRecursiveSpans(values)) {
        if (visual) {
            RubyTypes.visitRubyVisualFallback(values, &present, Present.span) catch return error.InvalidPresentation;
        } else RubyTypes.visitRubyFallback(values, &present, Present.span) catch return error.InvalidPresentation;
    } else for (values) |span| try present.span(span);
    return present.value;
}

// The heading companion still compares its exact trimmed fallback byte stream.
// Two allocation-free passes handle NBSP split across rich child boundaries.
fn rubyHeadingMatches(title: []const u8, values: []const model.Span) bool {
    const Bounds = struct {
        offset: usize = 0,
        begin: ?usize = null,
        end: usize = 0,
        pending_c2: bool = false,
        fn nonedge(self: *@This(), start: usize) void {
            if (self.begin == null) self.begin = start;
            self.end = start + 1;
        }
        fn byte(self: *@This(), value: u8) !void {
            if (self.pending_c2) {
                self.pending_c2 = false;
                if (value == 0xa0) { self.offset += 1; return; }
                self.nonedge(self.offset - 1);
            }
            const start = self.offset;
            self.offset += 1;
            if (value == 0xc2) self.pending_c2 = true
            else if (value != ' ' and value != '\t' and value != '\r' and value != '\n') self.nonedge(start);
        }
        fn span(self: *@This(), value: model.Span) !void {
            if (value.kind == .line_break and value.trail.len != 0) return error.InvalidPresentation;
            const text = if (value.kind == .line_break) "\n" else value.text;
            for (text) |value_byte| try self.byte(value_byte);
            for (value.trail) |value_byte| try self.byte(value_byte);
        }
    };
    var bounds: Bounds = .{};
    RubyTypes.visitRubyFallback(values, &bounds, Bounds.span) catch return false;
    if (bounds.pending_c2) bounds.nonedge(bounds.offset - 1);
    const begin = bounds.begin orelse return false;
    if (bounds.end - begin != title.len) return false;
    const Equal = struct {
        title: []const u8,
        begin: usize,
        offset: usize = 0,
        same: bool = true,
        fn byte(self: *@This(), value: u8) void {
            if (self.offset >= self.begin and self.offset - self.begin < self.title.len)
                self.same = self.same and self.title[self.offset - self.begin] == value;
            self.offset += 1;
        }
        fn span(self: *@This(), value: model.Span) !void {
            const text = if (value.kind == .line_break) "\n" else value.text;
            for (text) |value_byte| self.byte(value_byte);
            for (value.trail) |value_byte| self.byte(value_byte);
        }
    };
    var equal: Equal = .{ .title = title, .begin = begin };
    RubyTypes.visitRubyFallback(values, &equal, Equal.span) catch return false;
    return equal.same;
}

// Metadata/action observers see the actual semantic owner and every stored
// child, including hidden readings/rp. Generated fallback punctuation lends no
// action, tooltip or stylesheet authority to these visitors.
fn visitRubySpanLists(values: []const model.Span, visitor: anytype,
    content_depth: usize, ruby_depth: usize, remaining: *usize,
    comptime part: enum { ordinary, gap, body }) anyerror!bool
{
    if (values.len > remaining.*) return error.InvalidPresentation;
    remaining.* -= values.len;
    if (comptime part == .gap) {
        if (!RubyTypes.validRubyGap(values)) return error.InvalidPresentation;
    } else if (comptime part == .body) {
        for (values) |span| if (!RubyTypes.validRubyBodyChild(span)) return error.InvalidPresentation;
    }
    if (try visitor.spans(values)) return true;
    for (values) |span| {
        if (span.clipped_absolute) |group| {
            if (part == .gap or content_depth >= RubyTypes.max_content_depth) return error.InvalidPresentation;
            try RubyTypes.validateClippedAbsoluteInlineTree(span, content_depth, ruby_depth);
            if (try visitRubySpanLists(group.children, visitor, content_depth + 1, ruby_depth, remaining, .body)) return true;
        }
        if (span.inline_action_group) |group| {
            if (content_depth >= RubyTypes.max_content_depth or !RubyTypes.validInlineActionGroupOwner(span) or
                !RubyTypes.validInlineActionGroup(group.*)) return error.InvalidPresentation;
            try RubyTypes.validateInlineActionGroupTree(span, content_depth, ruby_depth);
            // Visit the stored action owner once, then charge its semantic
            // children against the same entry budget without consuming Ruby depth.
            if (try visitRubySpanLists(group.spans, visitor, content_depth + 1, ruby_depth, remaining, .body)) return true;
        }
        if (span.inline_box_group) |group| {
            if (part == .gap or content_depth >= RubyTypes.max_content_depth or
                !RubyTypes.validInlineBoxGroupOwner(span)) return error.InvalidPresentation;
            try RubyTypes.validateInlineBoxGroupTree(span, content_depth, ruby_depth);
            if (group.overlays.len > remaining.*) return error.InvalidPresentation;
            remaining.* -= group.overlays.len;
            // Preserve the legacy array callback when there is no body. Content
            // overlays visit their original insertion boundary, exactly once.
            if (!RubyTypes.inlineBoxHasOverlayContent(group.*)) {
                if (try visitRubySpanLists(group.spans, visitor, content_depth + 1, ruby_depth, remaining, .ordinary)) return true;
            } else {
                var at: usize = 0;
                for (group.overlays) |overlay| if (overlay.content) |content| {
                    const boundary: usize = content.before_child;
                    if (boundary > at and try visitRubySpanLists(group.spans[at..boundary], visitor,
                        content_depth + 1, ruby_depth, remaining, .ordinary)) return true;
                    if (content_depth + 1 >= RubyTypes.max_content_depth) return error.InvalidPresentation;
                    if (try visitRubySpanLists(content.spans, visitor, content_depth + 2, ruby_depth, remaining, .ordinary)) return true;
                    at = boundary;
                };
                if (at < group.spans.len and try visitRubySpanLists(group.spans[at..], visitor,
                    content_depth + 1, ruby_depth, remaining, .ordinary)) return true;
            }
        }
        if (span.inline_padding_group) |group| {
            if (content_depth >= RubyTypes.max_content_depth or !RubyTypes.validInlinePaddingGroupOwner(span) or
                !RubyTypes.validInlinePaddingGroup(group.*)) return error.InvalidPresentation;
            try RubyTypes.validateInlinePaddingGroupTree(span, content_depth, ruby_depth);
            // The owner was charged in values. Charge its child array once in
            // the recursive call; group nesting does not consume Ruby depth.
            if (try visitRubySpanLists(group.spans, visitor, content_depth + 1, ruby_depth, remaining, .body)) return true;
        }
        if (span.ruby) |ruby| {
            if (content_depth >= RubyTypes.max_content_depth or ruby_depth >= RubyTypes.max_ruby_depth or
                !RubyTypes.validRubyOwner(span)) return error.InvalidPresentation;
            if (ruby.segments.len > remaining.*) return error.InvalidPresentation;
            remaining.* -= ruby.segments.len;
            for (ruby.segments) |segment| {
                if (segment.bases.len > remaining.*) return error.InvalidPresentation;
                remaining.* -= segment.bases.len;
                if (segment.annotations.len > remaining.*) return error.InvalidPresentation;
                remaining.* -= segment.annotations.len;
                for (segment.bases) |base| {
                    if (remaining.* == 0 or !RubyTypes.validRubyOwnerContext(base.owner)) return error.InvalidPresentation;
                    remaining.* -= 1;
                }
                for (segment.annotations) |annotation| {
                    if (remaining.* == 0 or !RubyTypes.validRubyOwnerContext(annotation.owner)) return error.InvalidPresentation;
                    remaining.* -= 1;
                }
            }
            if (!RubyTypes.validRuby(ruby.*)) return error.InvalidPresentation;
            for (ruby.segments) |segment| {
                if (try visitRubySpanLists(segment.gap_before, visitor, content_depth + 1, ruby_depth + 1, remaining, .gap)) return true;
                for (segment.bases) |base| {
                    if (try visitRubySpanLists(base.gap_before, visitor, content_depth + 1, ruby_depth + 1, remaining, .gap) or
                        try visitRubySpanLists(base.spans, visitor, content_depth + 1, ruby_depth + 1, remaining, .body)) return true;
                }
                for (segment.annotations) |annotation| {
                    if (try visitRubySpanLists(annotation.gap_before, visitor, content_depth + 1, ruby_depth + 1, remaining, .gap) or
                        try visitRubySpanLists(annotation.fallback_before, visitor, content_depth + 1, ruby_depth + 1, remaining, .body) or
                        try visitRubySpanLists(annotation.spans, visitor, content_depth + 1, ruby_depth + 1, remaining, .body) or
                        try visitRubySpanLists(annotation.fallback_after, visitor, content_depth + 1, ruby_depth + 1, remaining, .body)) return true;
                }
            }
        }
    }
    return false;
}

fn visitSpanListsAt(values: []const model.Span, visitor: anytype, content_depth: usize) anyerror!bool {
    const Visitor = switch (@typeInfo(@TypeOf(visitor))) { .pointer => |info| info.child, else => @TypeOf(visitor) };
    if (comptime @hasDecl(Visitor, "spansAt")) return visitor.spansAt(values, content_depth);
    return visitor.spans(values);
}
fn RubySpanObserver(comptime Visitor: type) type {
    return struct {
        inner: Visitor,
        remaining: usize = 1 << 20,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            return self.spansAt(values, 0);
        }
        fn spansAt(self: *@This(), values: []const model.Span, content_depth: usize) !bool {
            return visitRubySpanLists(values, self.inner, content_depth, 0, &self.remaining, .ordinary);
        }
    };
}

const SpanPiece = struct { span: model.Span, bytes: []const u8, ends_line: bool, initial: bool, info: PoemInfo };
const SpanCursor = struct {
    spans: []const model.Span,
    index: usize = 0,
    phase: u2 = 0,
    offset: usize = 0,
    raw_continuation: bool = false,
    info: PoemInfo = .{},
    fn next(self: *SpanCursor) ?SpanPiece {
        while (self.index < self.spans.len) {
            if (self.phase == 2) {
                self.index += 1;
                self.phase = 0;
                self.offset = 0;
                self.raw_continuation = false;
                continue;
            }
            const span = self.spans[self.index];
            if (self.phase == 0 and self.offset == 0 and !self.raw_continuation) self.info = PoemInfo.parse(span.classes);
            if (self.phase == 0) if (span.inputbox_create) |form| {
                self.phase = 1;
                return .{ .span = span, .bytes = form.button_label, .ends_line = false, .initial = true, .info = self.info };
            };
            if (self.phase == 0 and span.image != null and span.text.len == 0) {
                self.phase = 1;
                return .{ .span = span, .bytes = "[image]", .ends_line = false, .initial = true, .info = self.info };
            }
            if (self.phase == 0 and span.kind == .line_break) {
                self.phase = 1;
                self.raw_continuation = true;
                return .{ .span = span, .bytes = "", .ends_line = true, .initial = false, .info = self.info };
            }
            const text = if (self.phase == 0) span.text else span.trail;
            if (self.offset < text.len or (self.phase == 0 and text.len == 0)) {
                const start = self.offset;
                const end = if (std.mem.indexOfScalar(u8, text[start..], '\n')) |lf| start + lf else text.len;
                const newline = end < text.len;
                var info = self.info;
                if (self.raw_continuation) info.depth = 0;
                const piece: SpanPiece = .{ .span = span, .bytes = text[start..end], .ends_line = newline, .initial = self.phase == 0 and start == 0, .info = info };
                self.offset = if (newline) end + 1 else end;
                if (newline) self.raw_continuation = true;
                if (!newline) {
                    self.phase += 1;
                    self.offset = 0;
                }
                return piece;
            }
            self.phase += 1;
            self.offset = 0;
            if (self.phase == 2) {
                self.index += 1;
                self.phase = 0;
                self.raw_continuation = false;
            }
        }
        return null;
    }
};

// Human ordinary-block display only. Stored spans and JSON retain source bytes.
// A single state crosses style, link-label and trail boundaries; code/Poem are
// explicit literal boundaries, and existing line breaks reset the state.
const OrdinaryDisplayWhitespace = struct {
    space: bool = false,
    fn write(self: *OrdinaryDisplayWhitespace, w: *std.Io.Writer, bytes: []const u8, preserve: bool) !void {
        if (preserve) {
            self.space = false;
            return terminalText(w, bytes);
        }
        var at: usize = 0;
        while (at < bytes.len) {
            if (bytes[at] == ' ' or bytes[at] == '\t') {
                if (!self.space) try w.writeByte(' ');
                self.space = true;
                at += 1;
            } else {
                const start = at;
                while (at < bytes.len and bytes[at] != ' ' and bytes[at] != '\t') : (at += 1) {}
                try terminalText(w, bytes[start..at]);
                self.space = false;
            }
        }
    }
};

// Human text uses one marker per visible script run. Style/link segmentation
// and a link trail do not start a new run; each physical line is independent.
// Existing initial-piece marker eligibility is preserved on raw LF/trail pieces.
// Reference superscripts already carry their own bracket label and stay exempt.
const ScriptDisplayRuns = struct {
    superscript: bool = false,
    subscript: bool = false,
    fn prefix(self: *ScriptDisplayRuns, w: *std.Io.Writer, span: model.Span, initial: bool) !void {
        const superscript = span.superscript and span.role != .reference;
        if (initial and superscript and !self.superscript) try w.writeByte('^');
        if (initial and span.subscript and !self.subscript) try w.writeByte('_');
        self.superscript = superscript;
        self.subscript = span.subscript;
    }
};

fn canonicalRgb(value: ?[]const u8) ?[3]u8 {
    const text = value orelse return null;
    if (text.len != 7 or text[0] != '#') return null;
    for (text[1..]) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return null;
    }
    return .{
        std.fmt.parseInt(u8, text[1..3], 16) catch return null,
        std.fmt.parseInt(u8, text[3..5], 16) catch return null,
        std.fmt.parseInt(u8, text[5..7], 16) catch return null,
    };
}

// Choose the greater black/white contrast ratio in linear sRGB. Only an
// authored canonical background opts into this display fallback.
fn contrastForeground(background: [3]u8) [3]u8 {
    const weights = [_]f64{ 0.2126, 0.7152, 0.0722 };
    var luminance: f64 = 0;
    for (background, weights) |channel, weight| {
        const srgb = @as(f64, @floatFromInt(channel)) / 255.0;
        const linear = if (srgb <= 0.04045) srgb / 12.92 else std.math.pow(f64, (srgb + 0.055) / 1.055, 2.4);
        luminance += weight * linear;
    }
    const black = (luminance + 0.05) / 0.05;
    const white = 1.05 / (luminance + 0.05);
    return if (black >= white) .{ 0, 0, 0 } else .{ 255, 255, 255 };
}

const SpanContainerPaint = struct { foreground: ?[3]u8 = null, background: ?[3]u8 = null, geometry_report: ?*FloatProjection = null };
fn spanPaintWithReport(value: ?SpanContainerPaint, report: ?*FloatProjection) SpanContainerPaint {
    var result = value orelse SpanContainerPaint{};
    result.geometry_report = report orelse result.geometry_report;
    return result;
}
const CssPixelFontVisitor = struct {
    fn spans(_: *@This(), values: []const model.Span) !bool {
        for (values) |span| if (span.font_scale_basis == .css_px) return true;
        return false;
    }
};

fn spanPieceText(w: *std.Io.Writer, piece: SpanPiece, color: bool, whitespace: ?*OrdinaryDisplayWhitespace, scripts: *ScriptDisplayRuns, cell_background: ?[3]u8, inherited_header: bool, container_paint: ?SpanContainerPaint, dark_theme: ?bool) !void {
    const span = piece.span;
    if (span.image) |image| if (image.static_poster != null and !@import("blob_encoder").presentation_types.validInlineImage(image)) return error.InvalidPresentation;
    if (piece.bytes.len == 0) return;
    const image_paint = span.image != null and span.link_paint != null;
    const dark_ink = if (span.inline_style) |style| style.dark_foreground else null;
    const text_ink = if (dark_ink) |night| (if (dark_theme) |dark| (if (dark) night else span.foreground) else null) else span.foreground;
    const explicit_foreground = canonicalRgb(if (image_paint) null else if (span.link_paint) |paint| paint.normal.foreground else text_ink);
    const foreground = explicit_foreground orelse if (container_paint) |paint| paint.foreground else null;
    const painted_background = canonicalRgb(span.background) orelse if (container_paint) |paint| paint.background else null;
    const authored_background = painted_background orelse cell_background;
    const contrast_link = !image_paint and foreground == null and authored_background != null and
        (span.kind == .link or span.kind == .external_link);
    if (color and (span.bold or inherited_header)) try w.writeAll("\x1b[1m");
    if (color and span.italic) try w.writeAll("\x1b[3m");
    if (color and !image_paint and ((if (span.link_paint) |paint| paint.normal.underline else span.underline) or contrast_link)) try w.writeAll("\x1b[4m");
    if (color and span.strike) try w.writeAll("\x1b[9m");
    const numeric_small = span.font_scale_basis != .css_px and (if (span.font_scale) |scale| scale > 0 and scale < 1 else false);
    if (color and (span.small or numeric_small or span.role == .label or span.role == .citation)) try w.writeAll("\x1b[2m");
    if (color) {
        if (painted_background) |rgb|
            try w.print("\x1b[48;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
        if (foreground) |rgb|
            try w.print("\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] })
        else if (authored_background) |background| {
            const ink = contrastForeground(background);
            try w.print("\x1b[38;2;{d};{d};{d}m", .{ ink[0], ink[1], ink[2] });
        } else if (span.kind == .link or span.kind == .external_link)
            try w.writeAll("\x1b[36m");
    }
    try scripts.prefix(w, span, piece.initial);
    if (piece.initial and span.inputbox_create != null) {
        if (!@import("blob_encoder").presentation_types.validSpanInputBoxCreate(span)) return error.InvalidPresentation;
        const form = span.inputbox_create.?;
        try w.writeByte('[');
        if (form.placeholder) |placeholder| try terminalText(w, placeholder);
        try w.writeAll("] [");
        try terminalText(w, form.button_label);
        try w.writeByte(']');
        if (whitespace) |state| state.space = false;
    } else if (piece.initial and span.image != null) {
        try w.writeAll("[image");
        if (span.image.?.alt) |alt| if (alt.len != 0) {
            try w.writeAll(": ");
            try terminalText(w, alt);
        };
        try w.writeByte(']');
        if (span.image.?.static_poster) |poster| {
            // No terminal PNG-poster/badge surface is implemented. Keep the
            // compiled label and original action; never fetch the STL as image.
            try w.writeAll(" [poster layout unavailable: ");
            try terminalText(w, poster.label);
            try w.writeByte(']');
        }
        if (whitespace) |state| state.space = false;
    } else if (whitespace) |state| try state.write(w, piece.bytes, span.code or piece.info.marked or span.background != null) else try terminalText(w, piece.bytes);
    if (color) try w.writeAll("\x1b[0m");
}

pub fn spansText(w: *std.Io.Writer, spans: []const model.Span, color: bool) !void {
    return spansTextProjected(w, spans, color, null);
}
fn spansTextProjected(w: *std.Io.Writer, spans: []const model.Span, color: bool, projection: ?*PoemProjection) !void {
    return spansTextDisplayProjected(w, spans, color, projection, false);
}
fn spansTextDisplayProjected(w: *std.Io.Writer, spans: []const model.Span, color: bool, projection: ?*PoemProjection, ordinary: bool) !void {
    return spansTextDisplayOnBackground(w, spans, color, projection, ordinary, null, false);
}
fn spansTextDisplayOnBackground(w: *std.Io.Writer, spans: []const model.Span, color: bool, projection: ?*PoemProjection, ordinary: bool, cell_background: ?[3]u8, inherited_header: bool) !void {
    return spansTextDisplayWithContinuation(w, spans, color, projection, ordinary, cell_background, inherited_header, null);
}
fn spansTextDisplayWithContinuation(w: *std.Io.Writer, spans: []const model.Span, color: bool, projection: ?*PoemProjection, ordinary: bool, cell_background: ?[3]u8, inherited_header: bool, detail_depth: ?u8) !void {
    return spansTextDisplayWithPaint(w, spans, color, projection, ordinary, cell_background, inherited_header, detail_depth, null);
}
const SpanDisplayState = struct { whitespace: OrdinaryDisplayWhitespace = .{}, scripts: ScriptDisplayRuns = .{}, css_font_reported: bool = false, link_paint_reported: bool = false, image_paint_reported: bool = false, image_layout_reported: bool = false, inline_style_reported: bool = false, inline_padding_reported: bool = false, inline_action_reported: bool = false };
const terminal_action_group_notice = "[grouped link hit regions unavailable; preserving semantic text and targets]\n";
fn spansTextDisplayWithPaint(w: *std.Io.Writer, spans: []const model.Span, color: bool, projection: ?*PoemProjection, ordinary: bool, cell_background: ?[3]u8, inherited_header: bool, detail_depth: ?u8, container_paint: ?SpanContainerPaint) !void {
    var state: SpanDisplayState = .{};
    return spansTextDisplayWithState(w, spans, color, projection, ordinary, cell_background, inherited_header, detail_depth, container_paint, &state);
}
fn spansTextDisplayWithState(w: *std.Io.Writer, spans: []const model.Span, color: bool, projection: ?*PoemProjection, ordinary: bool, cell_background: ?[3]u8, inherited_header: bool, detail_depth: ?u8, container_paint: ?SpanContainerPaint, state: *SpanDisplayState) anyerror!void {
    if (hasRecursiveSpans(spans)) {
        var fallback = try RubyFallbackView.init(if (projection) |parent| parent.allocator else std.heap.page_allocator, spans);
        defer fallback.deinit();
        const notices = try rubyOwnerNotices(spans, 0);
        if (notices.inline_action and !state.inline_action_reported) {
            // Effective leaf targets are a terminal projection, not native
            // shared hit regions, focus ownership or pixel geometry.
            try w.writeAll(terminal_action_group_notice);
            state.inline_action_reported = true;
        }
        if ((notices.inline_padding or notices.inline_box or notices.ruby_annotation_margins) and !state.inline_padding_reported) {
            // The TTY has no CSS inline-fragment geometry. Retain semantic
            // children and effective actions; never replace edges with spaces,
            // underline or ASCII pitch graphics. RT margins likewise add no shim text.
            const projected_report = if (projection) |parent| parent.geometry_report != null or parent.float_flow != null else false;
            if (!projected_report) if (container_paint) |paint| if (paint.geometry_report) |report| try appendProjectionFallback(report);
            try terminalGeometryRefusal(w, projection);
            state.inline_padding_reported = true;
        }
        if (notices.inline_style and !state.inline_style_reported) {
            try w.writeAll("[authored inline typography unavailable; preserving semantic text]\n");
            state.inline_style_reported = true;
        }
        if (notices.css_font and !state.css_font_reported) {
            const projected_report = if (projection) |parent| parent.geometry_report != null or parent.float_flow != null else false;
            if (!projected_report) if (container_paint) |paint| if (paint.geometry_report) |report| try appendProjectionFallback(report);
            try terminalGeometryRefusal(w, projection);
            state.css_font_reported = true;
        }
        return spansTextDisplayWithState(w, fallback.values, color, projection, ordinary, cell_background, inherited_header, detail_depth, container_paint, state);
    }
    // Absolute pixel fonts cannot become terminal row/cell multipliers. Retain
    // complete text/actions and report the unavailable physical typography.
    var has_inline_style = false;
    for (spans) |span| {
        if (!@import("blob_encoder").presentation_types.validSpanInlineStyle(span)) return error.InvalidPresentation;
        has_inline_style = has_inline_style or span.inline_style != null;
    }
    if (has_inline_style and !state.inline_style_reported) {
        try w.writeAll("[authored inline typography unavailable; preserving semantic text]\n");
        state.inline_style_reported = true;
    }
    var has_link_paint = false;
    var has_image_paint = false;
    var has_image_layout = false;
    for (spans) |span| {
        if (!@import("blob_encoder").presentation_types.validSpanLinkPaint(span)) return error.InvalidPresentation;
        has_link_paint = has_link_paint or (span.link_paint != null and span.image == null);
        has_image_paint = has_image_paint or (span.link_paint != null and span.image != null);
        if (span.image) |image| if (image.occurrence_layout != null) {
            if (!@import("blob_encoder").presentation_types.validInlineImage(image)) return error.InvalidPresentation;
            has_image_layout = true;
        };
    }
    if (has_image_layout and !state.image_layout_reported) {
        // Presence includes relative paint order at zero offsets. A terminal
        // cannot represent displacement or padding; keep the original image
        // label and action without adding spaces or moving surrounding text.
        const projected_report = if (projection) |parent| parent.geometry_report != null or parent.float_flow != null else false;
        if (!projected_report) if (container_paint) |paint| if (paint.geometry_report) |report| try appendProjectionFallback(report);
        try terminalGeometryRefusal(w, projection);
        state.image_layout_reported = true;
    }
    if (has_image_paint and !state.image_paint_reported) {
        try w.writeAll("Image focus styling is not shown in this text view.\n");
        state.image_paint_reported = true;
    }
    if (has_link_paint and !state.link_paint_reported) {
        try w.writeAll("[link state paint unavailable; showing normal state]\n");
        state.link_paint_reported = true;
    }
    var has_css_font = false;
    for (spans) |span| {
        if (span.font_scale_basis != .css_px) continue;
        if (!@import("blob_encoder").presentation_types.validSpanFontScale(span.font_scale, span.font_scale_basis)) return error.InvalidPresentation;
        has_css_font = true;
    }
    if (has_css_font and !state.css_font_reported) {
        const projected_report = if (projection) |parent| parent.geometry_report != null or parent.float_flow != null else false;
        if (!projected_report) if (container_paint) |paint| if (paint.geometry_report) |report| try appendProjectionFallback(report);
        try terminalGeometryRefusal(w, projection);
        state.css_font_reported = true;
    }
    var collapse = ordinary;
    if (collapse) for (spans) |span| {
        if (PoemInfo.parse(span.classes).marked) {
            collapse = false;
            break;
        }
    };

    var cursor: SpanCursor = .{ .spans = spans };
    var detail_line = false;
    var pending_breaks: usize = 0;
    while (true) {
        var scan = cursor;
        const first = scan.next() orelse break;
        var info = first.info;
        var count: usize = 1;
        var newline = first.ends_line;
        var content = first.bytes.len != 0;
        while (!newline) {
            const piece = scan.next() orelse break;
            // An ordinary boundary break ends the marked line without changing its layout.
            if (!(piece.span.kind == .line_break and piece.ends_line and !piece.info.marked)) info.merge(piece.info);
            count += 1;
            content = content or piece.bytes.len != 0;
            newline = piece.ends_line;
        }
        if (detail_depth) |depth| {
            // Defer hard breaks until another content line appears. The block
            // owns its final newline; source trailing breaks add no blank rows.
            if (!content) {
                cursor = scan;
                if (newline) pending_breaks += 1;
                continue;
            }
            try w.splatByteAll('\n', pending_breaks);
            pending_breaks = 0;
            if (detail_line) {
                try w.splatByteAll(' ', @as(usize, @min(depth, 12)) * 2);
                try w.writeAll("│ ");
            }
            detail_line = true;
        }
        if (projection) |p| try p.record(info) else if (info.marked and !info.rtl) try w.splatByteAll(' ', info.depth);
        for (0..count) |_| try spanPieceText(w, cursor.next().?, color, if (collapse) &state.whitespace else null, &state.scripts, cell_background, inherited_header, container_paint, if (projection) |p| p.dark_theme else null);
        if (projection == null and info.marked and info.rtl) try w.splatByteAll(' ', info.depth);
        if (newline) {
            if (detail_depth != null) pending_breaks += 1 else try w.writeByte('\n');
            state.whitespace.space = false;
            state.scripts = .{};
        }
    }
}

// Cell-local line metadata preserves literal spaces at wrap boundaries. It is
// never appended to PoemProjection.lines or serialized presentation data.
const tableCellRows = terminal.wrapStyledCell;
// Cell fill owns its two padding spaces but never the neutral frame/borders.
// Span resets restore the cell base without inheriting the previous span font.
fn tableWrappedLine(w: *std.Io.Writer, line: terminal.RenderRow, width: usize, color: bool, background: ?[3]u8, padding: usize) !void {
    return tableWrappedAlignedLine(w, line, width, color, background, padding, 0);
}
const TextAlign = @import("blob_encoder").presentation_types.CellTextAlign;

pub const FlowOrigin = struct { start: usize, end: usize, row: usize };
pub const FlowEvent = struct {
    kind: enum { text, grid, float_grid, boundary, projection_fallback },
    start: usize,
    end: usize,
    alignment: ?TextAlign = null,
    side: ?@import("blob_encoder").presentation_types.TableFloatSide = null,
    left: usize = 0,
    right: usize = 0,
    supported: bool = true,
    table_float: bool = false,
    projection_fallbacks: usize = 0,
    clear_side: ?@import("blob_encoder").presentation_types.FigureClear = null,
    projected_insets: bool = false,
    keep_trailing_rows: bool = false,
};
/// Build-only terminal layout coordinates; never semantic text or source markup.
pub const FloatProjection = struct {
    allocator: std.mem.Allocator,
    frame: *std.Io.Writer.Allocating,
    columns: usize,
    events: std.ArrayList(FlowEvent) = .empty,
    enabled: bool = true,
    started: bool = false,
    capturing: bool = false,
    captured_fallbacks: usize = 0,
    capturing_float: bool = false,
    capturing_serial_table: bool = false,
    fn stop(self: *FloatProjection) !void {
        if (!self.enabled) return;
        if (self.started) {
            const offset = self.frame.written().len;
            try self.events.append(self.allocator, .{ .kind = .boundary, .start = offset, .end = offset });
        }
        self.enabled = false;
    }
    fn record(self: *FloatProjection, block: model.Block, start: usize) !void {
        var event: FlowEvent = .{ .kind = .text, .start = start, .end = self.frame.written().len, .alignment = block.text_align, .projection_fallbacks = self.captured_fallbacks };
        if (block.table) |table| {
            event.kind = .grid;
            if (table.style) |style| if (style.float_side) |side| {
                event.kind = .float_grid;
                event.side = side;
                event.table_float = true;
                event.supported = !self.capturing_serial_table;
                if (style.margins) |margins| {
                    // There is no established vertical or positive-em metric.
                    const left = horizontalFloatMargin(margins.left, self.columns);
                    const right = horizontalFloatMargin(margins.right, self.columns);
                    event.supported = event.supported and margins.top.value == 0 and margins.bottom.value == 0 and left != null and right != null;
                    event.left = left orelse 0;
                    event.right = right orelse 0;
                }
            };
        } else if (block.kind == .rule or block.kind == .preformatted) event.kind = .grid;
        try self.events.append(self.allocator, event);
    }
};
fn horizontalFloatMargin(value: @import("blob_encoder").presentation_types.StyleLength, columns: usize) ?usize {
    if (!std.math.isFinite(value.value) or value.value < 0) return null;
    if (value.value == 0) return 0;
    if (value.unit != .px) return null;
    const cells = @ceil(@as(f64, value.value) / 8.0);
    if (cells > @as(f64, @floatFromInt(columns)) or cells >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return null;
    return @intFromFloat(cells);
}
fn floatRowsWithinBudget(rows: usize, columns: usize, max_cells: usize) bool {
    return columns != 0 and rows <= max_cells / columns;
}
pub const FloatLayout = struct {
    text: []u8,
    rows: []terminal.RenderRow,
    origins: []FlowOrigin,
    unsupported: usize,
    pub fn rowForOffset(self: FloatLayout, offset: usize) usize {
        return flowRowForOffset(self.origins, offset);
    }
    pub fn deinit(self: FloatLayout, a: std.mem.Allocator) void {
        a.free(self.rows);
        a.free(self.origins);
        a.free(self.text);
    }
};
pub fn flowRowForOffset(origins: []const FlowOrigin, offset: usize) usize {
    var selected: usize = 0;
    var distance: usize = std.math.maxInt(usize);
    for (origins) |origin| {
        if (offset >= origin.start and (offset < origin.end or (origin.start == origin.end and offset == origin.start))) return origin.row;
        if (origin.start >= offset and origin.start - offset < distance) {
            selected = origin.row;
            distance = origin.start - offset;
        }
    }
    return selected;
}

const terminal_float_cells = 4 * 1024 * 1024;

const FloatRowBuilder = struct {
    a: std.mem.Allocator,
    source: []const u8,
    columns: usize,
    color: bool,
    max_cells: usize,
    paint: bool = true,
    used_cells: usize = 0,
    out: std.Io.Writer.Allocating,
    ranges: std.ArrayList(struct { start: usize, end: usize }) = .empty,
    origins: std.ArrayList(FlowOrigin) = .empty,
    unsupported: usize = 0,
    active: ?struct {
        rows: []terminal.RenderRow,
        next: usize = 0,
        width: usize,
        left: usize,
        right: usize,
        side: @import("blob_encoder").presentation_types.TableFloatSide,
    } = null,
    fn deinit(self: *FloatRowBuilder) void {
        if (self.active) |active| self.a.free(active.rows);
        self.ranges.deinit(self.a);
        self.origins.deinit(self.a);
        self.out.deinit();
    }
    fn gap(self: FloatRowBuilder) usize {
        return if (self.active) |active| self.columns - (active.width + active.left + active.right) else self.columns;
    }
    fn origin(self: *FloatRowBuilder, row: terminal.RenderRow) !void {
        const start = @intFromPtr(row.bytes.ptr) - @intFromPtr(self.source.ptr);
        try self.origins.append(self.a, .{ .start = start, .end = start + row.bytes.len, .row = self.ranges.items.len });
    }
    fn segment(self: *FloatRowBuilder, row: terminal.RenderRow, width: usize, alignment: ?TextAlign, fill: bool) !void {
        const leading = row.left + alignmentLeading(alignment, row, width -| (row.left + row.right));
        if (self.color) try self.out.writer.writeAll("\x1b[0m");
        try self.out.writer.splatByteAll(' ', leading);
        if (self.color) try row.carry.write(&self.out.writer);
        try self.out.writer.writeAll(row.bytes);
        if (self.color) try self.out.writer.writeAll("\x1b[0m");
        if (fill) try self.out.writer.splatByteAll(' ', width -| (leading + terminal.cellWidth(row.bytes)));
    }
    fn advanceFloat(self: *FloatRowBuilder) void {
        const active = &self.active.?;
        active.next += 1;
        if (active.next == active.rows.len) {
            self.a.free(active.rows);
            self.active = null;
        }
    }
    fn emit(self: *FloatRowBuilder, prose_row: ?terminal.RenderRow, alignment: ?TextAlign) !void {
        if (!self.paint) {
            if (self.active != null) self.advanceFloat();
            return;
        }
        const start = self.out.written().len;
        const empty: terminal.RenderRow = .{ .bytes = "", .carry = .{} };
        if (self.active) |active| {
            const floated = active.rows[active.next];
            if (active.side == .left) {
                try self.out.writer.splatByteAll(' ', active.left);
                try self.segment(floated, active.width, null, true);
                try self.out.writer.splatByteAll(' ', active.right);
                if (prose_row) |row| try self.segment(row, self.gap(), alignment, false);
            } else {
                if (prose_row) |row| try self.segment(row, self.gap(), alignment, true) else try self.segment(empty, self.gap(), null, true);
                try self.out.writer.splatByteAll(' ', active.left);
                try self.segment(floated, active.width, null, false);
                try self.out.writer.splatByteAll(' ', active.right);
            }
            try self.origin(floated);
            self.advanceFloat();
        } else if (prose_row) |row| try self.segment(row, self.columns, alignment, false);
        if (prose_row) |row| try self.origin(row);
        const end = self.out.written().len;
        try self.ranges.append(self.a, .{ .start = start, .end = end });
        try self.out.writer.writeByte('\n');
    }
    fn emitFixed(self: *FloatRowBuilder, row: terminal.RenderRow, left: usize, width: usize, alignment: ?TextAlign) !void {
        if (!self.paint) return;
        const start = self.out.written().len;
        try self.out.writer.splatByteAll(' ', left);
        try self.segment(row, width, alignment, false);
        try self.origin(row);
        try self.ranges.append(self.a, .{ .start = start, .end = self.out.written().len });
        try self.out.writer.writeByte('\n');
    }
    fn drain(self: *FloatRowBuilder) !void {
        while (self.active != null) try self.emit(null, null);
    }
    fn poemsFor(self: FloatRowBuilder, a: std.mem.Allocator, poems: []const terminal.PoemLine, start: usize, end: usize) ![]terminal.PoemLine {
        var out: std.ArrayList(terminal.PoemLine) = .empty;
        errdefer out.deinit(a);
        var previous: ?terminal.PoemLine = null;
        for (poems) |line| {
            if (line.offset >= start) break;
            previous = line;
        }
        if (previous) |line| if (std.mem.indexOfScalar(u8, self.source[line.offset..start], '\n') == null) {
            var continuation = line;
            continuation.offset = 0;
            continuation.left = line.continuation_left;
            continuation.lead_bytes = 0;
            continuation.lead_cells = 0;
            try out.append(a, continuation);
        };
        for (poems) |line| if (line.offset >= start and line.offset < end) {
            var local = line;
            local.offset -= start;
            try out.append(a, local);
        };
        return out.toOwnedSlice(a);
    }
    fn prose(self: *FloatRowBuilder, start: usize, end: usize, poems: []const terminal.PoemLine, initial: terminal.TextStyle, alignment: ?TextAlign) !void {
        if (start == end) return;
        var at = start;
        var carry = initial;
        while (at < end) {
            if (!self.paint and self.active == null) return;
            const local_poems = try self.poemsFor(self.a, poems, at, end);
            defer self.a.free(local_poems);
            const rows = try terminal.wrapStyledProjectedFromStyle(self.a, self.source[at..end], self.gap(), local_poems, carry);
            defer self.a.free(rows);
            var count = rows.len;
            if (count != 0 and rows[count - 1].bytes.len == 0 and self.source[end - 1] == '\n') count -= 1;
            var used: usize = 0;
            const had_float = self.active != null;
            while (used < count) : (used += 1) {
                try self.emit(rows[used], alignment);
                if (had_float and self.active == null) { used += 1; break; }
            }
            if (used >= count) return;
            // Reflow the remaining original slice at the now full width. The
            // next row owns both its source offset and exact incoming SGR state.
            at = @intFromPtr(rows[used].bytes.ptr) - @intFromPtr(self.source.ptr);
            carry = rows[used].carry;
        }
    }
    fn grid(self: *FloatRowBuilder, start: usize, end: usize, initial: terminal.TextStyle, event: ?FlowEvent, poems: []const terminal.PoemLine) !void {
        if (!self.paint and self.active == null and (event == null or event.?.kind != .float_grid)) return;
        var trimmed = end;
        if (event != null and event.?.kind == .float_grid and !event.?.keep_trailing_rows) while (trimmed > start and self.source[trimmed - 1] == '\n') { trimmed -= 1; };
        if (trimmed == start) return;
        const points = try self.poemsFor(self.a, if (event != null and event.?.projected_insets) poems else &.{}, start, trimmed);
        defer self.a.free(points);
        const rows = try terminal.wrapStyledProjectedFromStyle(self.a, self.source[start..trimmed], self.columns, points, initial);
        var transferred = false;
        defer if (!transferred) self.a.free(rows);
        var count = rows.len;
        if (count != 0 and rows[count - 1].bytes.len == 0 and self.source[trimmed - 1] == '\n') count -= 1;
        var width: usize = 0;
        for (rows[0..count]) |row| width = @max(width, row.left + terminal.cellWidth(row.bytes) + row.right);
        if (event) |float_event| if (float_event.kind == .float_grid) {
            const occupied = width +| float_event.left +| float_event.right;
            // Tables need a readable prose column as well as a fitting grid.
            // Preserve the existing gap policy for ordinary container floats.
            const minimum_prose = if (float_event.table_float)
                @max(@as(usize, 2), @min(@as(usize, 16), self.columns / 2)) else 2;
            if (float_event.supported and self.active == null and occupied <= self.columns and self.columns - occupied >= minimum_prose and count != 0 and floatRowsWithinBudget(count, self.columns, self.max_cells -| self.used_cells)) {
                self.used_cells += count * self.columns;
                self.active = .{ .rows = rows, .width = width, .left = float_event.left, .right = float_event.right, .side = float_event.side.? };
                transferred = true;
                return;
            }
            self.unsupported += 1;
            try self.drain();
            var serial = float_event;
            serial.kind = .grid;
            serial.side = null;
            return self.grid(start, end, initial, serial, poems);
        };
        if (self.active != null and width > self.gap()) try self.drain();
        const grid_width = self.gap();
        const grid_left = if (self.active) |active| if (active.side == .left) self.columns - grid_width else 0 else 0;
        const alignment = if (event) |value| value.alignment else null;
        for (rows[0..count]) |row| {
            if (self.active != null) try self.emit(row, alignment) else try self.emitFixed(row, grid_left, grid_width, alignment);
        }
    }
    fn finish(self: *FloatRowBuilder) !FloatLayout {
        try self.drain();
        const text = try self.out.toOwnedSlice();
        errdefer self.a.free(text);
        const rows = try self.a.alloc(terminal.RenderRow, self.ranges.items.len);
        errdefer self.a.free(rows);
        for (rows, self.ranges.items) |*row, range| row.* = .{ .bytes = text[range.start..range.end], .carry = .{} };
        const origins = try self.origins.toOwnedSlice(self.a);
        return .{ .text = text, .rows = rows, .origins = origins, .unsupported = self.unsupported };
    }
};
/// Visual rows own their buffer and map back to logical formatted byte ranges.
/// The input frame, model graph and semantic target/visitor order are unchanged.
pub fn floatLayoutAlloc(a: std.mem.Allocator, text: []const u8, columns: usize, poems: []const terminal.PoemLine, events: []const FlowEvent, color: bool) !FloatLayout {
    return floatLayoutWithBudgetAlloc(a, text, columns, poems, events, color, terminal_float_cells);
}
fn floatLayoutWithBudgetAlloc(a: std.mem.Allocator, text: []const u8, columns: usize, poems: []const terminal.PoemLine, events: []const FlowEvent, color: bool, max_cells: usize) !FloatLayout {
    if (columns < 2) return error.UnsupportedTerminalWidth;
    var builder: FloatRowBuilder = .{ .a = a, .source = text, .columns = columns, .color = color, .max_cells = max_cells, .out = .init(a) };
    defer builder.deinit();
    try buildFloatRows(&builder, poems, events);
    return builder.finish();
}

fn buildFloatRows(builder: *FloatRowBuilder, poems: []const terminal.PoemLine, events: []const FlowEvent) !void {
    const text = builder.source;
    var at: usize = 0;
    var style: terminal.TextStyle = .{};
    for (events) |event| {
        if (event.start < at or event.end < event.start or event.end > text.len) return error.InvalidTerminalFlow;
        builder.unsupported += event.projection_fallbacks;
        try builder.prose(at, event.start, poems, style, null);
        style = terminal.styleAfter(style, text[at..event.start]);
        switch (event.kind) {
            .boundary => {
                const clear = event.clear_side orelse .both;
                if (builder.active) |active| if (clear == .both or (clear == .left and active.side == .left) or (clear == .right and active.side == .right)) try builder.drain();
            },
            .projection_fallback => builder.unsupported += 1,
            .text => try builder.prose(event.start, event.end, poems, style, event.alignment),
            .grid, .float_grid => try builder.grid(event.start, event.end, style, event, poems),
        }
        style = terminal.styleAfter(style, text[event.start..event.end]);
        at = event.end;
    }
    try builder.prose(at, text.len, poems, style, null);
}

fn floatOverlapsDisclosure(flow: *const FloatProjection, poems: []const terminal.PoemLine) !bool {
    if (flow.capturing) return true;
    // Capture can be disabled while a later container still records a float.
    for (flow.events.items) |event| {
        if (event.kind == .float_grid and event.supported) break;
    } else return false;

    // Use the final layout's wrapping and exclusion rules on the prefix. A
    // disclosure will begin a grid event here, so measure before finish drains.
    var builder: FloatRowBuilder = .{
        .a = flow.allocator, .source = flow.frame.written(), .columns = flow.columns,
        .color = false, .max_cells = terminal_float_cells, .out = .init(flow.allocator), .paint = false,
    };
    defer builder.deinit();
    try buildFloatRows(&builder, poems, flow.events.items);
    return builder.active != null;
}

const BlockAlignmentPoint = struct { offset: usize, alignment: ?TextAlign };
const BlockAlignments = struct {
    allocator: std.mem.Allocator,
    frame: *std.Io.Writer.Allocating,
    points: std.ArrayList(BlockAlignmentPoint) = .empty,
    fn record(self: *BlockAlignments, alignment: ?TextAlign) !void {
        try self.points.append(self.allocator, .{ .offset = self.frame.written().len, .alignment = alignment });
    }
};
fn alignmentLeading(alignment: ?TextAlign, line: terminal.RenderRow, width: usize) usize {
    const spare = width -| terminal.cellWidth(line.bytes);
    return switch (alignment orelse return 0) { .right => spare, .center => spare / 2, .left => 0 };
}
fn cellProjectedLeading(cell: @import("blob_encoder").presentation_types.Cell, line: terminal.RenderRow, width: usize, text: []const u8, points: []const BlockAlignmentPoint) usize {
    var alignment: ?TextAlign = if (cell.style) |style| style.text_align else null;
    const address = @intFromPtr(line.bytes.ptr);
    const start = @intFromPtr(text.ptr);
    if (address < start or address - start > text.len) return cellLineLeading(cell, line, width);
    const offset = address - start;
    for (points) |point| {
        if (point.offset > offset) break;
        alignment = point.alignment orelse if (cell.style) |style| style.text_align else null;
    }
    return alignmentLeading(alignment, line, width);
}
fn cellLineLeading(cell: @import("blob_encoder").presentation_types.Cell, line: terminal.RenderRow, width: usize) usize {
    const style = cell.style orelse return 0;
    const alignment = style.text_align orelse return 0;
    return alignmentLeading(alignment, line, width);
}
fn tableWrappedAlignedLine(w: *std.Io.Writer, line: terminal.RenderRow, width: usize, color: bool, background: ?[3]u8, padding: usize, leading: usize) !void {
    var base_buffer: [80]u8 = undefined;
    const base: []const u8 = if (color) if (background) |rgb| base: {
        const ink = contrastForeground(rgb);
        break :base try std.fmt.bufPrint(&base_buffer, "\x1b[0m\x1b[48;2;{d};{d};{d}m\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2], ink[0], ink[1], ink[2] });
    } else "" else "";
    try w.writeAll(base);
    try w.splatByteAll(' ', padding);
    try w.splatByteAll(' ', leading);
    if (color) try line.carry.write(w);
    if (base.len != 0) try terminal.writeStyled(w, line.bytes, base) else try w.writeAll(line.bytes);
    if (color) try w.writeAll("\x1b[0m");
    try w.writeAll(base);
    try w.splatByteAll(' ', (width -| terminal.cellWidth(line.bytes)) -| leading);
    try w.splatByteAll(' ', padding);
    if (base.len != 0) try w.writeAll("\x1b[0m");
}

fn tableText(w: *std.Io.Writer, table: model.Table, color: bool, projection: ?*PoemProjection) anyerror!void {
    return tableTextWidth(w, table, color, projection, if (projection) |p| p.table_columns else null);
}

// Terminal geometry is a deterministic projection, not CSS layout: eight CSS
// pixels per horizontal cell, positive borders one neutral rule. Percent widths
// need an available terminal width; the unbounded CLI leaves those natural.
fn tablePixels(value: u32) usize {
    return (@as(usize, value) + 7) / 8;
}

const CellDisplayStyle = struct {
    container_projected: bool = false,
    container_viewport: ?usize = null,
    container_dark: ?bool = null,
    container_report: ?*FloatProjection = null,
    container_line_height: ?@import("blob_encoder").presentation_types.ContainerLineHeight = null,
    container_alignment: ?TextAlign = null,
    container_flex_item: bool = false,
    container_budget: ?*usize = null, background: ?[3]u8 = null, header: bool = false, foreground: ?[3]u8 = null, content_depth: usize = 0, caption_paint: bool = false };
const TableRenderContext = struct {
    // Scheme travels independently of optional inherited paint and scratch projections.
    dark_theme: ?bool = null,
    // Only the first narrow-table fallback owns the cell frame and wrapping.
    stacked_tables: bool = false,
    table_calls: ?*usize = null,
};
const BlockDisplayContext = struct {
    // A caller rendering one child separately has already verified its source siblings.
    quotation_bullet: bool = false,
    // Only the selected interactive leaf overrides its body; the block shell remains shared.
    disclosure_body: ?DisclosureBodyProjection = null,
    table_render: TableRenderContext = .{},
    container_child_flow: bool = false,
    container_projected: bool = false,
    container_viewport: ?usize = null,
    container_dark: ?bool = null,
    container_report: ?*FloatProjection = null,
    container_line_height: ?@import("blob_encoder").presentation_types.ContainerLineHeight = null,
    container_alignment: ?TextAlign = null,
    container_flex_item: bool = false,
    container_budget: ?*usize = null,
    cell_style: ?CellDisplayStyle = null,
    columns: ?usize = null,
    table_depth: usize = 0,
    alignments: ?*BlockAlignments = null,
    alignment_suppressed: bool = false,
    ordinal: ?*usize = null,
    content_depth: usize = 0,
    container_paint: ?SpanContainerPaint = null,
};

fn cellHasTable(cell: @import("blob_encoder").presentation_types.Cell) bool {
    if (cell.blocks) |blocks| return contentHasTable(blocks, 0);
    return cell.nested_table != null;
}
fn figureContentHasTable(figure: anytype, depth: usize) bool {
    if (depth >= 16) return false;
    if (figure.caption_blocks) |blocks| return contentHasTable(blocks, depth + 1);
    return false;
}
fn flowContentHasTable(parts: anytype, depth: usize) bool {
    for (parts) |part| switch (part.kind) {
        .@"inline" => {},
        .figure => if (part.figure) |figure| { if (figureContentHasTable(figure, depth)) return true; },
        .scope => if (part.scope) |scope| { if (depth < 16 and flowContentHasTable(scope.parts, depth + 1)) return true; },
    };
    return false;
}
fn contentHasTable(blocks: []const model.Block, depth: usize) bool {
    for (blocks) |block| {
        if (ContainerTypes.contentBox(block)) |box| if (depth < ContainerTypes.max_content_depth and contentHasTable(box.blocks, depth + 1)) return true;
        if (block.table != null) return true;
        if (comptime @hasField(model.Block, "figure")) if (block.figure) |figure| { if (figureContentHasTable(figure, depth)) return true; };
        if (comptime @hasField(model.Block, "flow")) if (block.flow) |parts| { if (depth < 16 and flowContentHasTable(parts, depth + 1)) return true; };
    }
    return false;
}

// Reusing natural bytes is valid only when a finite available width cannot
// change their projection. The stricter stack form also excludes authored cell
// geometry/paint that would need its own frame. Ineligible content keeps the
// existing rendering path; these predicates do not admit presentation data.
fn tableRenderContextIndependent(inherited: ?CellDisplayStyle) bool {
    const style = inherited orelse return true;
    return !style.container_projected and style.container_viewport == null and
        style.container_report == null and style.container_line_height == null and
        style.container_alignment == null and !style.container_flex_item;
}
fn tableWidthIndependent(table: model.Table, parent_depth: usize, plain_stack: bool) bool {
    const T = @import("blob_encoder").presentation_types;
    if (parent_depth >= T.max_table_depth or table.caption_blocks != null or
        table.block_viewport != null or table.float_viewport != null) return false;
    if (plain_stack and (table.geometry != null or table.style != null)) return false;
    if (table.geometry) |geometry| if (geometry.width) |width| if (width.unit == .percent) return false;
    for (table.rows) |row| for (row.cells) |cell| {
        if (!tableCellWidthIndependent(cell, parent_depth + 1, plain_stack)) return false;
    };
    return true;
}
fn tableCellWidthIndependent(cell: @import("blob_encoder").presentation_types.Cell, table_depth: usize, plain_stack: bool) bool {
    if (plain_stack and (cell.style != null or cell.background != null or cell.header)) return false;
    if (cell.blocks) |blocks| {
        if (cell.spans.len != 0 or cell.nested_table != null) return false;
        for (blocks) |block| {
            if (block.description_body != null or block.container != null or block.kind == .container or block.figure != null or
                block.flow != null or block.rule_style != null or block.text_align != null or
                block.style != null or block.feature != null) return false;
            if (block.table) |table| {
                if (block.kind != .table or !tableWidthIndependent(table, table_depth, plain_stack)) return false;
            }
        }
        return true;
    }
    if (cell.nested_table) |table| return tableWidthIndependent(table, table_depth, plain_stack);
    return true;
}
fn tableCellLabel(w: *std.Io.Writer, depth: usize, row: usize, column: usize, colspan: usize, rowspan: usize) !void {
    try w.print("table depth {d}, Row {d}, column {d}", .{ depth, row + 1, column + 1 });
    if (colspan != 1 or rowspan != 1) try w.print(" (span {d} x {d})", .{ colspan, rowspan });
}
// A rectangular table with one header row can name a stacked column. A
// leading TD is a corner, not a heading for the first column.
fn stackedColumnLabels(a: std.mem.Allocator, table: model.Table, columns: usize) ![]const []const u8 {
    if (table.rows.len < 2) return &.{};
    const first = table.rows[0].cells;
    if (first.len == 0 or !first[first.len - 1].header) return &.{};
    for (table.rows, 0..) |row, r| {
        if (row.cells.len != first.len) return &.{};
        for (row.cells, 0..) |cell, c| {
            if (cell.colspan != 1 or cell.rowspan != 1 or cell.blocks != null or cell.nested_table != null) return &.{};
            if (r == 0 and c != 0 and !cell.header or r != 0 and cell.header) return &.{};
        }
    }
    const labels = try a.alloc([]const u8, first.len);
    @memset(labels, "");
    for (first, labels) |cell, *label| {
        if (!cell.header or cell.spans.len != 1) continue;
        const span = cell.spans[0];
        if ((span.kind != .text and span.kind != .link) or std.mem.trim(u8, span.text, " ").len == 0 or span.trail.len != 0 or
            std.mem.indexOfAny(u8, span.text, "\n\t") != null or hasRecursiveSpans(cell.spans)) continue;
        var escaped: std.Io.Writer.Allocating = .init(a);
        try terminalText(&escaped.writer, span.text);
        if (terminal.cellWidth(escaped.written()) <= columns) label.* = escaped.written();
    }
    return labels;
}
fn boundedTableLabel(w: *std.Io.Writer, a: std.mem.Allocator, label: []const u8, columns: usize, indentation: usize) !void {
    for (try tableCellRows(a, label, @max(columns -| indentation, 1))) |line| {
        try w.splatByteAll(' ', indentation);
        try w.writeAll(line.bytes);
        try w.writeByte('\n');
    }
}
// A descendant in the same stacked projection emits semantic cell contents and
// structural markers, never another decorative frame. The first fallback wraps
// the complete stream once, so narrow nesting cannot multiply frame fragments.
fn tableStackedText(w: *std.Io.Writer, table: model.Table, color: bool, columns: ?usize, table_depth: usize, inherited: ?CellDisplayStyle, render_context: TableRenderContext) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try w.print("table depth {d}\n", .{table_depth});
    if (table.caption_blocks != null) return error.InvalidPresentation;
    if (table.caption.len != 0) {
        try spansTextDisplayWithPaint(w, table.caption, color, null, false,
            if (inherited) |style| style.background else null,
            if (inherited) |style| style.header else false, null,
            .{ .foreground = if (inherited) |style| style.foreground else null,
                .background = if (inherited) |style| if (style.caption_paint) style.background else null else null });
        try w.writeByte('\n');
    }
    var occupied: std.ArrayList(usize) = .empty;
    for (table.rows, 0..) |row, r| {
        var column: usize = 0;
        for (row.cells) |cell| {
            const colspan = @max(cell.colspan, 1);
            const rowspan = @max(cell.rowspan, 1);
            while (true) {
                while (occupied.items.len < column + colspan) try occupied.append(a, 0);
                var free = true;
                for (occupied.items[column..][0..colspan]) |until| if (until > r) { free = false; break; };
                if (free) break;
                column += 1;
            }
            @memset(occupied.items[column..][0..colspan], r + rowspan);
            try tableCellLabel(w, table_depth, r, column, colspan, rowspan);
            try w.writeByte('\n');
            try tableCellTextProjected(w, cell, color, columns, table_depth, inherited, null, render_context);
            try w.writeByte('\n');
            column += colspan;
        }
    }
    try w.print("end table depth {d}\n", .{table_depth});
}

// Issuer05 keeps day in Cell.background and alternate presence separate from RGB.
// Unknown screen theme omits conditional cell paint, like paired span ink. It
// must not turn an unresolved owned background into inherited paint.
fn terminalCellBackground(cell: ContainerTypes.Cell, dark: ?bool, inherited: ?[3]u8) error{InvalidPresentation}!?[3]u8 {
    const paint = if (cell.style) |style| style.background_alternates else ContainerTypes.CellBackgroundAlternates{};
    const day = canonicalRgb(cell.background);
    if (!paint.valid() or (paint.present() and day == null)) return error.InvalidPresentation;
    if (paint.states & 1 != 0) {
        const selected = dark orelse return null;
        if (selected) return .{ @truncate(paint.dark >> 16), @truncate(paint.dark >> 8), @truncate(paint.dark) };
    }
    // Print is retained and validated but is not a terminal screen mode.
    return day orelse inherited;
}

fn tableCellText(w: *std.Io.Writer, cell: @import("blob_encoder").presentation_types.Cell, color: bool, columns: ?usize, table_depth: usize, inherited: ?CellDisplayStyle) anyerror!void {
    return tableCellTextProjected(w, cell, color, columns, table_depth, inherited, null, .{});
}
fn tableCellTextProjected(w: *std.Io.Writer, cell: @import("blob_encoder").presentation_types.Cell, color: bool, columns: ?usize, table_depth: usize, inherited: ?CellDisplayStyle, alignment_points: ?*BlockAlignments, render_context: TableRenderContext) anyerror!void {
    const style: CellDisplayStyle = .{
        .background = try terminalCellBackground(cell, render_context.dark_theme orelse if (inherited) |value| value.container_dark else null,
            if (inherited) |value| value.background else null),
        .header = cell.header or if (inherited) |value| value.header else false,
        .foreground = if (inherited) |value| value.foreground else null,
        .content_depth = if (inherited) |value| value.content_depth else 0,
        .caption_paint = if (inherited) |value| value.caption_paint else false,
        .container_budget = if (inherited) |value| value.container_budget else null,
        .container_projected = if (inherited) |value| value.container_projected else false,
        .container_viewport = if (inherited) |value| value.container_viewport else null,
        .container_dark = render_context.dark_theme orelse if (inherited) |value| value.container_dark else null,
        .container_report = if (inherited) |value| value.container_report else null,
        .container_line_height = if (inherited) |value| value.container_line_height else null,
        .container_alignment = if (inherited) |value| value.container_alignment else null,
        .container_flex_item = if (inherited) |value| value.container_flex_item else false,
    };
    if (cell.blocks) |blocks| {
        if (cell.spans.len != 0 or cell.nested_table != null) return error.InvalidPresentation;
        var rendered: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
        defer rendered.deinit();
        var track_alignment = false;
        if (alignment_points != null) for (blocks) |block| {
            if (block.text_align != null) { track_alignment = true; break; }
        };
        var alignments: BlockAlignments = .{ .allocator = std.heap.smp_allocator, .frame = &rendered };
        defer alignments.points.deinit(alignments.allocator);
        try blocksTextInContext(&rendered.writer, blocks, color, null, .{ .cell_style = style, .columns = columns, .table_depth = table_depth, .table_render = render_context, .content_depth = style.content_depth, .container_budget = style.container_budget, .container_projected = style.container_projected, .container_viewport = style.container_viewport, .container_dark = style.container_dark, .container_report = style.container_report, .container_line_height = style.container_line_height, .container_alignment = style.container_alignment, .container_paint = .{ .foreground = style.foreground, .geometry_report = style.container_report }, .alignments = if (track_alignment) &alignments else null });
        if (alignment_points) |points| try points.points.appendSlice(points.allocator, alignments.points.items);
        var end = rendered.written().len;
        // Remove the block renderer's final terminator, not authored newlines.
        if (end != 0 and rendered.written()[end - 1] == '\n') end -= 1;
        try w.writeAll(rendered.written()[0..end]);
        return;
    }
    try spansTextDisplayWithPaint(w, cell.spans, color, null, false, style.background, style.header, null, .{ .foreground = style.foreground, .geometry_report = style.container_report });
    if (color) try w.writeAll("\x1b[0m");
    if (cell.nested_table) |child| {
        if (cell.spans.len != 0) try w.writeByte('\n');
        var rendered: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
        defer rendered.deinit();
        // Preserve legacy projection; ordered ancestry carries its cell style.
        try tableTextWidthInContext(&rendered.writer, child, color, null, columns, table_depth, if (inherited != null) style else null, render_context);
        try w.writeAll(std.mem.trimEnd(u8, rendered.written(), "\n"));
    }
}

// CSS table width owns precedence even when its physical units are outside
// this logical terminal projection. Never apply a losing legacy HTML request.
fn tableStyleOwnsWidth(table: model.Table) bool {
    return if (table.style) |style| style.width != null else false;
}

fn tableTextWidth(w: *std.Io.Writer, table: model.Table, color: bool, projection: ?*PoemProjection, maximum: ?usize) anyerror!void {
    return tableTextWidthInContext(w, table, color, projection, maximum, 0, null, .{});
}
fn tableTextWidthInContext(w: *std.Io.Writer, table: model.Table, color: bool, projection: ?*PoemProjection, maximum: ?usize, parent_depth: usize, inherited: ?CellDisplayStyle, render_context: TableRenderContext) anyerror!void {
    return tableTextWidthInContextIndented(w, table, color, projection, maximum, parent_depth, inherited, 2, render_context);
}
const TerminalPreferredColumn = struct {
    has_text: bool,
    width: usize = 0,
    wrapped: ?[]terminal.RenderRow = null,
};

// Floor the requested shares of the content budget. Empty spacers take at
// least one column, and nonempty cells need two for wrapping. For an authored
// table width, distribute spare columns in proportion to text-cell requests
// (all cells if empty). Round cumulative slack to nearest, with ties favoring
// the earlier cell. Without an authored width, leave slack outside the grid.
fn terminalPreferredColumns(cells: []const @import("blob_encoder").presentation_types.Cell, budget: usize, fill_table: bool, columns: []TerminalPreferredColumn) bool {
    if (cells.len == 0 or cells.len != columns.len) return false;
    const budget_float: f64 = @floatFromInt(budget);
    var remaining = budget;
    var total: f64 = 0;
    var text_total: f64 = 0;
    for (cells, columns) |cell, *column| {
        if (cell.colspan != 1 or cell.rowspan != 1 or cell.box_height != null) return false;
        const style = cell.style orelse return false;
        if (style.padding != null or style.border != null or style.opacity != null) return false;
        const width = style.width orelse return false;
        const weight: f64 = width.value;
        if (width.unit != .percent or !std.math.isFinite(weight) or weight <= 0 or weight > 100) return false;
        const next = total + weight;
        // A rounded-down positive sum cannot certify the authored <=100% bound.
        // Subtract the larger addend so the smaller must be retained exactly.
        if (next > 100 or next - @max(total, weight) != @min(total, weight)) return false;
        total = next;
        if (column.has_text) text_total += weight;
        const rounded = @floor(budget_float * weight / 100);
        const share = if (rounded >= budget_float) budget else @as(usize, @intFromFloat(rounded));
        if (column.has_text and share < 2) return false;
        column.width = @max(share, 1);
        if (column.width > remaining) return false;
        remaining -= column.width;
    }
    if (!fill_table or remaining == 0) return true;
    const weight_total = if (text_total > 0) text_total else total;
    const slack: f64 = @floatFromInt(remaining);
    var weight_so_far: f64 = 0;
    var assigned: usize = 0;
    for (cells, columns) |cell, *column| {
        if (text_total > 0 and !column.has_text) continue;
        weight_so_far += @as(f64, cell.style.?.width.?.value);
        const rounded = @round(slack * weight_so_far / weight_total);
        const through_column = if (weight_so_far >= weight_total or rounded >= slack) remaining else @as(usize, @intFromFloat(rounded));
        column.width += through_column - assigned;
        assigned = through_column;
    }
    return true;
}

fn tableTextWidthInContextIndented(w: *std.Io.Writer, table: model.Table, color: bool, projection: ?*PoemProjection, maximum: ?usize, parent_depth: usize, inherited: ?CellDisplayStyle, indentation: usize, inherited_render_context: TableRenderContext) anyerror!void {
    var render_context = inherited_render_context;
    if (render_context.dark_theme == null) render_context.dark_theme = if (projection) |p| p.dark_theme else null;
    if (render_context.dark_theme == null) render_context.dark_theme = if (inherited) |value| value.container_dark else null;
    if (render_context.table_calls) |calls| calls.* += 1;
    if (parent_depth >= @import("blob_encoder").presentation_types.max_table_depth) return error.InvalidPresentation;
    // This table printer preserves complete cell content but has no authored
    // minimum/colspan lower-bound solver. Do not silently claim that layout.
    var minimum = search: for (table.rows) |row| {
        for (row.cells) |cell| if (cell.style) |style| if (style.min_width) |value| {
            if (!@import("blob_encoder").presentation_types.validStyleLength(value)) return error.InvalidPresentation;
            break :search true;
        };
    } else false;
    if (table.style) |style| if (style.min_width != null) {
        if (!@import("blob_encoder").presentation_types.validTableStyle(style)) return error.InvalidPresentation;
        // A minimum is an independent floor, including explicit zero. It does
        // not replace the preferred or legacy width used by this text fallback.
        minimum = true;
    };
    var has_preferred_width = false;
    for (table.rows) |preference_row| for (preference_row.cells) |preference_cell| {
        if (preference_cell.style) |preference_style| if (preference_style.width) |preference_width| {
            if (!@import("blob_encoder").presentation_types.validStyleWidth(preference_width)) return error.InvalidPresentation;
            has_preferred_width = true;
        };
    };
    var cell_text_metrics = false;
    for (table.rows) |row| for (row.cells) |cell| if (cell.style) |style| if (style.line_height) |height| {
        if (!@import("blob_encoder").presentation_types.validCellLineHeight(height)) return error.InvalidPresentation;
        cell_text_metrics = true;
    };
    if (!@import("blob_encoder").presentation_types.validTableRowsVisibility(table)) return error.InvalidPresentation;
    const block_viewport = table.block_viewport != null or table.float_viewport != null;
    if (!@import("blob_encoder").presentation_types.validTableViewportHeaders(table.geometry, table.style,
        table.block_viewport, table.float_viewport)) return error.InvalidPresentation;
    var has_float_cells = false; for (table.rows) |row| if (row.cells.len != 0) { has_float_cells = true; break; };
    if (!@import("blob_encoder").presentation_types.validTableFloatViewportContent(table.float_viewport, table.caption.len, table.caption_blocks != null, has_float_cells)) return error.InvalidPresentation;
    var automatic_margins = false;
    if (table.style) |style| if (style.margin_values != null) {
        if (!@import("blob_encoder").presentation_types.validTableStyle(style)) return error.InvalidPresentation;
        automatic_margins = true;
    };
    var physical_edges = false;
    if (table.style) |style| if (style.border) |border| {
        if (!@import("blob_encoder").presentation_types.validBorder(border)) return error.InvalidPresentation;
        physical_edges = border == .edges or border == .resolved_edges;
    };
    for (table.rows) |row| for (row.cells) |cell| if (cell.style) |style| if (style.border) |border| {
        if (!@import("blob_encoder").presentation_types.validBorder(border)) return error.InvalidPresentation;
        physical_edges = physical_edges or border == .edges or border == .resolved_edges;
    };
    var cell_middle_alignment = false;
    for (table.rows) |row| for (row.cells) |cell| if (cell.style) |style| {
        cell_middle_alignment = cell_middle_alignment or style.vertical_align == .middle;
    };
    // Pixel cell alignment and native inline-image intrinsic geometry have no
    // terminal cell projection. Preserve every cell body/action with a notice.
    var pixel_fonts: CssPixelFontVisitor = .{};
    // This semantic fallback keeps every row/action and caption. A terminal
    // allocation is not a root CSS viewport and cannot silently select display:none.
    const unsupported_geometry = table.rows_hidden_max_width_px != null or block_viewport or minimum or physical_edges or automatic_margins or cell_text_metrics or cell_middle_alignment or @import("blob_encoder").presentation_types.inlineTableRequiresM(table) or
        try visitTableSpanListsAtDepth(table, &pixel_fonts, parent_depth);
    if (unsupported_geometry) try terminalGeometryRefusal(w, projection);
    const table_depth = parent_depth + 1;
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    terminal.initLocale();
    // A typed table surface is visible behind transparent cells. Cell paint
    // remains authoritative; graphical lengths are not terminal geometry.
    const surface: ?CellDisplayStyle = if (table.style) |style| if (canonicalRgb(style.background)) |background|
        .{ .background = background, .header = if (inherited) |value| value.header else false, .foreground = if (inherited) |value| value.foreground else null, .content_depth = if (inherited) |value| value.content_depth else 0, .caption_paint = if (inherited) |value| value.caption_paint else false }
    else inherited else inherited;
    if (render_context.stacked_tables) {
        if (has_preferred_width and !unsupported_geometry) try terminalGeometryRefusal(w, projection);
        if (projection) |p| if (p.float_flow) |flow| if (flow.capturing_float) { flow.capturing_serial_table = true; };
        return tableStackedText(w, table, color, maximum, table_depth, surface, render_context);
    }
    const padding: usize = if (table.geometry) |g| if (g.cell_padding) |v| tablePixels(v) else 1 else 1;
    const spacing: usize = if (table.geometry) |g| if (g.cell_spacing) |v| tablePixels(v) else 0 else 0;
    const border = if (table.geometry) |g| if (g.border) |v| v != 0 else true else true;
    const separator: usize = @intFromBool(border);
    const overhead = 2 * padding + separator + spacing;
    var columns_limit = maximum;
    if (!tableStyleOwnsWidth(table)) if (table.geometry) |g| if (g.width) |width| {
        const requested: ?usize = switch (width.unit) {
            .px => tablePixels(width.value),
            .percent => if (maximum) |available| available * @as(usize, width.value) / 100 else null,
        };
        if (requested) |v| columns_limit = if (maximum) |available| @min(available, v) else v;
    };
    var has_nested = false;
    const Placed = struct { source: @import("blob_encoder").presentation_types.Cell, row: usize, column: usize, colspan: usize, rowspan: usize, text: []const u8, lines: []const []const u8, natural_width: usize, wrapped: ?[]terminal.RenderRow = null, background: ?[3]u8 = null, alignments: []const BlockAlignmentPoint = &.{} };
    var cells: std.ArrayList(Placed) = .empty;
    var occupied: std.ArrayList(usize) = .empty;
    var widths: std.ArrayList(usize) = .empty;
    for (table.rows, 0..) |row, r| {
        var column: usize = 0;
        for (row.cells) |cell| {
            const colspan = @max(cell.colspan, 1);
            const rowspan = @max(cell.rowspan, 1);
            while (true) {
                while (occupied.items.len < column + colspan) {
                    try occupied.append(a, 0);
                    try widths.append(a, 3);
                }
                var free = true;
                for (occupied.items[column..][0..colspan]) |until| if (until > r) {
                    free = false;
                    break;
                };
                if (free) break;
                column += 1;
            }
            @memset(occupied.items[column..][0..colspan], r + rowspan);
            var text: std.Io.Writer.Allocating = .init(a);
            defer text.deinit();
            has_nested = has_nested or cellHasTable(cell);
            var alignments: BlockAlignments = .{ .allocator = a, .frame = &text };
            try tableCellTextProjected(&text.writer, cell, color, null, table_depth, surface, &alignments, render_context);
            const owned = try a.dupe(u8, text.written());
            var lines: std.ArrayList([]const u8) = .empty;
            var split = std.mem.splitScalar(u8, owned, '\n');
            var needed: usize = 0;
            while (split.next()) |line| {
                try lines.append(a, line);
                needed = @max(needed, terminal.cellWidth(line));
            }
            var available: usize = overhead * (colspan - 1);
            for (widths.items[column..][0..colspan]) |width| available += width;
            if (needed > available) widths.items[column + colspan - 1] += needed - available;
            try cells.append(a, .{ .source = cell, .row = r, .column = column, .colspan = colspan, .rowspan = rowspan, .text = owned, .lines = lines.items, .natural_width = needed, .alignments = alignments.points.items, .background = try terminalCellBackground(cell, render_context.dark_theme, if (surface) |value| value.background else null) });
            column += colspan;
        }
    }
    const grid_overhead = (overhead * widths.items.len + indentation + separator) -| spacing;
    const preferred_resolved = resolve: {
        if (!has_preferred_width or unsupported_geometry or has_nested or parent_depth != 0 or
            table.rows.len != 1 or table.principal_viewport != null or table.caption_viewport != null)
            break :resolve false;
        const requested = columns_limit orelse break :resolve false;
        if (requested < 8 or cells.items.len != widths.items.len) break :resolve false;
        if (table.caption_blocks) |blocks| if (contentHasTable(blocks, 0)) break :resolve false;
        if (table.style) |style| {
            if (style.width != null or style.padding != null or style.border != null or style.collapse == .collapse or
                style.margins != null or style.float_side != null or style.clear != null or style.line_height != null or
                style.vertical_align != null or style.corner_radii != null or (style.display != null and style.display != .table))
                break :resolve false;
        }
        const fill_table = if (table.geometry) |geometry| geometry.width != null else false;
        const preferred = try a.alloc(TerminalPreferredColumn, cells.items.len);
        for (cells.items, preferred) |cell, *column| column.* = .{ .has_text = cell.natural_width != 0 };
        if (!terminalPreferredColumns(table.rows[0].cells, requested -| grid_overhead, fill_table, preferred)) break :resolve false;
        for (cells.items, preferred) |cell, *column| {
            // Tab stops and indivisible clusters can exceed the candidate
            // width. Commit neither widths nor wraps until every cell fits.
            if (std.mem.indexOfScalar(u8, cell.text, '\t') != null) break :resolve false;
            if (column.width >= cell.natural_width) continue;
            const wrapped = try tableCellRows(a, cell.text, column.width);
            for (wrapped) |line| if (terminal.cellWidth(line.bytes) > column.width) break :resolve false;
            column.wrapped = wrapped;
        }
        for (cells.items, widths.items, preferred) |*cell, *width, column| {
            width.* = column.width;
            cell.wrapped = column.wrapped;
        }
        break :resolve true;
    };
    if (has_preferred_width and !unsupported_geometry and !preferred_resolved) try terminalGeometryRefusal(w, projection);
    const rich_caption: ?[]const model.Block = if (comptime @hasField(model.Table, "caption_blocks")) table.caption_blocks else null;
    if (rich_caption) |blocks| {
        if (table.caption.len != 0) return error.InvalidPresentation;
        try richCaptionText(w, blocks, color, projection, .{ .cell_style = surface, .columns = maximum, .table_depth = table_depth, .table_render = render_context, .content_depth = if (surface) |value| value.content_depth else 0, .container_budget = if (surface) |value| value.container_budget else null, .container_projected = if (surface) |value| value.container_projected else false, .container_viewport = if (surface) |value| value.container_viewport else null, .container_dark = if (surface) |value| value.container_dark else null, .container_report = if (surface) |value| value.container_report else null, .container_line_height = if (surface) |value| value.container_line_height else null, .container_alignment = if (surface) |value| value.container_alignment else null, .container_paint = .{ .foreground = if (surface) |value| value.foreground else null, .background = if (surface) |value| if (value.caption_paint) value.background else null else null } });
        if (blocks.len != 0) try w.writeByte('\n');
    } else if (table.caption.len != 0) {
        try spansTextDisplayWithPaint(w, table.caption, color, projection, false, if (surface) |value| value.background else null, if (surface) |value| value.header else false, null, .{ .foreground = if (surface) |value| value.foreground else null, .background = if (surface) |value| if (value.caption_paint) value.background else null else null });
        try w.writeByte('\n');
    }
    if (!preferred_resolved and !tableStyleOwnsWidth(table)) if (table.geometry) |g| if (g.width != null and columns_limit != null and widths.items.len != 0) {
        var natural = grid_overhead;
        for (widths.items) |width| natural += width;
        if (columns_limit.? > natural) widths.items[widths.items.len - 1] += columns_limit.? - natural;
    };
    // The terminal body is at least 36 cells at its supported 40-column size.
    // Keep the natural grid byte-for-byte when it fits, and the CLI unbounded.
    if (!preferred_resolved) if (columns_limit) |requested| {
        var columns = @max(requested, 8);
        var natural = grid_overhead;
        for (widths.items) |width| natural += width;
        if (natural > columns and widths.items.len != 0) {
            const natural_widths = try a.dupe(usize, widths.items);
            const captured_float = if (projection) |p| if (p.float_flow) |flow| flow.capturing_float else false else false;
            const readable_float = captured_float and maximum != null and columns < maximum.? and
                !tableStyleOwnsWidth(table) and
                (if (table.geometry) |g| g.width != null else false) and
                (if (table.style) |style| style.float_side != null else false);
            var stack = false;
            while (true) {
                const budget = columns -| grid_overhead;
                if (budget < (if (has_nested) @as(usize, 8) else 2) * widths.items.len) {
                    stack = true;
                    break;
                }
                const share = budget / widths.items.len;
                var left = budget;
                for (widths.items, natural_widths) |*width, original| {
                    width.* = @min(original, share);
                    left -= width.*;
                }
                for (widths.items, natural_widths) |*width, original| {
                    const extra = @min(left, original - width.*);
                    width.* += extra;
                    left -= extra;
                }
                if (!readable_float) break;
                // A terminal float should not turn labels into two-cell strips.
                // This is a display-cell readability cap, not a CSS minimum.
                const readable_cell_columns = 8;
                const readable = for (cells.items) |cell| {
                    var allocated = overhead * (cell.colspan - 1);
                    for (widths.items[cell.column..][0..cell.colspan]) |part| allocated += part;
                    if (allocated < @min(cell.natural_width, readable_cell_columns)) break false;
                } else true;
                if (readable) break;
                if (columns == maximum.?) {
                    stack = true;
                    break;
                }
                columns = maximum.?;
                projection.?.float_flow.?.capturing_serial_table = true;
            }
            if (stack) {
                // The grid is too cramped. Stack owned cells with explicit
                // row/column/span identity instead.
                // These serial labels/cells are no longer a floating rectangle.
                if (projection) |p| if (p.float_flow) |flow| if (flow.capturing_float) { flow.capturing_serial_table = true; };
                // Once cells are stacked, the percentage/fixed grid width no
                // longer buys a second column. Use the available serial width.
                const stacked_columns = @max(columns, maximum orelse columns);
                const width = stacked_columns -| (indentation + 4);
                const shared_stack = has_nested and tableRenderContextIndependent(surface) and tableWidthIndependent(table, parent_depth, true);
                var child_render = render_context;
                child_render.stacked_tables = shared_stack;
                const labels = if (!has_nested and parent_depth == 0) try stackedColumnLabels(a, table, stacked_columns -| indentation) else &.{};
                var named: std.Io.Writer.Allocating = .init(a);
                defer named.deinit();
                for (cells.items) |cell| {
                    if (cell.row != 0 and cell.column < labels.len and labels[cell.column].len != 0) {
                        named.clearRetainingCapacity();
                        try named.writer.print("Row {d}, column {d} ({s})", .{ cell.row + 1, cell.column + 1, labels[cell.column] });
                        if (terminal.cellWidth(named.written()) <= stacked_columns -| indentation) {
                            try w.splatByteAll(' ', indentation);
                            try w.writeAll(named.written());
                            try w.writeByte('\n');
                        } else try boundedTableLabel(w, a, named.written(), stacked_columns, indentation);
                    } else if (shared_stack) {
                        var label: std.Io.Writer.Allocating = .init(a);
                        defer label.deinit();
                        try tableCellLabel(&label.writer, table_depth, cell.row, cell.column, cell.colspan, cell.rowspan);
                        try boundedTableLabel(w, a, label.written(), stacked_columns, indentation);
                    } else {
                        try w.splatByteAll(' ', indentation);
                        try w.print("Row {d}, column {d}", .{ cell.row + 1, cell.column + 1 });
                        if (cell.colspan != 1 or cell.rowspan != 1) try w.print(" (span {d} x {d})", .{ cell.colspan, cell.rowspan });
                        try w.writeByte('\n');
                    }
                    var nested_text: std.Io.Writer.Allocating = .init(a);
                    defer nested_text.deinit();
                    var alignments: BlockAlignments = .{ .allocator = a, .frame = &nested_text };
                    try tableCellTextProjected(&nested_text.writer, cell.source, color, width, table_depth, surface, &alignments, child_render);
                    const wrapped = try tableCellRows(a, nested_text.written(), width);
                    for (wrapped) |line| {
                        try w.splatByteAll(' ', indentation);
                        try w.writeAll("│");
                        try tableWrappedAlignedLine(w, line, width, color, cell.background, 1, cellProjectedLeading(cell.source, line, width, nested_text.written(), alignments.points.items));
                        try w.writeAll("│\n");
                    }
                }
                if (shared_stack) {
                    var label: std.Io.Writer.Allocating = .init(a);
                    defer label.deinit();
                    try label.writer.print("end table depth {d}", .{table_depth});
                    try boundedTableLabel(w, a, label.written(), stacked_columns, indentation);
                }
                try w.writeByte('\n');
                return;
            }
            for (cells.items) |*cell| {
                var width: usize = overhead * (cell.colspan - 1);
                for (widths.items[cell.column..][0..cell.colspan]) |part| width += part;
                if (!cellHasTable(cell.source)) cell.wrapped = try tableCellRows(a, cell.text, width);
            }
        }
    };
    // A child percentage is relative to its owning cell even when the outer
    // natural grid already fits. Render after final column allocation; never
    // use the viewport as a substitute for the parent cell content budget.
    for (cells.items) |*cell| if (cellHasTable(cell.source)) {
        var width = overhead * (cell.colspan - 1);
        for (widths.items[cell.column..][0..cell.colspan]) |part| width += part;
        if (width < cell.natural_width or !tableRenderContextIndependent(surface) or
            !tableCellWidthIndependent(cell.source, table_depth, false)) {
            var nested_text: std.Io.Writer.Allocating = .init(a);
            defer nested_text.deinit();
            var alignments: BlockAlignments = .{ .allocator = a, .frame = &nested_text };
            try tableCellTextProjected(&nested_text.writer, cell.source, color, width, table_depth, surface, &alignments, render_context);
            cell.text = try a.dupe(u8, nested_text.written());
            cell.alignments = alignments.points.items;
        }
        // Keep the same final wrapping/style-carry path even when bytes are reused.
        cell.wrapped = try tableCellRows(a, cell.text, width);
    };
    const active = try a.alloc(?usize, widths.items.len);
    @memset(active, null);
    var cursor: usize = 0;
    for (0..table.rows.len) |r| {
        for (active) |*owner| if (owner.*) |index| {
            if (cells.items[index].row + cells.items[index].rowspan <= r) owner.* = null;
        };
        var height: usize = 1;
        while (cursor < cells.items.len and cells.items[cursor].row == r) : (cursor += 1) {
            const cell = cells.items[cursor];
            @memset(active[cell.column..][0..cell.colspan], cursor);
            height = @max(height, if (cell.wrapped) |wrapped| wrapped.len else cell.lines.len);
        }
        for (0..height) |line_index| {
            try w.splatByteAll(' ', indentation);
            if (border) try w.writeAll("│");
            var column: usize = 0;
            while (column < widths.items.len) {
                var span: usize = 1;
                var line: []const u8 = "";
                var wrapped_line: ?terminal.RenderRow = null;
                var background: ?[3]u8 = null;
                var source: ?@import("blob_encoder").presentation_types.Cell = null;
                if (active[column]) |index| {
                    const cell = cells.items[index];
                    source = cell.source;
                    span = cell.colspan;
                    background = cell.background;
                    if (cell.row == r) {
                        if (cell.wrapped) |wrapped| {
                            if (line_index < wrapped.len) wrapped_line = wrapped[line_index];
                        } else if (line_index < cell.lines.len) line = cell.lines[line_index];
                    }
                }
                var width: usize = overhead * (span - 1);
                for (widths.items[column..][0..span]) |part| width += part;
                const rendered_line = wrapped_line orelse terminal.RenderRow{ .bytes = line, .carry = .{} };
                try tableWrappedAlignedLine(w, rendered_line, width, color, background, padding, if (source) |cell| cellProjectedLeading(cell, rendered_line, width, cells.items[active[column].?].text, cells.items[active[column].?].alignments) else 0);
                column += span;
                if (border) try w.writeAll("│");
                if (column == widths.items.len) try w.writeByte('\n') else try w.splatByteAll(' ', spacing);
            }
        }
    }
    try w.writeByte('\n');
}

fn colorSwatchRgb(block: model.Block) ?[3]u8 {
    if (block.kind != .table or block.table == null) return null;
    const feature = block.feature orelse return null;
    if (!std.mem.eql(u8, feature.kind, "color_swatch") or feature.language.len != 0 or
        !std.mem.eql(u8, feature.tail_kind, "none") or feature.tail.len != 0) return null;
    return canonicalRgb(feature.data);
}

// Figure layout is a native-reader concern. The terminal consumes the same
// complete image occurrence or missing-file label before its caption, without inventing float geometry
// or flattening image/map actions into caption text. An H-only model has no
// figure values; a J model's present figure is never silently discarded.
fn figureContentSpan(block: model.Block) ?model.Span {
    if (comptime @hasField(model.Block, "figure")) {
        if (block.figure) |figure| return figure.content.span();
    }
    return null;
}

// Project only representable caption container paint into ANSI text. Null
// fallback means the existing terminal reader palette; it is not authored RGB.
// Native-theme cuts inherited RGB. Transparent backgrounds expose the resolved
// frame, then the inherited cell surface only when the frame is transparent.
fn figureCaptionPaint(block: model.Block, inherited_background: ?[3]u8) !SpanContainerPaint {
    if (comptime @hasField(model.Block, "figure")) if (block.figure) |figure| return figureValueCaptionPaint(figure, inherited_background);
    return error.InvalidPresentation;
}
fn figureValueCaptionPaint(figure: anytype, inherited_background: ?[3]u8) !SpanContainerPaint {
        {
            const T = @import("blob_encoder").presentation_types;
            if (!T.validFigureColor(figure.caption_foreground) or !T.validFigureColor(figure.caption_background) or !T.validFigureColor(figure.frame_background))
                return error.InvalidPresentation;
            const foreground: ?[3]u8 = if (figure.caption_foreground.kind == .rgb) canonicalRgb(figure.caption_foreground.value) else null;
            const background: ?[3]u8 = switch (figure.caption_background.kind) {
                .rgb => canonicalRgb(figure.caption_background.value),
                .native_theme => null,
                .transparent => switch (figure.frame_background.kind) {
                    .rgb => canonicalRgb(figure.frame_background.value),
                    .native_theme => null,
                    .transparent => inherited_background,
                },
            };
            // Zero-alpha ink is retained in data and logical text; terminals do
            // not model alpha glyph coverage. Explicit child RGB still wins.
            return .{ .foreground = foreground, .background = background };
        }
}

// Rich caption blocks keep their own internal structure. Only the final block
// renderer terminator is removed when embedding this fragment in its owner.
fn richCaptionText(w: *std.Io.Writer, blocks: []const model.Block, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext) anyerror!void {
    if (context.content_depth >= 16) return error.InvalidPresentation;
    var child = context;
    child.container_child_flow = false;
    child.content_depth += 1;
    if (child.cell_style) |*style| style.content_depth = child.content_depth;
    var rendered: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
    defer rendered.deinit();
    // This logical fragment does not manufacture independent poem coordinates.
    // Borrow only the synchronous refusal sink across this staged caption.
    if (child.container_report == null) {
        if (projection) |parent| child.container_report = parent.geometry_report orelse parent.float_flow;
    }
    try blocksTextInContext(&rendered.writer, blocks, color, null, child);
    var end = rendered.written().len;
    if (end != 0 and rendered.written()[end - 1] == '\n') end -= 1;
    if (blocks.len != 0 and (blocks[blocks.len - 1].kind == .paragraph or blocks[blocks.len - 1].kind == .quotation) and end != 0 and rendered.written()[end - 1] == '\n') end -= 1;
    try w.writeAll(rendered.written()[0..end]);
}
fn figureTableCaptionRefusal(w: *std.Io.Writer, projection: ?*PoemProjection, context: BlockDisplayContext) !void {
    if (projection) |parent| if (parent.geometry_report != null or parent.float_flow != null)
        return terminalGeometryRefusal(w, projection);
    if (context.container_report) |report| {
        try appendProjectionFallback(report);
    } else if (context.cell_style) |style| if (style.container_report) |report| {
        try appendProjectionFallback(report);
    };
    try terminalGeometryRefusal(w, null);
}
fn videoFigureLead(w: *std.Io.Writer, figure: @import("blob_encoder").presentation_types.Figure) !void {
    if (!@import("blob_encoder").presentation_types.validFigure(figure)) return error.InvalidPresentation;
    if (figure.content.video.screen_max_width != null or figure.content.video.layout != null) return error.UnsupportedVideoGeometry;
    try w.writeAll("[video clip] ");
    try terminalText(w, figure.content.video.action.text);
}

fn figureText(w: *std.Io.Writer, figure: anytype, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext, ordinary: bool) anyerror!void {
    // The terminal preserves every semantic child/action but has no table
    // caption border, cyclic image-cap or generated-float pixel projection.
    if (comptime @hasField(@TypeOf(figure), "table_caption_layout")) if (figure.table_caption_layout != null) {
        if (!@import("blob_encoder").presentation_types.validFigure(figure)) return error.InvalidPresentation;
        try figureTableCaptionRefusal(w, projection, context);
    };
    if (comptime @hasField(@TypeOf(figure), "block_media_layout")) if (figure.block_media_layout != null) {
        if (!@import("blob_encoder").presentation_types.validFigure(figure)) return error.InvalidPresentation;
        try figureTableCaptionRefusal(w, projection, context);
    };
    const style = context.cell_style orelse CellDisplayStyle{};
    if (figure.content == .video) try videoFigureLead(w, figure) else
        try spansTextDisplayWithPaint(w, &.{figure.content.span()}, color, projection, false, style.background, style.header, null,
            spanPaintWithReport(null, context.container_report orelse style.container_report));
    const paint = spanPaintWithReport(try figureValueCaptionPaint(figure, style.background), context.container_report orelse style.container_report);
    if (figure.caption_blocks) |blocks| {
        if (figure.caption.len != 0) return error.InvalidPresentation;
        if (blocks.len != 0) try w.writeByte(' ');
        var caption_context = context;
        caption_context.container_line_height = .{ .length = figure.caption_line_height };
        caption_context.container_alignment = figure.caption_text_align orelse context.container_alignment;
        caption_context.container_paint = paint;
        caption_context.cell_style = .{ .background = paint.background, .foreground = paint.foreground, .header = style.header, .caption_paint = true };
        caption_context.alignments = null;
        // Caption alignment is data-preserved; no physical float projection.
        try richCaptionText(w, blocks, color, projection, caption_context);
    } else {
        const present = try spansPresent(figure.caption);
        if (present) try w.writeByte(' ');
        try spansTextDisplayWithPaint(w, figure.caption, color, projection, ordinary, null, style.header, null, paint);
    }
}
fn flowText(w: *std.Io.Writer, parts: anytype, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext, paragraph: bool) anyerror!void {
    if (context.content_depth >= 16) return error.InvalidPresentation;
    var child = context;
    child.content_depth += 1;
    var state: SpanDisplayState = .{};
    try flowPartsText(w, parts, color, projection, child, paragraph, &state);
}
fn flowPartsText(w: *std.Io.Writer, parts: anytype, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext, paragraph: bool, state: *SpanDisplayState) anyerror!void {
    const T = @import("blob_encoder").presentation_types;
    const style = context.cell_style orelse CellDisplayStyle{};
    for (parts) |part| {
        if (!T.validFlowPart(part)) return error.InvalidPresentation;
        switch (part.kind) {
            .@"inline" => try spansTextDisplayWithState(w, part.spans, color, projection, paragraph, style.background, style.header, null, spanPaintWithReport(context.container_paint orelse .{ .foreground = style.foreground }, context.container_report orelse style.container_report), state),
            .figure => {
                try figureText(w, part.figure.?, color, projection, context, paragraph);
                state.* = .{};
            },
            .scope => {
                if (context.content_depth >= 16) return error.InvalidPresentation;
                const scope = part.scope.?;
                var child = context;
                child.content_depth += 1;
                try scopeText(w, scope, color, projection, child, paragraph, state);
            },
        }
    }
}

fn scopeText(w: *std.Io.Writer, scope: anytype, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext, paragraph: bool, state: *SpanDisplayState) anyerror!void {
    const allocator = if (projection) |parent| parent.allocator else std.heap.smp_allocator;
    var rendered: std.Io.Writer.Allocating = .init(allocator);
    defer rendered.deinit();
    var metadata: std.ArrayList(terminal.PoemLine) = .empty;
    defer metadata.deinit(allocator);
    var local_projection: PoemProjection = .{ .frame = &rendered, .allocator = allocator, .lines = &metadata, .table_columns = if (projection) |parent| parent.table_columns else null };
    try flowPartsText(&rendered.writer, scope.parts, color, if (projection != null) &local_projection else null, context, paragraph, state);
    // Each real LF starts a new UBA paragraph. Close/reopen this same compiled
    // scope, without changing source separators or claiming terminal bidi support.
    // Nested scope fragments have already closed their inner controls at each LF.
    const prefix: []const u8 = if (scope.mode == .isolate_override)
        (if (scope.resolved_direction == .rtl) "\u{2067}\u{202e}" else "\u{2066}\u{202d}")
    else if (scope.resolved_direction == .rtl) "\u{2067}" else "\u{2066}";
    const suffix: []const u8 = if (scope.mode == .isolate_override) "\u{202c}\u{2069}" else "\u{2069}";
    var source_start: usize = 0;
    var metadata_index: usize = 0;
    var first = true;
    var lines = std.mem.splitScalar(u8, rendered.written(), '\n');
    while (lines.next()) |line| {
        const current = if (projection) |parent| parent.frame.written() else "";
        const line_start = if (projection != null) if (std.mem.lastIndexOfScalar(u8, current, '\n')) |at| at + 1 else 0 else 0;
        const earlier = if (first and projection != null) current[line_start..] else "";
        // Record byte offsets include writer-owned controls; their cells are zero.
        while (metadata_index < metadata.items.len and metadata.items[metadata_index].offset == source_start) : (metadata_index += 1) {
            if (projection) |parent| {
                var point = metadata.items[metadata_index];
                point.offset = line_start;
                point.lead_bytes += earlier.len + prefix.len;
                point.lead_cells += terminal.cellWidth(earlier);
                point.continuation_left += terminal.cellWidth(earlier);
                if (parent.lines.items.len != 0 and parent.lines.items[parent.lines.items.len - 1].offset == point.offset) {
                    const previous = &parent.lines.items[parent.lines.items.len - 1];
                    if (previous.left != point.left or previous.right != point.right) {
                        previous.left = 0; previous.right = 0; previous.continuation_left = point.lead_cells;
                    }
                } else try parent.lines.append(parent.allocator, point);
            }
        }
        try w.writeAll(prefix);
        try w.writeAll(line);
        try w.writeAll(suffix);
        source_start += line.len;
        if (source_start < rendered.written().len) { try w.writeByte('\n'); source_start += 1; }
        first = false;
    }
    if (metadata_index != metadata.items.len) return error.InvalidPresentation;
}

fn blockFlowText(w: *std.Io.Writer, block: model.Block, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext) anyerror!bool {
    if (comptime @hasField(model.Block, "flow")) if (block.flow) |parts| {
        try flowText(w, parts, color, projection, context, block.kind == .paragraph or block.kind == .definition);
        return true;
    };
    return false;
}

fn blocksText(w: *std.Io.Writer, blocks: []const model.Block, color: bool) !void {
    return blocksTextProjected(w, blocks, color, null);
}
fn blocksTextProjected(w: *std.Io.Writer, blocks: []const model.Block, color: bool, projection: ?*PoemProjection) anyerror!void {
    return blocksTextInContext(w, blocks, color, projection, .{ .columns = if (projection) |value| value.table_columns else null });
}
fn listTableText(w: *std.Io.Writer, block: model.Block, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var marker: std.Io.Writer.Allocating = .init(a);
    if (block.number.len != 0) {
        try terminalText(&marker.writer, block.number);
        try marker.writer.writeAll(". ");
    } else try marker.writer.writeAll("• ");
    const indent = @as(usize, @min(block.depth, 12)) * 2;
    const prefix_cells = indent + terminal.cellWidth(marker.written());
    const available: ?usize = if (context.columns) |columns| columns -| prefix_cells else null;
    var rendered: std.Io.Writer.Allocating = .init(a);
    var metadata: std.ArrayList(terminal.PoemLine) = .empty;
    var local: PoemProjection = .{ .frame = &rendered, .allocator = a, .lines = &metadata, .table_columns = available,
        .geometry_report = if (projection) |parent| parent.geometry_report orelse parent.float_flow else null,
        .disclosures = if (context.disclosure_body != null) (if (projection) |parent| parent.disclosures else null) else null,
        .disclosure_allocator = if (context.disclosure_body != null) (if (projection) |parent| parent.disclosure_allocator else null) else null };
    var inherited_style = context.cell_style;
    if (context.content_depth != 0 or context.container_budget != null) {
        if (inherited_style == null) inherited_style = .{};
        inherited_style.?.content_depth = context.content_depth;
        inherited_style.?.container_budget = context.container_budget;
        inherited_style.?.container_projected = context.container_projected;
        inherited_style.?.container_viewport = context.container_viewport;
        inherited_style.?.container_dark = context.container_dark;
        inherited_style.?.container_report = context.container_report;
        inherited_style.?.container_line_height = context.container_line_height;
        inherited_style.?.container_alignment = context.container_alignment;
    }
    var control_index = if (local.disclosures) |state| state.visible.items.len else 0;
    if (context.disclosure_body) |body| {
        try disclosureTableText(&local, body.captions, block.table.?, color, body.path);
    } else try tableTextWidthInContextIndented(&rendered.writer, block.table.?, color, if (projection != null) &local else null, available, context.table_depth, inherited_style, 0, context.table_render);
    // The marker belongs to this item, not to every table continuation or row.
    // Prefix the finished grid so captions, stacked cells and wrapped rows keep
    // their geometry, while projection offsets still refer to the final buffer.
    var lines = std.mem.splitScalar(u8, rendered.written(), '\n');
    var source_offset: usize = 0;
    var metadata_index: usize = 0;
    var first = true;
    while (lines.next()) |line| {
        if (source_offset == rendered.written().len) break;
        const leading = if (first or line.len != 0) prefix_cells else 0;
        if (projection) |parent| {
            if (local.disclosures) |state| {
                const destination = parent.frame.written().len + (if (first) indent + marker.written().len else leading);
                while (control_index < state.visible.items.len and state.visible.items[control_index].offset <= source_offset + line.len) : (control_index += 1) {
                    if (state.visible.items[control_index].offset < source_offset) return error.InvalidPresentation;
                    state.visible.items[control_index].offset = destination + state.visible.items[control_index].offset - source_offset;
                }
            }
            while (metadata_index < metadata.items.len and metadata.items[metadata_index].offset < source_offset) metadata_index += 1;
            const has_point = metadata_index < metadata.items.len and metadata.items[metadata_index].offset == source_offset;
            var point: terminal.PoemLine = if (has_point) metadata.items[metadata_index] else .{ .offset = 0 };
            if (has_point) metadata_index += 1;
            if (first or line.len != 0 or has_point) {
                point.offset = parent.frame.written().len;
                point.lead_bytes += if (first) indent + marker.written().len else leading;
                point.lead_cells += leading;
                point.continuation_left += leading;
                try parent.lines.append(parent.allocator, point);
            }
        }
        if (first) {
            try w.splatByteAll(' ', indent);
            try w.writeAll(marker.written());
        } else try w.splatByteAll(' ', leading);
        try w.writeAll(line);
        source_offset += line.len;
        if (source_offset < rendered.written().len) {
            try w.writeByte('\n');
            source_offset += 1;
        }
        first = false;
    }
}
fn alignedBlockText(w: *std.Io.Writer, block: model.Block, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    var metadata: std.ArrayList(terminal.PoemLine) = .empty;
    var local_projection: PoemProjection = .{ .frame = &rendered, .allocator = a, .lines = &metadata, .table_columns = context.columns,
        .geometry_report = if (projection) |parent| parent.geometry_report orelse parent.float_flow else null };
    var local_context = context;
    local_context.alignment_suppressed = true;
    try blocksTextInContext(&rendered.writer, &.{block}, color, if (projection != null) &local_projection else null, local_context);
    const columns = context.columns.?;
    const rows = try terminal.wrapStyledProjected(a, rendered.written(), columns, metadata.items);
    for (rows, 0..) |row, index| {
        const visible = terminal.cellWidth(row.bytes);
        const leading = if (visible == 0) 0 else row.left + alignmentLeading(block.text_align, row, columns -| (row.left + row.right));
        if (projection) |parent| {
            if (row.bytes.len != 0 or index + 1 < rows.len) {
                // Prefix spaces belong to this buffered row, never semantic spans.
                try parent.lines.append(parent.allocator, .{ .offset = parent.frame.written().len, .lead_bytes = leading, .lead_cells = leading, .right = row.right });
            }
        }
        if (color and leading != 0) try w.writeAll("\x1b[0m");
        try w.splatByteAll(' ', leading);
        if (color) try row.carry.write(w);
        try w.writeAll(row.bytes);
        if (index + 1 < rows.len) try w.writeByte('\n');
    }
}
// Terminal lengths are a projection: 8 CSS px per column, 16 px per row,
// and normal-body em is two columns or one row. No graphical pixel fidelity.
fn containerCells(value: anytype, vertical: bool) !usize {
    if (!std.math.isFinite(value.value) or value.value < 0) return error.InvalidPresentation;
    const cells = @ceil(@as(f64, value.value) * (if (value.unit == .em) (if (vertical) @as(f64, 1) else 2) else (if (vertical) @as(f64, 1.0 / 16.0) else 1.0 / 8.0)));
    if (cells > 4 * 1024 * 1024) return error.UnsupportedTerminalGeometry;
    return @intFromFloat(cells);
}
fn containerWidth(value: anytype, columns: usize) !usize {
    const cells = @ceil(@as(f64, value.value) * switch (value.unit) {
        .px => @as(f64, 1.0 / 8.0),
        .em => @as(f64, 2),
        .percent => @as(f64, @floatFromInt(columns)) / 100.0,
    });
    if (!std.math.isFinite(cells) or cells < 0) return error.InvalidPresentation;
    if (cells > 4 * 1024 * 1024) return error.UnsupportedTerminalGeometry;
    return @intFromFloat(cells);
}
fn containerValidBlock(block: model.Block) bool {
    const T = @import("blob_encoder").presentation_types;
    return block.container != null and T.validContainerContext(block) and T.validContainerHeader(block.container.?);
}
fn containerNarrowFallback(w: *std.Io.Writer, blocks: []const model.Block, color: bool, projection: *PoemProjection, child: BlockDisplayContext) anyerror!void {
    const flow = projection.float_flow orelse return error.UnsupportedTerminalGeometry;
    try appendProjectionFallback(flow);
    return blocksTextInContext(w, blocks, color, projection, child);
}
// Typed terminal projection helpers. Geometry is quantized at 8 CSS px/column
// and 16 CSS px/row; this is not a graphical/pixel-equivalence claim.
const ContainerTypes = @import("blob_encoder").presentation_types;
const ContainerInsets = struct { top: usize = 0, right: usize = 0, bottom: usize = 0, left: usize = 0 };

fn terminalColumnLength(value: ContainerTypes.StyleLength) f64 {
    return @as(f64, value.value) * (if (value.unit == .em) @as(f64, 2) else 0.125);
}

fn terminalColumnContentUpper(style: ContainerTypes.ContainerStyle, viewport: usize) f64 {
    // Ancestor insets may already have been rounded up in the local terminal
    // width. Bound ordinary flow from the root using exact owner extents.
    const root = @as(f64, @floatFromInt(viewport));
    const margins = if (style.margins) |e| terminalColumnLength(e.left) + terminalColumnLength(e.right) else 0;
    const padding = if (style.padding) |e| terminalColumnLength(e.left) + terminalColumnLength(e.right) else 0;
    var upper = root - margins - padding;
    inline for (.{ style.width, style.max_width }) |bound| {
        if (bound) |size| if (size == .length) {
            const length = size.length;
            const cap = @as(f64, length.value) * switch (length.unit) {
                .px => @as(f64, 0.125),
                .em => @as(f64, 2),
                .percent => root / 100,
            };
            upper = @min(upper, if (style.box_sizing == .border_box) cap - padding else cap);
        };
    }
    return @max(0, upper);
}

fn terminalOneColumn(spec: ContainerTypes.ContainerColumns, content_upper: f64) bool {
    const preferred = spec.width orelse return false;
    if (spec.count != null or preferred.value <= 0) return false;
    // Auto count has room for a second column at 2 * width + gap.
    return content_upper < 2 * terminalColumnLength(preferred) + terminalColumnLength(spec.gap);
}

fn containerResolvedStyle(input: ContainerTypes.ContainerStyle, viewport: usize) !ContainerTypes.ContainerStyle {
    if (!ContainerTypes.validContainerStyle(input)) return error.InvalidPresentation;
    // A terminal cannot reproduce variable font struts, fixed-height visible
    // overflow, or an interactive scroll BFC using its existing row renderer.
    if (input.columns) |spec| if (spec.count != null or spec.width == null) return error.UnsupportedTerminalGeometry;
    if (ContainerTypes.containerStyleRequiresPositionedCapability(input) or ContainerTypes.containerStyleRequiresMForMargins(input) or input.positioning != null or input.font_family != null or input.owner_font_scale != null or input.height != null or input.min_height != null or
        (input.border != null and input.border.? == .edges) or input.overflow == .auto or input.overflow == .hidden)
        return error.UnsupportedTerminalGeometry;
    var result = input;
    // Keep the existing 8CSSpx/column projection and the ROOT viewport. Shared
    // ordered resolution merges only present declarations; none/auto/0 survive.
    const selected = try ContainerTypes.resolveContainerScreen(input, @as(f64, @floatFromInt(viewport)) * 8);
    if (selected) |screen| {
        // Auto margins require used-width allocation, not a numeric cast or
        // centering shortcut. Fixed screen margins share that explicit limit.
        if (screen.margins != null) return error.UnsupportedTerminalGeometry;
        if (screen.width) |value| result.width = value;
        if (screen.max_width) |value| result.max_width = value;
        if (screen.box_sizing) |value| result.box_sizing = value;
        if (screen.line_height) |value| result.line_height = value;
        if (screen.float_side) |value| result.float_side = switch (value) { .none => null, .left => .left, .right => .right };
        if (screen.clear) |value| result.clear = value;
        if (screen.layout) |value| result.layout = value;
    }
    result.screen_max_width = null;
    return result;
}
const terminal_geometry_notice = "[layout unavailable; showing complete text]\n";
fn terminalGeometryRefusal(w: *std.Io.Writer, projection: ?*PoemProjection) !void {
    if (projection) |p| {
        if (p.geometry_report) |flow| {
            try appendProjectionFallback(flow);
        } else if (p.float_flow != null) {
            try containerReport(p);
        }
    }
    try w.writeAll(terminal_geometry_notice);
}
fn containerUnboundedGeometryUnavailable(input: ContainerTypes.ContainerStyle) bool {
    if (ContainerTypes.containerStyleRequiresPositionedCapability(input) or ContainerTypes.containerStyleRequiresMForMargins(input) or input.positioning != null or input.columns != null or input.font_family != null or input.owner_font_scale != null or input.height != null or input.min_height != null or
        (input.border != null and input.border.? == .edges) or input.overflow == .auto or input.overflow == .hidden) return true;
    if (input.screen_max_width) |screen| return screen.float_side != null or screen.margins != null or
        screen.clear != null or screen.layout != null or screen.following_rules.len != 0;
    return false;
}
fn containerSemanticFallback(w: *std.Io.Writer, box: ContainerTypes.Container, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext) anyerror!void {
    try terminalGeometryRefusal(w, projection);
    var plain = context;
    plain.container_projected = false;
    // Preserve only the synchronous refusal sink; no nested geometry is granted.
    plain.container_report = if (projection) |p| p.geometry_report orelse p.float_flow orelse context.container_report else context.container_report;
    plain.container_line_height = null;
    plain.container_flex_item = false;
    // Reuse ordered text, retaining complete nested text/actions without
    // manufacturing pixel heights, clipping to the owner, or a second renderer.
    return blocksTextInContext(w, box.blocks, color, null, plain);
}
fn containerReport(projection: *PoemProjection) !void {
    const flow = projection.float_flow orelse return error.UnsupportedTerminalGeometry;
    try appendProjectionFallback(flow);
}
fn appendProjectionFallback(flow: *FloatProjection) !void {
    if (flow.capturing) {
        flow.captured_fallbacks += 1;
        return;
    }
    const at = flow.frame.written().len;
    try flow.events.append(flow.allocator, .{ .kind = .projection_fallback, .start = at, .end = at });
}
fn containerCharge(context: BlockDisplayContext, columns: usize, rows: usize) !void {
    const budget = context.container_budget orelse return error.InvalidPresentation;
    if (columns != 0 and rows > budget.* / columns) return error.UnsupportedTerminalGeometry;
    budget.* -= columns * rows;
}
fn containerRgb(value: ContainerTypes.ContainerColor, dark: ?bool) !?[3]u8 {
    return switch (value) {
        .transparent => null,
        .rgb => |raw| canonicalRgb(raw) orelse return error.InvalidPresentation,
        .light_dark => |pair| canonicalRgb(if (dark orelse return error.UnsupportedTerminalTheme) pair.dark else pair.light) orelse return error.InvalidPresentation,
    };
}
fn containerBackground(w: *std.Io.Writer, rgb: ?[3]u8, color: bool) !void {
    if (color) {
        try w.writeAll("\x1b[0m");
        if (rgb) |v| try w.print("\x1b[48;2;{d};{d};{d}m", .{ v[0], v[1], v[2] });
    }
}
fn containerRule(w: *std.Io.Writer, width: usize, border: ?[3]u8, background: ?[3]u8, color: bool, left: usize, right: usize) !void {
    return terminalDisclosureGeometryRule(w, width, border, background, color, left, right, '-');
}
fn terminalDisclosureGeometryRule(w: *std.Io.Writer, width: usize, border: ?[3]u8, background: ?[3]u8, color: bool, left: usize, right: usize, glyph: u8) !void {
    if (color) try w.writeAll("\x1b[0m");
    try w.splatByteAll(' ', left);
    try containerBackground(w, background, color);
    if (color) if (border) |v| try w.print("\x1b[38;2;{d};{d};{d}m", .{ v[0], v[1], v[2] });
    try w.splatByteAll(if (border != null) glyph else ' ', width);
    if (color) try w.writeAll("\x1b[0m");
    try w.splatByteAll(' ', right);
    try w.writeByte('\n');
}
fn containerRowsWidth(rows: []const terminal.RenderRow) usize {
    var width: usize = 0;
    for (rows) |row| width = @max(width, row.left + terminal.cellWidth(row.bytes) + row.right);
    return width;
}
fn containerWriteUnclipped(w: *std.Io.Writer, row: terminal.RenderRow, width: usize) !void {
    if (row.left + terminal.cellWidth(row.bytes) + row.right > width) return error.UnsupportedTerminalGeometry;
    try w.splatByteAll(' ', row.left);
    try row.carry.write(w);
    // Row bytes already came from the ordinary data-only terminal wrapper. Do
    // not call a clipping writer: even an indivisible wide grapheme survives.
    try w.writeAll(row.bytes);
}
fn containerUniformScale(block: model.Block) ?f32 {
    if (block.table != null or block.figure != null or block.flow != null or block.container != null) return null;
    var scale: ?f32 = null;
    for (block.spans) |span| {
        if (span.ruby != null or span.inline_padding_group != null or span.inline_action_group != null or RubyTypes.spanHasInlineBoxGroup(span) or span.font_scale_basis == .css_px) return null;
        if (span.inputbox_create == null and span.text.len == 0 and span.trail.len == 0) continue;
        const value = span.font_scale orelse 1;
        if (!std.math.isFinite(value) or value <= 0) return null;
        if (scale) |previous| { if (previous != value) return null; } else scale = value;
    }
    return scale orelse 1;
}
fn containerLineRows(value: ContainerTypes.ContainerLineHeight, scale: f32) !usize {
    const rows: f64 = switch (value) {
        .normal => return 1,
        .multiplier => |factor| @as(f64, factor) * @as(f64, scale),
        .length => |length| @as(f64, length.value) * (if (length.unit == .em) @as(f64, 1) else 1.0 / 16.0),
    };
    // Terminal glyph rows cannot overlap. Refuse this projection rather than
    // changing an authored zero/subrow line-height to normal silently.
    if (!std.math.isFinite(rows) or rows < 1 or rows > 4 * 1024 * 1024) return error.UnsupportedTerminalGeometry;
    return @intFromFloat(@ceil(rows));
}
fn containerLeafText(w: *std.Io.Writer, block: model.Block, color: bool, parent: *PoemProjection, context: BlockDisplayContext) anyerror!void {
    var child = context;
    child.container_line_height = null;
    const height = context.container_line_height orelse return blocksTextInContext(w, &.{block}, color, parent, child);
    if (height == .normal) return blocksTextInContext(w, &.{block}, color, parent, child);
    const scale = containerUniformScale(block) orelse {
        try containerReport(parent);
        return blocksTextInContext(w, &.{block}, color, parent, child);
    };
    const spacing = containerLineRows(height, scale) catch |err| switch (err) {
        error.UnsupportedTerminalGeometry => { try containerReport(parent); return blocksTextInContext(w, &.{block}, color, parent, child); },
    };
    if (spacing == 1) return blocksTextInContext(w, &.{block}, color, parent, child);
    if (parent.float_flow) |flow| if (flow.started) {
        try containerReport(parent);
        return blocksTextInContext(w, &.{block}, color, parent, child);
    };
    const columns = context.columns orelse parent.table_columns orelse return error.InvalidPresentation;
    var bytes: std.Io.Writer.Allocating = .init(parent.allocator);
    defer bytes.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty;
    defer points.deinit(parent.allocator);
    var flow: FloatProjection = .{ .allocator = parent.allocator, .frame = &bytes, .columns = columns, .enabled = false };
    defer flow.events.deinit(parent.allocator);
    var local: PoemProjection = .{ .frame = &bytes, .allocator = parent.allocator, .lines = &points, .table_columns = columns, .float_flow = &flow };
    try blocksTextInContext(&bytes.writer, &.{block}, color, &local, child);
    var text = bytes.written();
    if (text.len == 0) return;
    if (text[text.len - 1] == '\n') text = text[0 .. text.len - 1];
    const rows = try terminal.wrapStyledProjected(parent.allocator, text, columns, points.items);
    defer parent.allocator.free(rows);
    if (containerRowsWidth(rows) > columns) {
        try containerReport(parent);
        return blocksTextInContext(w, &.{block}, color, parent, child);
    }
    try containerCharge(context, columns, std.math.mul(usize, rows.len, spacing) catch return error.UnsupportedTerminalGeometry);
    const start = parent.frame.written().len;
    for (rows) |row| {
        try containerWriteUnclipped(w, row, columns);
        if (color) try w.writeAll("\x1b[0m");
        try w.splatByteAll('\n', spacing);
    }
    if (parent.float_flow) |outer| try outer.events.append(outer.allocator, .{ .kind = .text, .start = start, .end = parent.frame.written().len, .alignment = block.text_align orelse context.container_alignment });
}

const ContainerItemRows = struct {
    bytes: []u8,
    layout: FloatLayout,
    width: usize,
    fn deinit(self: @This(), a: std.mem.Allocator) void { self.layout.deinit(a); a.free(self.bytes); }
};
fn containerItemRows(a: std.mem.Allocator, blocks: []const model.Block, columns: usize, color: bool, context: BlockDisplayContext) anyerror!ContainerItemRows {
    var bytes: std.Io.Writer.Allocating = .init(a);
    defer bytes.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty;
    defer points.deinit(a);
    var flow: FloatProjection = .{ .allocator = a, .frame = &bytes, .columns = columns };
    defer flow.events.deinit(a);
    var local: PoemProjection = .{ .frame = &bytes, .allocator = a, .lines = &points, .table_columns = columns, .float_flow = &flow };
    var child = context;
    child.columns = columns;
    child.container_flex_item = true;
    try blocksTextInContext(&bytes.writer, blocks, color, &local, child);
    const owned = try a.dupe(u8, bytes.written());
    errdefer a.free(owned);
    const layout = try floatLayoutAlloc(a, owned, columns, points.items, flow.events.items, color);
    return .{ .bytes = owned, .layout = layout, .width = containerRowsWidth(layout.rows) };
}
fn containerListRoot(block: model.Block) ?u8 {
    if (block.container != null or block.list_path.len == 0) return null;
    return switch (block.kind) {
        .list_item, .list_detail, .definition, .example, .quotation, .term, .indent =>
            if (block.list_path[0] == '*' or block.list_path[0] == '#') block.list_path[0] else null,
        else => null,
    };
}
fn containerFlexGroupEnd(blocks: []const model.Block, start: usize) ?usize {
    const first = blocks[start];
    if (first.container != null) return start + 1;
    if (containerListRoot(first)) |root| {
        if (first.list_path.len != 1 or (first.kind != .list_item and first.kind != .definition)) return null;
        var end = start + 1;
        while (end < blocks.len and containerListRoot(blocks[end]) == root) : (end += 1) {}
        return end;
    }
    // A list-shaped value without a proved original owner path cannot be
    // assigned a fresh anonymous flex owner. Preserve it through explicit
    // serial fallback instead of inventing a group.
    switch (first.kind) {
        .list_item, .list_detail, .definition, .example, .quotation, .term, .indent => return null,
        else => return start + 1,
    }
}
fn containerFlexText(w: *std.Io.Writer, box: ContainerTypes.Container, style: ContainerTypes.ContainerStyle, color: bool, parent: *PoemProjection, context: BlockDisplayContext, columns: usize, inner: usize, margin: ContainerInsets, padding: ContainerInsets, border_width: usize, border_color: ?[3]u8, background: ?[3]u8) anyerror!void {
    var items: std.ArrayList(ContainerItemRows) = .empty;
    defer { for (items.items) |item| item.deinit(parent.allocator); items.deinit(parent.allocator); }
    var total: usize = 0;
    var height: usize = 0;
    var unsupported = false;
    var group_start: usize = 0;
    while (group_start < box.blocks.len) {
        const group_end = containerFlexGroupEnd(box.blocks, group_start) orelse { unsupported = true; break; };
        // One existing block/list projection over the complete group keeps
        // item/detail/nested-list ownership and the shared ordinal intact.
        const item = try containerItemRows(parent.allocator, box.blocks[group_start..group_end], inner, color, context);
        group_start = group_end;
        items.append(parent.allocator, item) catch |err| { item.deinit(parent.allocator); return err; };
        total = std.math.add(usize, total, item.width) catch return error.UnsupportedTerminalGeometry;
        height = @max(height, item.layout.rows.len);
        unsupported = unsupported or item.layout.unsupported != 0;
    }
    // This finite projection does not guess CSS automatic minimum sizes or clip
    // flex:none children. If intrinsic terminal items do not fit, retain the
    // same owners in serial source order and explicitly report that projection.
    if ((style.align_items orelse .stretch) == .stretch) for (items.items) |item| {
        if (item.layout.rows.len != height) unsupported = true;
    };
    if (unsupported or total > inner) return containerNarrowFallback(w, box.blocks, color, parent, context);
    const outer_rows = height + padding.top + padding.bottom + border_width * 2 + margin.top + margin.bottom;
    try containerCharge(context, columns, outer_rows);
    const start = parent.frame.written().len;
    const painted_width = inner + padding.left + padding.right + border_width * 2;
    try w.splatByteAll('\n', margin.top);
    for (0..border_width) |_| try containerRule(w, painted_width, border_color, background, color, if (style.float_side == null) margin.left else 0, if (style.float_side == null) margin.right else 0);
    for (0..padding.top + height + padding.bottom) |line| {
        if (color) try w.writeAll("\x1b[0m");
        if (style.float_side == null) try w.splatByteAll(' ', margin.left);
        try containerBackground(w, background, color);
        if (border_width != 0) {
            if (color) if (border_color) |rgb| try w.print("\x1b[38;2;{d};{d};{d}m", .{rgb[0],rgb[1],rgb[2]});
            try w.splatByteAll(if (border_color != null) @as(u8, '|') else ' ', border_width);
            try containerBackground(w, background, color);
        }
        try w.splatByteAll(' ', padding.left);
        for (items.items) |item| {
            const shift = switch (style.align_items orelse .stretch) { .start, .stretch => @as(usize, 0), .center => (height - item.layout.rows.len) / 2, .end => height - item.layout.rows.len };
            const in_body = line >= padding.top and line < padding.top + height;
            const body_line = line -| padding.top;
            if (in_body and body_line >= shift and body_line - shift < item.layout.rows.len) {
                const row = item.layout.rows[body_line - shift];
                try containerWriteUnclipped(w, row, item.width);
                try containerBackground(w, background, color);
                try w.splatByteAll(' ', item.width - (row.left + terminal.cellWidth(row.bytes)));
            } else try w.splatByteAll(' ', item.width);
        }
        try w.splatByteAll(' ', inner - total + padding.right);
        if (border_width != 0) {
            if (color) if (border_color) |rgb| try w.print("\x1b[38;2;{d};{d};{d}m", .{rgb[0],rgb[1],rgb[2]});
            try w.splatByteAll(if (border_color != null) @as(u8, '|') else ' ', border_width);
        }
        if (color) try w.writeAll("\x1b[0m");
        if (style.float_side == null) try w.splatByteAll(' ', margin.right);
        try w.writeByte('\n');
    }
    for (0..border_width) |_| try containerRule(w, painted_width, border_color, background, color, if (style.float_side == null) margin.left else 0, if (style.float_side == null) margin.right else 0);
    try w.splatByteAll('\n', margin.bottom);
    if (parent.float_flow) |flow| {
        try flow.events.append(flow.allocator, .{ .kind = if (style.float_side != null) .float_grid else .grid, .start = start, .end = parent.frame.written().len, .side = style.float_side, .left = if (style.float_side != null) margin.left else 0, .right = if (style.float_side != null) margin.right else 0, .keep_trailing_rows = true });
        if (style.float_side != null) flow.started = true;
    }
}

const terminalDisclosureGeometryEdge = struct {
    width: usize = 0,
    rgb: ?[3]u8 = null,

    fn vertical(self: @This(), w: *std.Io.Writer, color: bool) !void {
        if (color) if (self.rgb) |v| try w.print("\x1b[38;2;{d};{d};{d}m", .{ v[0], v[1], v[2] });
        try w.splatByteAll(if (self.rgb != null) @as(u8, '|') else ' ', self.width);
    }
};
const terminalDisclosureGeometryBorder = struct {
    top: terminalDisclosureGeometryEdge = .{},
    right: terminalDisclosureGeometryEdge = .{},
    bottom: terminalDisclosureGeometryEdge = .{},
    left: terminalDisclosureGeometryEdge = .{},
    bottom_glyph: u8 = '-',

    fn uniform(width: usize, rgb: ?[3]u8) @This() {
        const edge: terminalDisclosureGeometryEdge = .{ .width = width, .rgb = rgb };
        return .{ .top = edge, .right = edge, .bottom = edge, .left = edge };
    }
};
const terminalDisclosureGeometryToggle = struct {
    bytes: []const u8,
    cells: usize,
    label_start: usize,
    frame_offset: ?usize = null,
};

// On SGR reset, restore the owner fill behind the child grid.
fn terminalDisclosureGeometryRow(w: *std.Io.Writer, row: terminal.RenderRow, background: [3]u8) !void {
    try w.splatByteAll(' ', row.left);
    try row.carry.write(w);
    var base_buffer: [32]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buffer, "\x1b[0m\x1b[48;2;{d};{d};{d}m", .{ background[0], background[1], background[2] });
    try terminal.writeStyled(w, row.bytes, base);
}

fn containerSurfaceText(w: *std.Io.Writer, rows: []const terminal.RenderRow, style: ContainerTypes.ContainerStyle, color: bool, parent: *PoemProjection, context: BlockDisplayContext, columns: usize, inner: usize, margin: ContainerInsets, padding: ContainerInsets, border: terminalDisclosureGeometryBorder, background: ?[3]u8, toggle: ?*terminalDisclosureGeometryToggle) anyerror!void {
    if (containerRowsWidth(rows) > inner) return error.UnsupportedTerminalGeometry;
    if (toggle) |control| {
        if (rows.len == 0 or rows[0].right != 0 or
            control.cells >= inner - rows[0].left - terminal.cellWidth(rows[0].bytes)) return error.UnsupportedTerminalGeometry;
    }
    const count = rows.len + margin.top + margin.bottom + padding.top + padding.bottom + border.top.width + border.bottom.width;
    try containerCharge(context, columns, count);
    const start = parent.frame.written().len;
    const painted = inner + padding.left + padding.right + border.left.width + border.right.width;
    try w.splatByteAll('\n', margin.top);
    for (0..border.top.width) |_| try containerRule(w, painted, border.top.rgb, background, color, if (style.float_side == null) margin.left else 0, if (style.float_side == null) margin.right else 0);
    for (0..padding.top + rows.len + padding.bottom) |line| {
        if (color) try w.writeAll("\x1b[0m");
        if (style.float_side == null) try w.splatByteAll(' ', margin.left);
        try containerBackground(w, background, color);
        if (border.left.width != 0) {
            try border.left.vertical(w, color);
            try containerBackground(w, background, color);
        }
        try w.splatByteAll(' ', padding.left);
        if (line >= padding.top and line - padding.top < rows.len) {
            const row = rows[line - padding.top];
            // Child block projection already applied inherited/own alignment.
            // Painting the owner's surface must not center the same row twice.
            if (toggle != null and color and background != null)
                try terminalDisclosureGeometryRow(w, row, background.?)
            else
                try containerWriteUnclipped(w, row, inner);
            try containerBackground(w, background, color);
            const rest = inner - row.left - terminal.cellWidth(row.bytes);
            if (line == padding.top and toggle != null) {
                const control = toggle.?;
                try w.splatByteAll(' ', rest - control.cells);
                control.frame_offset = parent.frame.written().len + control.label_start;
                try w.writeAll(control.bytes);
                try containerBackground(w, background, color);
            } else try w.splatByteAll(' ', rest);
        } else try w.splatByteAll(' ', inner);
        try w.splatByteAll(' ', padding.right);
        if (border.right.width != 0) try border.right.vertical(w, color);
        if (color) try w.writeAll("\x1b[0m");
        if (style.float_side == null) try w.splatByteAll(' ', margin.right);
        try w.writeByte('\n');
    }
    for (0..border.bottom.width) |_| try terminalDisclosureGeometryRule(w, painted, border.bottom.rgb, background, color, if (style.float_side == null) margin.left else 0, if (style.float_side == null) margin.right else 0, border.bottom_glyph);
    try w.splatByteAll('\n', margin.bottom);
    if (parent.float_flow) |flow| {
        try flow.events.append(flow.allocator, .{ .kind = if (style.float_side != null) .float_grid else .grid, .start = start, .end = parent.frame.written().len, .side = style.float_side, .left = if (style.float_side != null) margin.left else 0, .right = if (style.float_side != null) margin.right else 0, .keep_trailing_rows = true });
        if (style.float_side != null) flow.started = true;
    }
}

// Cell/caption callers already have a finite width but may have no parent
// PoemProjection. Create a local projection instead of silently treating them
// as the unbounded CLI. Unsupported local geometry is reported into the real
// outer sequence, or refused explicitly when no such reporting sink exists.
fn containerBoundedWithoutProjection(w: *std.Io.Writer, block: model.Block, color: bool, context: BlockDisplayContext) anyerror!void {
    const a = std.heap.smp_allocator;
    const columns = context.columns orelse return error.InvalidPresentation;
    var bytes: std.Io.Writer.Allocating = .init(a);
    defer bytes.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty;
    defer points.deinit(a);
    var flow: FloatProjection = .{ .allocator = a, .frame = &bytes, .columns = columns };
    defer flow.events.deinit(a);
    var local: PoemProjection = .{ .frame = &bytes, .allocator = a, .lines = &points, .table_columns = columns, .float_flow = &flow };
    try containerText(&bytes.writer, block, color, &local, context);
    const layout = try floatLayoutAlloc(a, bytes.written(), columns, points.items, flow.events.items, color);
    defer layout.deinit(a);
    if (layout.unsupported != 0) {
        const outer = context.container_report orelse return error.UnsupportedTerminalGeometry;
        for (0..layout.unsupported) |_| try appendProjectionFallback(outer);
    }
    if (containerRowsWidth(layout.rows) > columns) return error.UnsupportedTerminalGeometry;
    for (layout.rows) |row| {
        try containerWriteUnclipped(w, row, columns);
        if (color) try w.writeAll("\x1b[0m");
        try w.writeByte('\n');
    }
}

fn containerText(w: *std.Io.Writer, block: model.Block, color: bool, projection: ?*PoemProjection, context: BlockDisplayContext) anyerror!void {
    const T = @import("blob_encoder").presentation_types;
    if (!containerValidBlock(block) or context.content_depth >= T.max_content_depth) return error.InvalidPresentation;
    const box = block.container.?;
    var child = context;
    child.content_depth += 1;
    child.container_child_flow = true;
    child.alignments = null;
    child.alignment_suppressed = false;
    child.container_flex_item = false;
    // The terminal projection has no adjoining-margin/negative-overlap solver.
    // Keep the full ordered body and actions instead of summing/clamping rows.
    if (!T.legacyContainerMarginsSupported(box)) return containerSemanticFallback(w, box, color, projection, child);
    if (projection == null) {
        if (context.container_projected and context.columns != null) return containerBoundedWithoutProjection(w, block, color, context);
        // Unbounded CLI has no root viewport or variable-font box surface.
        if (containerUnboundedGeometryUnavailable(box.style)) return containerSemanticFallback(w, box, color, null, child);
        return blocksTextInContext(w, box.blocks, color, null, child);
    }
    const parent = projection.?;
    const columns = @max(context.columns orelse parent.table_columns orelse 80, 2);
    const viewport = context.container_viewport orelse parent.viewport_columns orelse parent.table_columns orelse columns;
    child.container_viewport = viewport;
    child.container_dark = context.container_dark orelse parent.dark_theme;
    child.container_report = context.container_report orelse parent.float_flow;
    var style = containerResolvedStyle(box.style, viewport) catch |err| switch (err) {
        error.UnsupportedTerminalGeometry => return containerSemanticFallback(w, box, color, parent, child),
        else => return err,
    };
    const one_column = style.columns != null;
    // Keep columns out of unsupported paint and inherited line-box contexts.
    if (one_column and (style.background != null or style.border != null or
        style.line_height != null or context.container_line_height != null))
        return containerSemanticFallback(w, box, color, parent, child);
    if (context.container_flex_item) style.float_side = null;
    child.container_line_height = style.line_height orelse context.container_line_height;
    child.container_alignment = style.text_align orelse context.container_alignment;
    var background: ?[3]u8 = if (context.container_paint) |paint| paint.background else if (context.cell_style) |cell| cell.background else null;
    if (style.background) |paint| background = (containerRgb(paint, child.container_dark) catch |err| switch (err) {
        error.UnsupportedTerminalTheme => return containerNarrowFallback(w, box.blocks, color, parent, child),
        else => return err,
    }) orelse background;
    if (background) |rgb| {
        var paint = context.container_paint orelse SpanContainerPaint{};
        paint.background = rgb;
        child.container_paint = paint;
    }
    var border_width: usize = 0;
    var border_color: ?[3]u8 = null;
    if (style.border) |border| switch (border) {
        .none => {},
        .edges => return containerSemanticFallback(w, box, color, parent, child),
        .solid => |solid| {
            border_width = try containerCells(solid.width, false);
            // Border thickness uses both terminal axes. A non-square cell
            // cannot represent unequal quantized thickness without a separate
            // per-axis box implementation; signal that case, never clip it.
            if (border_width != try containerCells(solid.width, true)) return containerNarrowFallback(w, box.blocks, color, parent, child);
            border_color = containerRgb(solid.color, child.container_dark) catch |err| switch (err) {
                error.UnsupportedTerminalTheme => return containerNarrowFallback(w, box.blocks, color, parent, child),
                else => return err,
            };
        },
    };
    var margin: ContainerInsets = .{};
    var padding: ContainerInsets = .{};
    if (style.margins) |e| margin = .{ .top = try containerCells(e.top, true), .right = try containerCells(e.right, false), .bottom = try containerCells(e.bottom, true), .left = try containerCells(e.left, false) };
    if (style.padding) |e| padding = .{ .top = try containerCells(e.top, true), .right = try containerCells(e.right, false), .bottom = try containerCells(e.bottom, true), .left = try containerCells(e.left, false) };
    const floating = style.float_side != null;
    const flex = style.layout == .flex_row;
    const left = margin.left + padding.left + border_width;
    const right = margin.right + padding.right + border_width;
    if (left + right > columns -| 2) {
        if (one_column) return containerSemanticFallback(w, box, color, parent, child);
        return containerNarrowFallback(w, box.blocks, color, parent, child);
    }
    const extras = padding.left + padding.right + border_width * 2;
    var inner = columns - left - right;
    if (style.width) |width| switch (width) {
        .auto, .fit_content => {},
        .max_content => return containerSemanticFallback(w, box, color, parent, child),
        .length => |length| {
            const requested = try containerWidth(length, columns);
            inner = if (style.box_sizing == .border_box) requested -| extras else requested;
        },
    };
    if (style.max_width) |width| switch (width) {
        .none => {},
        .length => |length| {
            const maximum = try containerWidth(length, columns);
            inner = @min(inner, if (style.box_sizing == .border_box) maximum -| extras else maximum);
        },
    };
    if (inner < 2 or inner > columns - left - right) {
        if (one_column) return containerSemanticFallback(w, box, color, parent, child);
        return containerNarrowFallback(w, box.blocks, color, parent, child);
    }
    if (style.columns) |spec| {
        const known_width = context.columns orelse parent.table_columns orelse 0;
        const flow = parent.float_flow orelse return containerSemanticFallback(w, box, color, parent, child);
        // A nested projection may inherit started without the outer events.
        // Refuse possible outer exclusions until their geometry is represented.
        const shrink_to_fit = if (style.width) |width| width == .fit_content else false;
        if (known_width < 2 or flow.frame != parent.frame or flow.started or flow.capturing or floating or
            context.container_flex_item or (style.layout orelse .flow) != .flow or shrink_to_fit or
            (style.clear orelse .none) != .none or
            !terminalOneColumn(spec, terminalColumnContentUpper(style, @max(known_width, viewport))))
            return containerSemanticFallback(w, box, color, parent, child);
        for (box.blocks) |leaf| {
            if (!T.validColumnBreakContext(leaf) or leaf.column_break_inside != null)
                return containerSemanticFallback(w, box, color, parent, child);
        }
    }
    child.columns = inner;
    if (parent.float_flow) |flow| if (style.clear) |clear| if (clear != .none and flow.enabled and !context.container_flex_item) {
        const at = parent.frame.written().len;
        try flow.events.append(flow.allocator, .{ .kind = .boundary, .start = at, .end = at, .clear_side = clear });
    };
    if (flex) {
        // The existing deferred float sequence does not expose a live exclusion
        // width during measurement. Do not pretend a full-column flex box is
        // the CSS auto-width box beside that float.
        if (!floating and !context.container_flex_item) if (parent.float_flow) |flow| if (flow.started) return containerNarrowFallback(w, box.blocks, color, parent, child);
        return containerFlexText(w, box, style, color, parent, child, columns, inner, margin, padding, border_width, border_color, background);
    }
    const decorated = style.background != null or style.border != null;
    if (decorated and !floating and !context.container_flex_item) if (parent.float_flow) |flow| if (flow.started) return containerNarrowFallback(w, box.blocks, color, parent, child);
    var rendered: std.Io.Writer.Allocating = .init(parent.allocator);
    defer rendered.deinit();
    var metadata: std.ArrayList(terminal.PoemLine) = .empty;
    defer metadata.deinit(parent.allocator);
    var local_flow: FloatProjection = .{ .allocator = parent.allocator, .frame = &rendered, .columns = inner, .enabled = if (parent.float_flow) |flow| flow.enabled else false, .started = if (!floating and !context.container_flex_item) if (parent.float_flow) |flow| flow.started else false else false };
    defer local_flow.events.deinit(parent.allocator);
    var local: PoemProjection = .{ .frame = &rendered, .allocator = parent.allocator, .lines = &metadata, .table_columns = inner, .float_flow = &local_flow, .viewport_columns = viewport, .dark_theme = child.container_dark };
    var column_ordinal = if (child.ordinal) |current| current.* else 0;
    var local_child = child;
    // A refused surface leaves definition numbering to semantic fallback.
    if (one_column) local_child.ordinal = &column_ordinal;
    try blocksTextInContext(&rendered.writer, box.blocks, color, &local, local_child);
    if (decorated and !floating and !context.container_flex_item) for (local_flow.events.items) |event| {
        if (event.kind == .float_grid) return containerNarrowFallback(w, box.blocks, color, parent, child);
    };
    const shrink = if (style.width) |width| width == .fit_content or (width == .auto and (floating or context.container_flex_item)) else floating or context.container_flex_item;
    if (floating or context.container_flex_item or decorated or one_column) {
        // One used column fills the resolved content box. Lay out its ordered
        // rows locally and commit one block surface to the enclosing flow.
        const layout = try floatLayoutAlloc(parent.allocator, rendered.written(), inner, metadata.items, local_flow.events.items, color);
        defer layout.deinit(parent.allocator);
        if (layout.unsupported != 0 or containerRowsWidth(layout.rows) > inner) {
            if (one_column) return containerSemanticFallback(w, box, color, parent, child);
            return containerNarrowFallback(w, box.blocks, color, parent, child);
        }
        if (shrink) inner = containerRowsWidth(layout.rows);
        // Empty owners have no invented text strut. Normal floatLayout retains
        // an empty trailing line; omit that generated terminator only here.
        const rows = if (box.blocks.len == 0) layout.rows[0..0] else layout.rows;
        containerSurfaceText(w, rows, style, color, parent, child, columns, inner, margin, padding, .uniform(border_width, border_color), background, null) catch |err| {
            // Width and budget are checked before writing the surface.
            if (one_column and err == error.UnsupportedTerminalGeometry)
                return containerSemanticFallback(w, box, color, parent, child);
            return err;
        };
        if (one_column) if (child.ordinal) |current| { current.* = column_ordinal; };
        return;
    }
    if (shrink) {
        var widest: usize = 0;
        var measure = std.mem.splitScalar(u8, rendered.written(), '\n');
        while (measure.next()) |line| widest = @max(widest, terminal.cellWidth(line));
        inner = @min(inner, widest);
    }
    // Ordinary flow retains parent exclusions. Only positional metadata is
    // translated; do not drain or create a BFC at this boundary.
    try containerCharge(child, columns, margin.top + margin.bottom + padding.top + padding.bottom);
    try w.splatByteAll('\n', margin.top + padding.top);
    const body_start = parent.frame.written().len;
    try w.writeAll(rendered.written());
    try w.splatByteAll('\n', margin.bottom + padding.bottom);
    var offset: usize = 0;
    var index: usize = 0;
    var lines = std.mem.splitScalar(u8, rendered.written(), '\n');
    while (lines.next()) |line| {
        if (offset == rendered.written().len) break;
        while (index < metadata.items.len and metadata.items[index].offset < offset) index += 1;
        var point: terminal.PoemLine = if (index < metadata.items.len and metadata.items[index].offset == offset) metadata.items[index] else .{ .offset = offset };
        point.offset = body_start + offset;
        point.left += left;
        point.continuation_left += left;
        point.right += columns -| (left + inner);
        try parent.lines.append(parent.allocator, point);
        offset += line.len + 1;
    }
    if (parent.float_flow) |flow| {
        for (local_flow.events.items) |event| {
            var mapped = event;
            mapped.start += body_start;
            mapped.end += body_start;
            mapped.projected_insets = true;
            try flow.events.append(flow.allocator, mapped);
        }
        flow.started = flow.started or local_flow.started;
    }
}

// The renderer can receive a whole section or a single organized/folded block.
// Establish the direct # -> #* relationship on the original sequence before slicing.
fn plainSenseBullet(block: model.Block) bool {
    return block.kind == .quotation and block.depth == 2 and block.number.len == 0 and
        std.mem.eql(u8, block.list_path, "#*") and block.table == null and block.figure == null and
        block.flow == null and block.container == null and block.description_body == null and block.feature == null;
}

fn senseBulletEnd(blocks: []const model.Block, index: usize) usize {
    const sense = blocks[index];
    if (sense.kind != .definition or sense.depth != 1 or !std.mem.eql(u8, sense.list_path, "#")) return index;
    var child_open = false;
    for (blocks[index + 1 ..], index + 1..) |block, next| {
        if (plainSenseBullet(block)) {
            child_open = true;
        } else if (block.kind == .example or block.kind == .list_detail or block.kind == .quotation) {
            if (block.depth == 2 and std.mem.eql(u8, block.list_path, "#:")) {
                child_open = false;
            } else if (!child_open or block.depth != 3 or !std.mem.eql(u8, block.list_path, "#*:")) return next;
        } else return next;
    }
    return blocks.len;
}

fn blocksTextInContext(w: *std.Io.Writer, blocks: []const model.Block, color: bool, projection: ?*PoemProjection, initial_context: BlockDisplayContext) anyerror!void {
    var local_budget: usize = 4 * 1024 * 1024;
    var context = initial_context;
    if (context.container_budget == null) context.container_budget = if (projection) |p| &p.remaining_container_cells else &local_budget;
    if (projection) |p| {
        context.container_projected = true;
        if (context.container_viewport == null) context.container_viewport = p.viewport_columns orelse p.table_columns orelse context.columns;
        if (context.container_dark == null) context.container_dark = p.dark_theme;
        if (context.container_report == null) context.container_report = p.float_flow;
    }
    if (context.table_render.dark_theme == null) context.table_render.dark_theme = context.container_dark;

    var local_ordinal: usize = 0;
    const ordinal = context.ordinal orelse &local_ordinal;
    var bullet_end: usize = 0;
    for (blocks, 0..) |original_block, index| {
        if (original_block.kind == .definition) bullet_end = senseBulletEnd(blocks, index);
        context.quotation_bullet = plainSenseBullet(original_block) and
            (index < bullet_end or (blocks.len == 1 and initial_context.quotation_bullet));
        var block = original_block;
        if (block.rule_style) |style| {
            if (!ContainerTypes.validRuleStyle(style) or !ContainerTypes.validRuleStyleContext(block)) return error.InvalidPresentation;
            // The semantic separator is retained in Stored/JSON. A terminal has
            // no authored pixel box/fill/margin projection; never fake its width
            // with the legacy line or inherit a paragraph's text strut.
            const local_report = context.container_report orelse if (context.cell_style) |cell| cell.container_report else null;
            const report = (if (projection) |p| p.geometry_report orelse p.float_flow orelse local_report else local_report) orelse return error.UnsupportedTerminalGeometry;
            try appendProjectionFallback(report);
            try w.writeAll(terminal_geometry_notice);
            continue;
        }
        if (block.description_body) |body| {
            if (!ContainerTypes.validDescriptionOwner(block) or !ContainerTypes.validContainerHeader(body.box) or
                context.content_depth >= ContainerTypes.max_content_depth) return error.InvalidPresentation;
            var child = context;
            child.content_depth += 1;
            child.ordinal = ordinal;
            try containerSemanticFallback(w, body.box, color, projection, child);
            continue;
        }
        if (block.container != null or block.kind == .container) {
            var nested = context;
            nested.ordinal = ordinal;
            try containerText(w, block, color, projection, nested);
            continue;
        }

        if (context.container_line_height != null) if (projection) |p| {
            var leaf_context = context;
            leaf_context.ordinal = ordinal;
            try containerLeafText(w, block, color, p, leaf_context);
            continue;
        };
        if (block.text_align == null and block.figure == null and block.flow == null) block.text_align = context.container_alignment;
        if (context.container_child_flow and block.style != null) if (projection) |p| try containerReport(p);
        const figure_image = figureContentSpan(block);
        const has_flow = if (comptime @hasField(model.Block, "flow")) block.flow != null else false;
        if (comptime @hasField(model.Block, "flow")) if (has_flow and (block.spans.len != 0 or !@import("blob_encoder").presentation_types.validFlowContext(block.kind, block.depth, block.table != null, block.feature != null, figure_image != null, block.list_path))) return error.InvalidPresentation;
        if (projection) |p| if (p.float_flow) |flow| {
            const floating = if (block.table) |table| if (table.style) |style| style.float_side != null else false else false;
            if (flow.enabled and !flow.capturing and (flow.started or floating)) {
                flow.started = true;
                const start = p.frame.written().len;
                flow.capturing = true;
                flow.capturing_float = floating;
                flow.capturing_serial_table = false;
                defer { flow.capturing = false; flow.captured_fallbacks = 0; flow.capturing_float = false; flow.capturing_serial_table = false; }
                var captured_context = context;
                captured_context.ordinal = ordinal;
                captured_context.alignment_suppressed = true;
                try blocksTextInContext(w, &.{block}, color, projection, captured_context);
                try flow.record(block, start);
                continue;
            }
        };
        // Figure text_align belongs to its caption, not the image/list prefix.
        // This logical projection makes no spatial caption-placement claim.
        if (context.alignments) |alignment| try alignment.record(if (figure_image != null or has_flow) null else block.text_align);
        if (block.kind == .blank) continue;
        if (figure_image == null and !has_flow and !context.alignment_suppressed and context.alignments == null and block.text_align != null and context.columns != null) {
            var aligned_context = context;
            aligned_context.ordinal = ordinal;
            try alignedBlockText(w, block, color, projection, aligned_context);
            continue;
        }
        if (block.kind == .rule) {
            const inherited_header = if (context.cell_style) |style| style.header else false;
            if (color and inherited_header) try w.writeAll("\x1b[1m");
            try w.writeAll("────────────────────────\n");
            if (color and inherited_header) try w.writeAll("\x1b[0m");
            continue;
        }
        if (block.table) |table| {
            if (block.kind == .list_item) {
                try listTableText(w, block, color, projection, context);
                continue;
            }
            if (context.disclosure_body) |body| {
                try disclosureTableText(projection orelse return error.InvalidPresentation, body.captions, table, color, body.path);
                continue;
            }
            if (colorSwatchRgb(block)) |rgb| {
                try w.splatByteAll(' ', @as(usize, @min(block.depth, 12)) * 2);
                if (color) try w.print("[\x1b[48;2;{d};{d};{d}m  \x1b[0m] ", .{ rgb[0], rgb[1], rgb[2] });
                const inherited_header = if (context.cell_style) |style| style.header else false;
                if (color and inherited_header) try w.writeAll("\x1b[1m");
                try w.print("Color sample {s}\n\n", .{block.feature.?.data});
                if (color and inherited_header) try w.writeAll("\x1b[0m");
            } else {
                const floated = if (projection) |p| if (p.float_flow) |flow| flow.capturing_float else false else false;
                var inherited_style = context.cell_style;
                if (context.content_depth != 0 or context.container_budget != null) {
                    if (inherited_style == null) inherited_style = .{};
                    inherited_style.?.content_depth = context.content_depth;
        inherited_style.?.container_budget = context.container_budget;
        inherited_style.?.container_projected = context.container_projected;
        inherited_style.?.container_viewport = context.container_viewport;
        inherited_style.?.container_dark = context.container_dark;
        inherited_style.?.container_report = context.container_report;
        inherited_style.?.container_line_height = context.container_line_height;
        inherited_style.?.container_alignment = context.container_alignment;
                }
                try tableTextWidthInContextIndented(w, table, color, projection, context.columns, context.table_depth, inherited_style, if (floated) 0 else 2, context.table_render);
            }
            continue;
        }
        var span_state: SpanDisplayState = .{};
        if (block.kind == .indent and block.depth != 0 and !has_flow and
            block.figure == null and context.disclosure_body == null)
        {
            // Write the grouped-link notice before the source line's indentation.
            // The marker range below then belongs to the body on its own line.
            for (block.spans) |span| {
                if (span.inline_action_group == null) continue;
                try RubyTypes.validateInlineActionGroupTree(span, 0, 0);
                try w.writeAll(terminal_action_group_notice);
                span_state.inline_action_reported = true;
                break;
            }
        }
        const marker_start = if (projection) |p| p.frame.written().len else 0;
        if (color) if (context.cell_style) |style| if (style.header) try w.writeAll("\x1b[1m");
        try w.splatByteAll(' ', @as(usize, @min(block.depth, 12)) * 2);
        switch (block.kind) {
            .definition => {
                ordinal.* += 1;
                if (block.number.len != 0) {
                    try terminalText(w, block.number);
                    try w.writeAll(". ");
                } else try w.print("{d}. ", .{ordinal.*});
            },
            .example => try w.writeAll("│ "),
            .quotation => try w.writeAll(if (context.quotation_bullet) "• " else "│ "),
            .list_item => if (block.number.len != 0) {
                try terminalText(w, block.number);
                try w.writeAll(". ");
            } else try w.writeAll("• "),
            .preformatted => try w.writeAll("    "),
            else => {},
        }
        // For ordinary list and indent blocks, keep continuation lines under
        // the body. The prefix is already present in the unwrapped text.
        const previous_marker = if (projection) |p| p.list_marker else null;
        defer if (projection) |p| { p.list_marker = previous_marker; };
        if (projection) |p| {
            p.list_marker = null;
            const has_prefix = block.kind == .list_item or block.kind == .definition or (block.kind == .indent and block.depth != 0);
            if (has_prefix and block.figure == null and !has_flow) {
                const frame = p.frame.written();
                p.list_marker = .{ .end = frame.len, .cells = terminal.cellWidth(frame[marker_start..]) };
            }
        }
        const style = context.cell_style orelse CellDisplayStyle{};
        var detail_depth: ?u8 = if (block.kind == .example or block.kind == .quotation) block.depth else null;
        // Poem layout owns its source line spacing and projection metadata.
        if (detail_depth != null) for (block.spans) |span| {
            if (PoemInfo.parse(span.classes).marked) {
                detail_depth = null;
                break;
            }
        };
        if (context.disclosure_body) |body| {
            const interactive = projection orelse return error.InvalidPresentation;
            if (block.flow) |parts| {
                try disclosureFlowText(interactive, body.captions, parts, color, body.path);
            } else if (block.figure) |figure| {
                if (block.spans.len != 0) return error.InvalidPresentation;
                try disclosureFigureText(interactive, body.captions, figure, color, body.path);
            } else return error.InvalidPresentation;
        } else if (try blockFlowText(w, block, color, projection, context)) {
        } else if (comptime @hasField(model.Block, "figure")) {
            if (block.figure) |figure| {
                if (block.spans.len != 0) return error.InvalidPresentation;
                try figureText(w, figure, color, projection, context, block.kind == .paragraph or block.kind == .definition);
            } else try spansTextDisplayWithState(w, block.spans, color, projection, block.kind == .paragraph or block.kind == .definition, style.background, style.header or (context.cell_style != null and block.kind == .heading), detail_depth, spanPaintWithReport(context.container_paint orelse .{ .foreground = style.foreground }, context.container_report orelse style.container_report), &span_state);
        } else try spansTextDisplayWithState(w, block.spans, color, projection, block.kind == .paragraph or block.kind == .definition, style.background, style.header or (context.cell_style != null and block.kind == .heading), detail_depth, spanPaintWithReport(context.container_paint orelse .{ .foreground = style.foreground }, context.container_report orelse style.container_report), &span_state);
        if (block.feature) |f| if (f.language.len != 0) {
            if (color and style.header) try w.writeAll("\x1b[1m");
            try w.writeAll("  [");
            try terminalText(w, f.language);
            try w.writeByte(']');
            if (color and style.header) try w.writeAll("\x1b[0m");
        };
        try w.writeByte('\n');
        if ((block.kind == .paragraph or block.kind == .quotation) and (!context.container_child_flow or figure_image != null or has_flow)) try w.writeByte('\n');
    }
}

// Match the producer's data-only rich heading companion without allocating or
// interpreting source. Section names and all block/layout indices stay intact.
const HeadingBytes = struct {
    spans: []const model.Span,
    index: usize = 0,
    phase: u2 = 0,
    offset: usize = 0,
    fn next(self: *HeadingBytes) ?u8 {
        while (self.index < self.spans.len) {
            const span = self.spans[self.index];
            const part = if (span.kind == .line_break)
                (if (self.phase == 0) "\n" else "")
            else if (self.phase == 0) span.text else span.trail;
            if (self.offset < part.len) {
                const byte = part[self.offset];
                self.offset += 1;
                return byte;
            }
            self.offset = 0;
            self.phase += 1;
            if (self.phase == 2) {
                self.phase = 0;
                self.index += 1;
            }
        }
        return null;
    }
};
fn selfLinkHeadingSpan(span: model.Span) bool {
    if (span.kind != .text or span.text.len == 0 or span.target.len != 0) return false;
    var marked = false;
    var selflink = false;
    var tokens = std.mem.tokenizeAny(u8, span.classes, " \t\r\n\x0b\x0c");
    while (tokens.next()) |token| {
        marked = marked or std.mem.eql(u8, token, "mw-selflink");
        selflink = selflink or std.mem.eql(u8, token, "selflink");
    }
    return marked and selflink;
}
fn sectionHeadingCompanion(section: model.Section) ?[]const model.Span {
    if (section.title.len == 0 or section.blocks.len == 0) return null;
    const first = section.blocks[0];
    if ((if (comptime @hasField(model.Block, "flow")) first.flow != null else false) or figureContentSpan(first) != null or first.kind != .heading or first.level != section.level) return null;
    if (hasRecursiveSpans(first.spans)) return if (rubyHeadingMatches(section.title, first.spans)) first.spans else null;
    var navigable = false;
    var explained = false;
    var advised = false;
    var styled_self = false;
    var styled = false;
    var image = false;
    for (first.spans) |span| {
        image = image or span.image != null;
        explained = explained or span.explanation.len != 0;
        advised = advised or span.tooltip != null;
        styled_self = styled_self or selfLinkHeadingSpan(span);
        styled = styled or (span.kind == .text and span.text.len != 0 and span.target.len == 0 and
            (span.bold or span.italic or span.code or span.small or span.superscript or span.subscript or
                span.strike or span.underline or span.foreground != null or span.background != null or span.font_scale != null or span.classes.len != 0 or
                span.language.len != 0 or span.direction.len != 0 or span.role != .normal));
        if (span.kind == .line_break and span.trail.len != 0) return null;
        if ((span.kind == .link or span.kind == .external_link) and
            span.target.len != 0 and (span.text.len != 0 or span.trail.len != 0)) navigable = true;
    }
    if (!navigable and !explained and !advised and !styled_self and !styled and !image and first.depth == 0) return null;
    var cursor: HeadingBytes = .{ .spans = first.spans };
    var offset: usize = 0;
    var begin: ?usize = null;
    var end: usize = 0;
    while (cursor.next()) |byte| {
        const start = offset;
        offset += 1;
        var edge = byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
        if (byte == 0xc2) {
            var lookahead = cursor;
            if (lookahead.next() == 0xa0) {
                cursor = lookahead;
                offset += 1;
                edge = true;
            }
        }
        if (!edge) {
            if (begin == null) begin = start;
            end = offset;
        }
    }
    const start = begin orelse return null;
    if (end - start != section.title.len) return null;
    cursor = .{ .spans = first.spans };
    for (0..start) |_| _ = cursor.next();
    for (section.title) |byte| if (cursor.next() != byte) return null;
    return first.spans;
}
const SectionHeadingTerminal = struct {
    margin_rows: usize,
    border_rows: usize,
    padding_rows: usize,
    right_cells: usize,
    line_rows: usize,
};

fn sectionHeadingTerminal(section: model.Section) !?SectionHeadingTerminal {
    const style = section.heading_style orelse return null;
    if (!ContainerTypes.validSectionHeadingStyle(style) or !ContainerTypes.validSectionHeadingCompanion(section))
        return error.InvalidPresentation;
    const frames = style.wrappers orelse return error.UnsupportedSectionHeadingStyle;
    if (style.direction != .ltr or style.box.clear.? != .none or hasRecursiveSpans(section.blocks[0].spans))
        return error.UnsupportedSectionHeadingStyle;
    // Only the fields accounted for by this projection may enter it. Future
    // ContainerStyle fields must earn their own terminal implementation.
    inline for (@typeInfo(ContainerTypes.ContainerStyle).@"struct".field_names) |name| {
        if (comptime !@hasField(@TypeOf(.{ .margins = {}, .padding = {}, .border = {}, .clear = {},
            .line_height = {}, .owner_font_scale = {}, .positioning = {}, .font_family = {} }), name))
            if (@field(style.box, name) != null) return error.UnsupportedSectionHeadingStyle;
    }
    var line_rows = try containerLineRows(style.box.line_height.?, style.box.owner_font_scale.?);
    for (section.blocks[0].spans) |span| {
        if (span.font_scale_basis == .css_px) return error.UnsupportedSectionHeadingStyle;
        if (span.inline_style) |inline_style| if (inline_style.line_height) |height| {
            if (height != .computed or height.computed.font_scale_basis != .normal_body)
                return error.UnsupportedSectionHeadingStyle;
            // The heading strut and every authored run contribute to the row
            // height. Subrow runs cannot shrink the parent's strut.
            line_rows = @max(line_rows, try containerCells(ContainerTypes.StyleLength{
                .unit = .em, .value = height.computed.value }, true));
        };
    }
    return .{
        .margin_rows = try containerCells(frames.outer.margins.?.top, true),
        .border_rows = try containerCells(frames.outer.border.?.edges.top.dashed.width, true),
        .padding_rows = try containerCells(frames.inner.padding.?.top, true),
        .right_cells = try containerCells(ContainerTypes.StyleLength{ .unit = .em,
            .value = frames.title_block_padding_right.value * style.box.owner_font_scale.? }, false),
        .line_rows = line_rows,
    };
}

fn entrySectionHeadingsPreflight(entry: model.Entry) !bool {
    var styled = false;
    for (entry.sections) |section| {
        if (try sectionHeadingTerminal(section) != null) styled = true;
    }
    return styled;
}

const terminal_heading_notice = "[heading layout uses terminal cells and palette; font metrics and baseline shifts unavailable]\n";

// Return the first title byte offset relative to this complete heading. Folding
// must select the title after its owned frame, not the frame's blank rows.
fn sectionHeadingTextProjected(w: *std.Io.Writer, section: model.Section, color: bool, projection: ?*PoemProjection,
    prefix: []const u8, suffix: []const u8) !usize
{
    const geometry = try sectionHeadingTerminal(section);
    if (geometry == null) {
        if (color) try w.writeAll("\x1b[1m");
        try w.writeAll(prefix);
        try sectionLabelProjected(w, section, color, projection);
        try terminalText(w, suffix);
        if (color) try w.writeAll("\x1b[0m");
        try w.writeByte('\n');
        return 0;
    }
    const shape = geometry.?;
    const a = if (projection) |parent| parent.allocator else std.heap.page_allocator;
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty;
    defer points.deinit(a);
    var local: PoemProjection = .{ .allocator = a, .frame = &text, .lines = &points,
        .dark_theme = if (projection) |parent| parent.dark_theme else null };
    try text.writer.writeAll(prefix);
    // The entry reports the unavailable font metrics once. Existing span
    // paint, script text and action semantics still use the ordinary renderer.
    var state: SpanDisplayState = .{ .inline_style_reported = true };
    try spansTextDisplayWithState(&text.writer, section.blocks[0].spans, color, &local, false,
        null, false, null, null, &state);
    try terminalText(&text.writer, suffix);
    const columns = if (projection) |parent| parent.table_columns orelse
        terminal.cellWidth(text.written()) + shape.right_cells else terminal.cellWidth(text.written()) + shape.right_cells;
    if (columns <= shape.right_cells + 1) return error.UnsupportedTerminalGeometry;
    const inner_columns = columns - shape.right_cells;
    const rows = try terminal.wrapStyledProjected(a, text.written(), inner_columns, points.items);
    defer a.free(rows);
    // Validate the complete heading before writing it, including indivisible
    // graphemes and a bounded total cell budget.
    const total_rows = shape.margin_rows + shape.border_rows + shape.padding_rows + rows.len * shape.line_rows;
    if (columns == 0 or total_rows > 4 * 1024 * 1024 / columns) return error.UnsupportedTerminalGeometry;
    for (rows) |row| if (row.left + terminal.cellWidth(row.bytes) + row.right > inner_columns)
        return error.UnsupportedTerminalGeometry;
    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    try rendered.writer.splatByteAll('\n', shape.margin_rows);
    const stroke = section.heading_style.?.wrappers.?.outer.border.?.edges.top.dashed;
    const dark = if (projection) |parent| parent.dark_theme else null;
    const border = if (stroke.color == .light_dark and dark == null) null else try containerRgb(stroke.color, dark);
    for (0..shape.border_rows) |_| {
        if (color) try rendered.writer.writeAll("\x1b[0m");
        if (color) if (border) |rgb| try rendered.writer.print("\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
        try rendered.writer.splatByteAll('-', columns);
        if (color) try rendered.writer.writeAll("\x1b[0m");
        try rendered.writer.writeByte('\n');
    }
    try rendered.writer.splatByteAll('\n', shape.padding_rows);
    const title_offset = rendered.written().len;
    for (rows) |row| {
        try containerWriteUnclipped(&rendered.writer, row, inner_columns);
        if (color) try rendered.writer.writeAll("\x1b[0m");
        try rendered.writer.splatByteAll('\n', shape.line_rows);
    }
    try w.writeAll(rendered.written());
    return title_offset;
}


fn sectionLabelProjected(w: *std.Io.Writer, section: model.Section, color: bool, projection: ?*PoemProjection) !void {
    if (sectionHeadingCompanion(section)) |spans| {
        // The companion owns the authored list indentation even when its rich
        // spans are consumed as the section label instead of an ordinary block.
        try w.splatByteAll(' ', @as(usize, @min(section.blocks[0].depth, 12)) * 2);
        try spansTextProjected(w, spans, color, projection);
    } else try terminalText(w, section.title);
}

fn sectionTextProjected(w: *std.Io.Writer, section: model.Section, color: bool, projection: ?*PoemProjection) !void {
    try w.writeByte('\n');
    _ = try sectionHeadingTextProjected(w, section, color, projection, "", "");
    const first: usize = if (sectionHeadingCompanion(section) != null) 1 else 0;
    try blocksTextProjected(w, section.blocks[first..], color, projection);
}

// Observe only span domains that the current output route actually emitted.
// Media metadata still owns file controls; this only avoids repeating a caption.
const VisibleMediaCaptions = struct {
    a: std.mem.Allocator,
    media: []const model.Media,
    seen: []bool,
    inline_seen: []bool,
    owners: std.StringHashMap(usize),
    run: std.ArrayList(u8) = .empty,
    enabled: bool,
    const prefix = "wikidict-media-file-";

    fn init(a: std.mem.Allocator, media: []const model.Media, enabled: bool) !VisibleMediaCaptions {
        const observe = enabled and media.len != 0;
        var result: VisibleMediaCaptions = .{
            .a = a,
            .media = media,
            .seen = try a.alloc(bool, if (observe) media.len else 0),
            .inline_seen = try a.alloc(bool, if (observe) media.len else 0),
            .owners = std.StringHashMap(usize).init(a),
            .enabled = observe,
        };
        @memset(result.seen, false);
        @memset(result.inline_seen, false);
        if (observe) for (media, 0..) |item, index| {
            // Larger keys cannot occur in the codec's bounded classes string.
            if (item.file.len == 0 or item.file.len > (32 * 1024 * 1024 - prefix.len) / 2) continue;
            const key = try a.alloc(u8, prefix.len + item.file.len * 2);
            @memcpy(key[0..prefix.len], prefix);
            const hex = "0123456789abcdef";
            for (item.file, 0..) |byte, n| {
                key[prefix.len + 2 * n] = hex[byte >> 4];
                key[prefix.len + 2 * n + 1] = hex[byte & 15];
            }
            try result.owners.put(key, index);
        };
        return result;
    }
    fn owner(self: *const VisibleMediaCaptions, span: model.Span) ?usize {
        var tokens = std.mem.tokenizeAny(u8, span.classes, " \t\r\n\x0b\x0c");
        var marked = false;
        var selected: ?[]const u8 = null;
        var count: usize = 0;
        while (tokens.next()) |token| {
            if (std.mem.eql(u8, token, "wikidict-media")) marked = true;
            if (std.mem.startsWith(u8, token, prefix)) {
                count += 1;
                selected = token;
            }
        }
        if (!marked) return null;
        // A present bad, unknown or duplicate owner is authoritative refusal.
        if (count != 0) return if (count == 1) self.owners.get(selected.?) else null;
        if (span.kind != .link and span.kind != .line_break) return null;
        if (!std.ascii.startsWithIgnoreCase(span.target, "File:") and
            !std.ascii.startsWithIgnoreCase(span.target, "Image:")) return null;
        const file = span.target[(std.mem.indexOfScalar(u8, span.target, ':') orelse return null) + 1 ..];
        for (self.media, 0..) |item, index| {
            if (file.len != item.file.len) continue;
            var equal = true;
            for (file, item.file) |left, right| if ((if (left == '_') @as(u8, ' ') else left) !=
                (if (right == '_') @as(u8, ' ') else right))
            {
                equal = false;
                break;
            };
            if (equal) return index;
        }
        return null;
    }
    const Words = struct {
        text: []const u8,
        pos: usize = 0,
        fn whitespace(byte: u8) bool {
            // terminalText escapes CR/VT/FF instead of displaying whitespace.
            return byte == ' ' or byte == '\t' or byte == '\n';
        }
        fn next(self: *Words) ?[]const u8 {
            while (self.pos < self.text.len and whitespace(self.text[self.pos])) self.pos += 1;
            const start = self.pos;
            while (self.pos < self.text.len and !whitespace(self.text[self.pos])) self.pos += 1;
            return if (start == self.pos) null else self.text[start..self.pos];
        }
    };
    fn sameCaption(left: []const u8, right: []const u8) bool {
        var a: Words = .{ .text = left };
        var b: Words = .{ .text = right };
        var nonempty = false;
        while (a.next()) |word| {
            const other = b.next() orelse return false;
            if (!std.mem.eql(u8, word, other)) return false;
            nonempty = true;
        }
        return nonempty and b.next() == null;
    }
    fn finish(self: *VisibleMediaCaptions, index: ?usize) void {
        if (index) |owned| for (self.media, 0..) |item, n| {
            if (std.mem.eql(u8, item.file, self.media[owned].file) and sameCaption(self.run.items, item.caption))
                self.seen[n] = true;
        };
        self.run.clearRetainingCapacity();
    }
    fn observeSpans(self: *VisibleMediaCaptions, spans: []const model.Span) anyerror!void {
        if (!self.enabled) return;
        if (hasRecursiveSpans(spans)) {
            var fallback = try RubyFallbackView.init(self.a, spans);
            defer fallback.deinit();
            return self.observeSpans(fallback.values);
        }
        var current: ?usize = null;
        for (spans) |span| {
            if (span.image) |image| {
                self.finish(current);
                current = null;
                for (self.media, 0..) |item, index| {
                    if (item.kind == .image and std.mem.eql(u8, item.file, image.file)) {
                        self.inline_seen[index] = true;
                        if (image.alt) |alt| {
                            if (alt.len != 0 and sameCaption(alt, item.caption)) self.seen[index] = true;
                        }
                    }
                }
                continue;
            }
            const next = self.owner(span);
            // Equal Media.file records share ownership, not their caption text.
            const same = if (current != null and next != null)
                std.mem.eql(u8, self.media[current.?].file, self.media[next.?].file)
            else
                false;
            if (!same) self.finish(current);
            current = next;
            if (next != null) {
                if (span.kind == .line_break) try self.run.append(self.a, '\n') else try self.run.appendSlice(self.a, span.text);
                // SpanCursor emits the decoded trail after a break as well.
                try self.run.appendSlice(self.a, span.trail);
            }
        }
        self.finish(current);
    }
    const Observer = struct {
        owner: *VisibleMediaCaptions,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            try self.owner.observeSpans(values);
            return false;
        }
    };
    fn observeTable(self: *VisibleMediaCaptions, table: model.Table, parent_depth: usize) anyerror!void {
        if (!self.enabled) return;
        var observer: Observer = .{ .owner = self };
        _ = try visitTableSpanListsAtDepth(table, &observer, parent_depth);
    }
    fn observeBlocks(self: *VisibleMediaCaptions, blocks: []const model.Block) anyerror!void {
        return self.observeBlocksAtDepth(blocks, 0);
    }
    fn observeBlocksAtDepth(self: *VisibleMediaCaptions, blocks: []const model.Block, depth: usize) anyerror!void {
        if (!self.enabled) return;
        var observer: Observer = .{ .owner = self };
        _ = try visitBlockSpanLists(blocks, &observer, depth);
    }
    fn emitSpans(self: *VisibleMediaCaptions, w: *std.Io.Writer, values: []const model.Span, color: bool, projection: ?*PoemProjection) !void {
        try spansTextProjected(w, values, color, projection);
        try self.observeSpans(values);
    }
    fn emitBlocks(self: *VisibleMediaCaptions, w: *std.Io.Writer, values: []const model.Block, color: bool, projection: ?*PoemProjection) !void {
        try blocksTextProjected(w, values, color, projection);
        try self.observeBlocks(values);
    }
    fn emitSenseBullet(self: *VisibleMediaCaptions, w: *std.Io.Writer, block: model.Block, color: bool, projection: ?*PoemProjection) !void {
        try blocksTextInContext(w, &.{block}, color, projection, .{
            .columns = if (projection) |p| p.table_columns else null, .quotation_bullet = true,
        });
        try self.observeBlocks(&.{block});
    }
    fn emitSection(self: *VisibleMediaCaptions, w: *std.Io.Writer, value: model.Section, color: bool, projection: ?*PoemProjection) !void {
        try sectionTextProjected(w, value, color, projection);
        // The companion, if any, was emitted as the section label instead.
        try self.observeBlocks(value.blocks);
    }
    fn emitLabel(self: *VisibleMediaCaptions, w: *std.Io.Writer, value: model.Section, color: bool, projection: ?*PoemProjection) !void {
        try sectionLabelProjected(w, value, color, projection);
        if (sectionHeadingCompanion(value)) |values| try self.observeSpans(values);
    }
};

// Reference bodies are emitted once by entryMetadataProjected. Suppress only
// an empty leaf placeholder when those bodies exist; retain parent headings.
fn emptyReferencePlaceholder(entry: model.Entry, index: usize) bool {
    const section = entry.sections[index];
    if (entry.references.len == 0 or section.blocks.len != 0 or !std.mem.eql(u8, section.title, "References")) return false;
    return index + 1 == entry.sections.len or entry.sections[index + 1].level <= section.level;
}

fn organizationSuffix(paths: []const []const usize, index: usize) ![]const usize {
    if (paths.len == 0) return &.{};
    if (index >= paths.len) return error.InvalidPresentation;
    return paths[index];
}
fn organizationBlock(blocks: []const model.Block, root: usize, suffix: []const usize) !model.Block {
    const value = @import("blob_encoder").presentation_types.resolveBlockPath(blocks, root, suffix) orelse return error.InvalidPresentation;
    return value.*;
}
fn organizationAddressBefore(left: usize, left_path: []const usize, right: usize, right_path: []const usize) bool {
    if (left != right) return left < right;
    for (left_path[0..@min(left_path.len, right_path.len)], right_path[0..@min(left_path.len, right_path.len)]) |a, z| if (a != z) return a < z;
    return left_path.len < right_path.len;
}

pub fn firstDefinition(blocks: []const model.Block, depth: usize) ?model.Block {
    if (depth > @import("blob_encoder").presentation_types.max_content_depth) return null;
    for (blocks) |block| {
        if (block.kind == .definition) return block;
        if (ContainerTypes.contentBox(block)) |box| if (firstDefinition(box.blocks, depth + 1)) |found| return found;
    }
    return null;
}

fn sectionDefinitionSummary(w: *std.Io.Writer, section: model.Section, color: bool, projection: ?*PoemProjection, captions: *VisibleMediaCaptions, leading_gap: bool) !void {
    var heading = false;
    for (section.blocks) |block| if (firstDefinition(&.{block}, 0) != null) {
        if (!heading) {
            if (leading_gap) try w.writeByte('\n');
            if (section.heading_style != null) {
                _ = try sectionHeadingTextProjected(w, section, color, projection, "", "");
                if (sectionHeadingCompanion(section)) |spans| try captions.observeSpans(spans);
            } else {
                try terminalText(w, section.title);
                try w.writeByte('\n');
            }
            heading = true;
        }
        try captions.emitBlocks(w, &.{block}, color, projection);
    };
}

// Terminal text cannot select an authored font family. Project the same compiled
// content and actions, with one explicit notice, without rewriting Stored data.
const terminal_font_family_notice = "[font selection unavailable; preserving semantic text]\n";
fn entryFontFamilyProjection(w: *std.Io.Writer, entry: model.Entry) !void {
    if (@import("blob_encoder").presentation_codec.hasExtendedFontFamilies(entry.display_title, entry.sections, entry.preamble_spans, entry.references))
        try w.writeAll(terminal_font_family_notice);
}

pub fn emptyLanguageBody(entry: model.Entry) bool {
    return entry.kind == .language and entry.alias == null and entry.sections.len == 0 and
        entry.preamble_spans.len == 0 and entry.references.len == 0 and entry.media.len == 0 and
        entry.organization.lexemes.len == 0 and entry.organization.other_sections.len == 0;
}

pub fn writeEmptyLanguageNotice(w: *std.Io.Writer, entry: model.Entry) !void {
    if (emptyLanguageBody(entry)) try w.writeAll("\nNo entry content in this dictionary.\n");
}

pub fn entryText(w: *std.Io.Writer, entry: model.Entry, color: bool) !void {
    return entryTextWithDetails(w, entry, color, true);
}

pub fn entryTextWithDetails(w: *std.Io.Writer, entry: model.Entry, color: bool, details: bool) !void {
    try entryTextWithDetailsProjected(w, entry, color, details, null);
    try writeEmptyLanguageNotice(w, entry);
}

test "plain lookup explains empty language entries in brief and detailed output" {
    const entry: model.Entry = .{ .kind = .language, .title = "czytać", .language = "polski", .language_code = "pl" };
    for ([_]bool{ false, true }) |details| {
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer text.deinit();
        try entryTextWithDetails(&text.writer, entry, false, details);
        try std.testing.expectEqualStrings("czytać  / polski\n\nNo entry content in this dictionary.\n", text.written());
    }
    var alias = entry;
    alias.alias = .{ .xml_target = "czyta", .target_title = "czyta", .fragment = "" };
    try std.testing.expect(!emptyLanguageBody(alias));
}

pub fn entryTextWithDetailsProjected(w: *std.Io.Writer, entry: model.Entry, color: bool, details: bool, projection: ?*PoemProjection) !void {
    if (entry.body_adjoining != null) return error.UnsupportedBodyAdjoining;
    const styled_headings = try entrySectionHeadingsPreflight(entry);
    try entryFontFamilyProjection(w, entry);
    if (styled_headings) try w.writeAll(terminal_heading_notice);
    var caption_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer caption_arena.deinit();
    var captions = try VisibleMediaCaptions.init(caption_arena.allocator(), entry.media, details);
    if (color) try w.writeAll("\x1b[1;36m");
    if (entry.display_title.len != 0)
        try captions.emitSpans(w, entry.display_title, color, projection)
    else
        try terminalText(w, entry.title);
    if (color) try w.writeAll("\x1b[0m");
    try w.writeAll("  / ");
    try terminalText(w, entry.language orelse @tagName(entry.kind));
    try w.writeByte('\n');
    if ((details or entry.kind == .alias or entry.kind == .supplemental) and entry.preamble_spans.len != 0) {
        try captions.emitSpans(w, entry.preamble_spans, color, projection);
        try w.writeByte('\n');
    }
    const organization = entry.organization;
    // An authored part of speech can have no meanings. Brief output must not
    // hide its stored body merely because that organization is now available.
    const summary_without_senses = organization.lexemes.len != 0 and !details and entry.kind == .language and blk: {
        for (organization.lexemes) |lexeme| if (lexeme.definitions.len != 0) break :blk false;
        break :blk true;
    };
    if (organization.lexemes.len == 0 or summary_without_senses) {
        const has_definitions = blk: {
            for (entry.sections) |section| for (section.blocks) |block| {
                if (firstDefinition(&.{block}, 0) != null) break :blk true;
            };
            break :blk false;
        };
        // Supplemental sections are the document body, not lexical supporting details.
        // Language entries still use their existing selective-definition summary.
        const show_sections = details or entry.kind == .supplemental or summary_without_senses or (entry.kind == .language and !has_definitions);
        for (entry.sections, 0..) |section, index| {
            if (details and emptyReferencePlaceholder(entry, index)) continue;
            if (!show_sections) {
                try sectionDefinitionSummary(w, section, color, projection, &captions, false);
                continue;
            }
            if (std.mem.eql(u8, section.title, entry.language orelse "") and sectionHeadingCompanion(section) == null)
                try captions.emitBlocks(w, section.blocks, color, projection)
            else
                try captions.emitSection(w, section, color, projection);
        }
    } else {
        var emitted_section_titles: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer emitted_section_titles.deinit(caption_arena.allocator());
        for (organization.lexemes, 0..) |lexeme, l| {
            var seen = false;
            for (organization.lexemes[0..l]) |previous| if (std.mem.eql(u8, previous.kind, lexeme.kind) and std.mem.eql(u8, previous.language, lexeme.language)) {
                seen = true;
                break;
            };
            if (seen) continue;
            var per_part_headers = false;
            if (details) for (organization.lexemes) |part| {
                if (std.mem.eql(u8, part.kind, lexeme.kind) and std.mem.eql(u8, part.language, lexeme.language) and
                    sectionHeadingCompanion(entry.sections[part.section]) != null)
                {
                    per_part_headers = true;
                    break;
                }
            };
            if (!per_part_headers) {
                try w.writeByte('\n');
                if (color) try w.writeAll("\x1b[1m");
                try terminalText(w, lexeme.kind);
                if (lexeme.language.len != 0 and !std.mem.eql(u8, lexeme.language, entry.language orelse "")) {
                    try w.writeAll(" / ");
                    try terminalText(w, lexeme.language);
                }
                if (color) try w.writeAll("\x1b[0m");
                try w.writeByte('\n');
            }
            for (organization.lexemes) |part| {
                if (!std.mem.eql(u8, part.kind, lexeme.kind) or !std.mem.eql(u8, part.language, lexeme.language)) continue;
                const section = entry.sections[part.section];
                const companion = sectionHeadingCompanion(section);
                const rendered_companion = per_part_headers and companion != null;
                if (per_part_headers and section.heading_style != null) {
                    var suffix: std.Io.Writer.Allocating = .init(caption_arena.allocator());
                    defer suffix.deinit();
                    if (part.language.len != 0 and !std.mem.eql(u8, part.language, entry.language orelse "")) {
                        try suffix.writer.writeAll(" / ");
                        try terminalText(&suffix.writer, part.language);
                    }
                    try w.writeByte('\n');
                    _ = try sectionHeadingTextProjected(w, section, color, projection, "", suffix.written());
                    if (companion) |spans| try captions.observeSpans(spans);
                } else if (per_part_headers) {
                    try w.writeByte('\n');
                    if (color) try w.writeAll("\x1b[1m");
                    if (companion != null) try captions.emitLabel(w, section, color, projection) else try terminalText(w, part.kind);
                    if (part.language.len != 0 and !std.mem.eql(u8, part.language, entry.language orelse "")) {
                        try w.writeAll(" / ");
                        try terminalText(w, part.language);
                    }
                    if (color) try w.writeAll("\x1b[0m");
                    try w.writeByte('\n');
                }
                // The group label describes the lexeme. Its section can also have
                // an authored title, even when the heading has no rich spans.
                if (details and section.level > 0 and section.title.len != 0 and
                    !std.mem.eql(u8, section.title, part.kind) and
                    !(per_part_headers and (companion != null or section.heading_style != null)))
                {
                    const seen_title = try emitted_section_titles.getOrPut(caption_arena.allocator(), part.section);
                    if (!seen_title.found_existing) {
                        _ = try sectionHeadingTextProjected(w, section, color, projection, "", "");
                    }
                }
                if (details) if (part.etymology) |e| {
                    try w.writeAll("  [");
                    try terminalText(w, entry.sections[e].title);
                    try w.writeAll("]\n");
                };
                if (details) for (part.introduction, 0..) |i, path_index| {
                    const suffix = try organizationSuffix(part.introduction_paths, path_index);
                    if (rendered_companion and i == 0 and suffix.len == 0) continue;
                    try captions.emitBlocks(w, &.{try organizationBlock(section.blocks, i, suffix)}, color, projection);
                };
                for (part.definitions) |sense| {
                    try captions.emitBlocks(w, &.{try organizationBlock(section.blocks, sense.block, sense.block_path)}, color, projection);
                    if (details) {
                        // Each detail stream follows source order. Merge them so
                        // nested list children stay after their containing item.
                        const bullet_end = if (sense.block_path.len == 0)
                            senseBulletEnd(section.blocks, sense.block) else sense.block;
                        const streams = [_][]const usize{ sense.examples, sense.notes, sense.quotations };
                        const paths = [_][]const []const usize{ sense.example_paths, sense.note_paths, sense.quotation_paths };
                        var positions = [_]usize{ 0, 0, 0 };
                        while (true) {
                            var selected: ?usize = null;
                            for (streams, 0..) |stream, stream_index| {
                                if (positions[stream_index] == stream.len) continue;
                                if (selected == null or organizationAddressBefore(stream[positions[stream_index]], try organizationSuffix(paths[stream_index], positions[stream_index]), streams[selected.?][positions[selected.?]], try organizationSuffix(paths[selected.?], positions[selected.?]))) selected = stream_index;
                            }
                            const stream_index = selected orelse break;
                            const i = streams[stream_index][positions[stream_index]];
                            const suffix = try organizationSuffix(paths[stream_index], positions[stream_index]);
                            positions[stream_index] += 1;
                            const detail = try organizationBlock(section.blocks, i, suffix);
                            if (stream_index == 2 and suffix.len == 0 and sense.block < i and i < bullet_end and plainSenseBullet(detail)) {
                                try captions.emitSenseBullet(w, detail, color, projection);
                            } else try captions.emitBlocks(w, &.{detail}, color, projection);
                        }
                    }
                }
                if (details) {
                    for (part.other_blocks, 0..) |i, path_index| {
                        const suffix = try organizationSuffix(part.other_block_paths, path_index);
                        if (rendered_companion and i == 0 and suffix.len == 0) continue;
                        try captions.emitBlocks(w, &.{try organizationBlock(section.blocks, i, suffix)}, color, projection);
                    }
                    for (part.related_sections) |i| {
                        if (!emptyReferencePlaceholder(entry, i)) try captions.emitSection(w, entry.sections[i], color, projection);
                    }
                }
            }
        }
        if (details) {
            for (organization.other_sections) |i| {
                if (!emptyReferencePlaceholder(entry, i)) try captions.emitSection(w, entry.sections[i], color, projection);
            }
        } else {
            // Partial organization must not hide meanings in unclassified
            // sections. Keep their authored headings and the same selective
            // definition projection used when no lexemes were recognized.
            for (entry.sections, 0..) |section, i| {
                if (std.mem.indexOfScalar(usize, organization.other_sections, i) == null) continue;
                var claimed = false;
                for (organization.lexemes) |part| if (part.section == i) { claimed = true; break; };
                if (!claimed) try sectionDefinitionSummary(w, section, color, projection, &captions, true);
            }
        }
    }
    if (projection) |p| if (p.float_flow) |flow| try flow.stop();
    if (details) try entryMetadataProjected(w, entry, color, projection, &captions);
}

fn visitTableSpanLists(table: model.Table, visitor: anytype) anyerror!bool {
    return visitTableSpanListsAtDepth(table, visitor, 0);
}
fn visitTableSpanListsAtDepth(table: model.Table, visitor: anytype, parent_depth: usize) anyerror!bool {
    return visitTableSpanListsContent(table, visitor, parent_depth, 0);
}
fn visitFigureSpanLists(figure: anytype, visitor: anytype, table_depth: usize, content_depth: usize) anyerror!bool {
    if (try visitSpanListsAt(&.{figure.content.span()}, visitor, content_depth)) return true;
    if (figure.caption_blocks) |blocks| {
        if (figure.caption.len != 0 or content_depth >= 16) return error.InvalidPresentation;
        return visitBlockSpanListsContent(blocks, visitor, table_depth, content_depth + 1);
    }
    return visitSpanListsAt(figure.caption, visitor, content_depth);
}
fn visitTableSpanListsContent(table: model.Table, visitor: anytype, parent_depth: usize, content_depth: usize) anyerror!bool {
    if (parent_depth >= @import("blob_encoder").presentation_types.max_table_depth) return error.InvalidPresentation;
    const depth = parent_depth + 1;
    const caption_blocks: ?[]const model.Block = if (comptime @hasField(model.Table, "caption_blocks")) table.caption_blocks else null;
    if (caption_blocks) |blocks| {
        if (table.caption.len != 0 or content_depth >= 16) return error.InvalidPresentation;
        if (try visitBlockSpanListsContent(blocks, visitor, depth, content_depth + 1)) return true;
    } else if (try visitSpanListsAt(table.caption, visitor, content_depth)) return true;
    for (table.rows) |row| for (row.cells) |cell| {
        if (cell.blocks) |blocks| {
            if (try visitBlockSpanListsContent(blocks, visitor, depth, content_depth)) return true;
        } else {
            if (try visitSpanListsAt(cell.spans, visitor, content_depth)) return true;
            if (cell.nested_table) |child| if (try visitTableSpanListsContent(child, visitor, depth, content_depth)) return true;
        }
    };
    return false;
}
fn visitBlockSpanLists(blocks: []const model.Block, visitor: anytype, depth: usize) anyerror!bool {
    return visitBlockSpanListsContent(blocks, visitor, depth, 0);
}
fn visitBlockSpanListsContent(blocks: []const model.Block, visitor: anytype, depth: usize, content_depth: usize) anyerror!bool {
    for (blocks) |block| {
        if (block.description_body != null or block.container != null or block.kind == .container) {
            const box = ContainerTypes.contentBox(block) orelse return error.InvalidPresentation;
            const valid = if (block.description_body != null)
                ContainerTypes.validDescriptionOwner(block) and ContainerTypes.validContainerHeader(box) else containerValidBlock(block);
            if (!valid or content_depth >= ContainerTypes.max_content_depth) return error.InvalidPresentation;
            if (try visitBlockSpanListsContent(box.blocks, visitor, depth, content_depth + 1)) return true;
            continue;
        }
        if (comptime @hasField(model.Block, "flow")) if (block.flow) |parts| {
            if (content_depth >= 16 or block.spans.len != 0) return error.InvalidPresentation;
            if (try visitFlowSpanLists(parts, visitor, depth, content_depth + 1)) return true;
            continue;
        };
        if (comptime @hasField(model.Block, "figure")) if (block.figure) |figure| {
            if (block.spans.len != 0) return error.InvalidPresentation;
            if (try visitFigureSpanLists(figure, visitor, depth, content_depth)) return true;
            continue;
        };
        if (try visitSpanListsAt(block.spans, visitor, content_depth)) return true;
        if (block.table) |table| if (try visitTableSpanListsContent(table, visitor, depth, content_depth)) return true;
    }
    return false;
}

fn visitFlowSpanLists(parts: anytype, visitor: anytype, table_depth: usize, content_depth: usize) anyerror!bool {
    const T = @import("blob_encoder").presentation_types;
    for (parts) |part| {
        if (!T.validFlowPart(part)) return error.InvalidPresentation;
        switch (part.kind) {
            .@"inline" => if (try visitSpanListsAt(part.spans, visitor, content_depth)) return true,
            .figure => if (try visitFigureSpanLists(part.figure.?, visitor, table_depth, content_depth)) return true,
            .scope => {
                if (content_depth >= 16) return error.InvalidPresentation;
                if (try visitFlowSpanLists(part.scope.?.parts, visitor, table_depth, content_depth + 1)) return true;
            },
        }
    }
    return false;
}

// The details view visits compiled span lists without changing body text or links.
fn visitEntrySpanLists(entry: model.Entry, visitor: anytype) !bool {
    var adapter: RubySpanObserver(@TypeOf(visitor)) = .{ .inner = visitor };
    return visitEntrySpanListsIn(entry, &adapter);
}
fn visitEntrySpanListsIn(entry: model.Entry, visitor: anytype) !bool {
    if (try visitor.spans(entry.display_title)) return true;
    if (try visitor.spans(entry.preamble_spans)) return true;
    for (entry.sections) |section| if (try visitBlockSpanLists(section.blocks, visitor, 0)) return true;
    for (entry.references) |reference| {
        if (reference.blocks) |blocks| {
            if (reference.spans.len != 0) return error.InvalidPresentation;
            if (try visitBlockSpanLists(blocks, visitor, 0)) return true;
        } else if (try visitor.spans(reference.spans)) return true;
    }
    return false;
}

pub const MediaOccurrence = enum { absent, authored, static_poster };

/// A compiled image occurrence supplies the source lookup authority for the
/// exact filename selected from the media catalogue.
pub fn imageMediaOccurrence(entry: model.Entry, file: []const u8) !MediaOccurrence {
    const T = @import("blob_encoder").presentation_types;
    const Visitor = struct {
        file: []const u8,
        occurrence: MediaOccurrence = .absent,

        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.image) |image| {
                if (!std.mem.eql(u8, image.file, self.file)) continue;
                if (!T.validInlineImage(image)) return error.InvalidPresentation;
                if (image.static_poster != null) {
                    self.occurrence = .static_poster;
                    return true;
                }
                self.occurrence = .authored;
            };
            return false;
        }
    };
    var visitor: Visitor = .{ .file = file };
    _ = try visitEntrySpanLists(entry, &visitor);
    return visitor.occurrence;
}

/// Data-only resource preflight. The ordinary media helper has no verified
/// static-poster PNG policy, so preserve text and refuse before starting a job.
pub fn mediaRequiresPoster(entry: model.Entry, file: []const u8) !bool {
    return (try imageMediaOccurrence(entry, file)) == .static_poster;
}

const Abbreviation = struct { label: []const u8, explanation: []const u8 };
const AbbreviationContext = struct {
    pub fn hash(_: @This(), item: Abbreviation) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, item.label), item.explanation);
    }
    pub fn eql(_: @This(), lhs: Abbreviation, rhs: Abbreviation) bool {
        return std.mem.eql(u8, lhs.label, rhs.label) and std.mem.eql(u8, lhs.explanation, rhs.explanation);
    }
};
const Abbreviations = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Abbreviation) = .empty,
    seen: std.HashMapUnmanaged(Abbreviation, void, AbbreviationContext, 80) = .empty,

    fn init(allocator: std.mem.Allocator, entry: model.Entry) !Abbreviations {
        var result: Abbreviations = .{ .allocator = allocator };
        errdefer result.deinit();
        _ = try visitEntrySpanLists(entry, &result);
        return result;
    }
    fn deinit(self: *Abbreviations) void {
        self.seen.deinit(self.allocator);
        for (self.items.items) |item| self.allocator.free(item.label);
        self.items.deinit(self.allocator);
    }
    fn add(self: *Abbreviations, text: []const u8, explanation: []const u8) !void {
        const label = std.mem.trim(u8, text, " \t\r\n");
        if (label.len == 0 or self.seen.contains(.{ .label = label, .explanation = explanation })) return;
        try self.seen.ensureUnusedCapacity(self.allocator, 1);
        const owned_label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_label);
        const item: Abbreviation = .{ .label = owned_label, .explanation = explanation };
        try self.items.append(self.allocator, item);
        self.seen.putAssumeCapacityNoClobber(item, {});
    }
    fn spans(self: *Abbreviations, values: []const model.Span) !bool {
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(self.allocator);
        var at: usize = 0;
        while (at < values.len) {
            const explanation = values[at].explanation;
            if ((values[at].inline_action_group != null or RubyTypes.spanHasInlineBoxGroup(values[at]) or RubyTypes.spanHasClippedAbsolute(values[at])) and explanation.len != 0) {
                var grouped_label: std.Io.Writer.Allocating = .init(self.allocator);
                defer grouped_label.deinit();
                try spansSemanticPlainText(&grouped_label.writer, values[at .. at + 1]);
                try self.add(grouped_label.written(), explanation);
                at += 1;
                continue;
            }
            if (explanation.len == 0) {
                at += 1;
                continue;
            }
            label.clearRetainingCapacity();
            // Formatting may split an abbreviation into adjacent spans. A new
            // span list is a structural boundary, even if its explanation matches.
            while (at < values.len and values[at].inline_action_group == null and !RubyTypes.spanHasInlineBoxGroup(values[at]) and !RubyTypes.spanHasClippedAbsolute(values[at]) and std.mem.eql(u8, values[at].explanation, explanation)) : (at += 1) {
                const value = values[at];
                if (value.kind == .line_break) try label.append(self.allocator, '\n') else try label.appendSlice(self.allocator, value.text);
                try label.appendSlice(self.allocator, value.trail);
            }
            try self.add(label.items, explanation);
        }
        return false;
    }
    fn write(self: *const Abbreviations, w: *std.Io.Writer) !void {
        if (self.items.items.len == 0) return;
        try w.writeAll("\nAbbreviations\n");
        for (self.items.items) |item| {
            try terminalText(w, item.label);
            try w.writeAll(": ");
            try terminalText(w, item.explanation);
            try w.writeByte('\n');
        }
    }
};

fn entryHasAbbreviations(entry: model.Entry) bool {
    const Presence = struct {
        fn spans(_: *@This(), values: []const model.Span) error{InvalidPresentation}!bool {
            for (values) |value| {
                if ((value.inline_action_group != null or RubyTypes.spanHasInlineBoxGroup(value) or RubyTypes.spanHasClippedAbsolute(value)) and value.explanation.len != 0 and try spansPresentIn(&.{value}, false)) return true;
                if (value.explanation.len != 0 and
                    ((value.kind != .line_break and std.mem.trim(u8, value.text, " \t\r\n").len != 0) or
                        std.mem.trim(u8, value.trail, " \t\r\n").len != 0)) return true;
            }
            return false;
        }
    };
    var presence: Presence = .{};
    return visitEntrySpanLists(entry, &presence) catch unreachable;
}

// Generic HTML advisory titles remain a separate type from abbreviation
// expansions. They are details only: never mutate main text, links or numbering.
const Advisory = struct { label: []const u8, tooltip: []const u8 };
const AdvisoryContext = struct {
    pub fn hash(_: @This(), item: Advisory) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, item.label), item.tooltip);
    }
    pub fn eql(_: @This(), lhs: Advisory, rhs: Advisory) bool {
        return std.mem.eql(u8, lhs.label, rhs.label) and std.mem.eql(u8, lhs.tooltip, rhs.tooltip);
    }
};
fn effectiveAdvisory(span: model.Span) ?[]const u8 {
    // An image's own explicit title overrides enclosing advice; empty suppresses
    // it, while nonempty own advice remains available through Text details.
    var optional = span.tooltip;
    if (span.image) |image| if (image.tooltip) |own| { optional = own; };
    const value = optional orelse return null;
    return if (value.len == 0) null else value;
}
const Advisories = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Advisory) = .empty,
    seen: std.HashMapUnmanaged(Advisory, void, AdvisoryContext, 80) = .empty,
    fn init(allocator: std.mem.Allocator, entry: model.Entry) !Advisories {
        var result: Advisories = .{ .allocator = allocator };
        errdefer result.deinit();
        _ = try visitEntrySpanLists(entry, &result);
        return result;
    }
    fn deinit(self: *Advisories) void {
        self.seen.deinit(self.allocator);
        for (self.items.items) |item| self.allocator.free(item.label);
        self.items.deinit(self.allocator);
    }
    fn add(self: *Advisories, text: []const u8, tooltip: []const u8) !void {
        const label = std.mem.trim(u8, text, " \t\r\n");
        if (self.seen.contains(.{ .label = label, .tooltip = tooltip })) return;
        try self.seen.ensureUnusedCapacity(self.allocator, 1);
        const owned_label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_label);
        const item: Advisory = .{ .label = owned_label, .tooltip = tooltip };
        try self.items.append(self.allocator, item);
        self.seen.putAssumeCapacityNoClobber(item, {});
    }
    fn spans(self: *Advisories, values: []const model.Span) !bool {
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(self.allocator);
        var at: usize = 0;
        while (at < values.len) {
            const tooltip = effectiveAdvisory(values[at]) orelse { at += 1; continue; };
            if (values[at].inline_action_group != null or RubyTypes.spanHasInlineBoxGroup(values[at]) or RubyTypes.spanHasClippedAbsolute(values[at])) {
                var grouped_label: std.Io.Writer.Allocating = .init(self.allocator);
                defer grouped_label.deinit();
                try spansSemanticPlainText(&grouped_label.writer, values[at .. at + 1]);
                try self.add(grouped_label.written(), tooltip);
                at += 1;
                continue;
            }
            label.clearRetainingCapacity();
            while (at < values.len) : (at += 1) {
                const candidate = effectiveAdvisory(values[at]) orelse break;
                if (values[at].inline_action_group != null or RubyTypes.spanHasInlineBoxGroup(values[at]) or RubyTypes.spanHasClippedAbsolute(values[at]) or !std.mem.eql(u8, candidate, tooltip)) break;
                const value = values[at];
                if (value.kind == .line_break) try label.append(self.allocator, '\n') else try label.appendSlice(self.allocator, value.text);
                try label.appendSlice(self.allocator, value.trail);
                if (value.image) |image| {
                    // This is details context only: do not invent/change alt,
                    // body glyphs, selection or the image's navigation action.
                    const alt = image.alt orelse "";
                    try label.appendSlice(self.allocator, if (std.mem.trim(u8, alt, " \t\r\n").len != 0) alt else image.file);
                }
            }
            // Description-only rows preserve valid advice on empty/whitespace
            // or break ranges without fabricating visible inline characters.
            try self.add(label.items, tooltip);
        }
        return false;
    }
    fn write(self: *const Advisories, w: *std.Io.Writer) !void {
        if (self.items.items.len == 0) return;
        try w.writeAll("\nText details\n");
        for (self.items.items) |item| {
            if (item.label.len != 0) {
                try terminalText(w, item.label);
                try w.writeAll(": ");
            }
            try terminalText(w, item.tooltip);
            try w.writeByte('\n');
        }
    }
};
fn entryHasAdvisories(entry: model.Entry) bool {
    const Presence = struct {
        fn spans(_: *@This(), values: []const model.Span) error{}!bool {
            for (values) |value| if (effectiveAdvisory(value) != null) return true;
            return false;
        }
    };
    var presence: Presence = .{};
    return visitEntrySpanLists(entry, &presence) catch unreachable;
}

fn entryMetadataProjected(w: *std.Io.Writer, entry: model.Entry, color: bool, projection: ?*PoemProjection, captions: *VisibleMediaCaptions) !void {
    if (projection) |p| if (p.float_flow) |flow| try flow.stop();
    // These references are emitted by this same details route below.
    for (entry.references) |ref| {
        if (ref.blocks) |blocks| {
            if (ref.spans.len != 0) return error.InvalidPresentation;
            try captions.observeBlocks(blocks);
        } else try captions.observeSpans(ref.spans);
    }
    if (entry.media.len != 0) {
        try w.writeAll("\nMedia\n");
        for (entry.media, 0..) |media, media_index| {
            try w.print("[{s}] ", .{@tagName(media.kind)});
            try terminalText(w, media.file);
            if (media.caption.len != 0 and !captions.seen[media_index]) {
                try w.writeAll(" — ");
                try terminalText(w, media.caption);
            }
            try w.writeByte('\n');
        }
    }
    if (entry.references.len != 0) {
        try w.writeAll("\nReferences\n");
        for (entry.references) |ref| {
            if (ref.kind == .note) {
                const ordinal = ref.group_number orelse return error.InvalidPresentation;
                if (ref.group.len == 0) try w.print("[{d}] ", .{ordinal}) else {
                    try w.writeByte('[');
                    try terminalText(w, ref.group);
                    try w.print(" {d}] ", .{ordinal});
                }
                if (ref.blocks) |blocks| {
                    if (blocks.len != 0 and blocks[0].table != null) try w.writeByte('\n');
                }
            }
            if (ref.blocks) |blocks| {
                if (ref.spans.len != 0) return error.InvalidPresentation;
                if (blocks.len == 0) try w.writeByte('\n') else try blocksTextProjected(w, blocks, color, projection);
            } else {
                try spansTextDisplayProjected(w, ref.spans, color, projection, true);
                try w.writeByte('\n');
            }
        }
    }
    var abbreviations = try Abbreviations.init(std.heap.smp_allocator, entry);
    defer abbreviations.deinit();
    try abbreviations.write(w);
    var advisories = try Advisories.init(std.heap.smp_allocator, entry);
    defer advisories.deinit();
    try advisories.write(w);
}

pub fn json(w: *std.Io.Writer, response: Response) !void {
    try std.json.Stringify.value(response, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

test "terminal output neutralizes control and bidi sequences without corrupting unicode" {
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    try terminalText(&w.writer, "é猫\x1b[2J\u{9b}31m\u{61c}a\u{200e}b\u{200f}c\u{2028}d\u{2029}e\u{202e}f\u{206a}g\u{206f}x");
    try std.testing.expectEqualStrings("é猫\\u{1b}[2J\\u{9b}31m\\u{61c}a\\u{200e}b\\u{200f}c\\u{2028}d\\u{2029}e\\u{202e}f\\u{206a}g\\u{206f}x", w.written());
}

test "JSON output is a complete versioned machine response" {
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    try json(&w.writer, .{ .operation = .search, .query = "a\"", .kind = .language, .language = "English", .record_count = 2, .total_matches = 0 });
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("dict.results.v1", parsed.value.object.get("schema").?.string);
}

test "human renderer consumes compiled spans only" {
    const spans = [_]model.Span{.{ .text = "A small feline.", .bold = true }};
    const blocks = [_]model.Block{.{ .kind = .definition, .depth = 1, .spans = &spans, .list_path = "#" }};
    const sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &blocks }};
    const senses = [_]model.Sense{.{ .block = 0 }};
    const lexemes = [_]model.Lexeme{.{ .language = "English", .kind = "Noun", .section = 0, .definitions = &senses }};
    const entry: model.Entry = .{ .title = "cat", .kind = .language, .language = "English", .sections = &sections, .organization = .{ .lexemes = &lexemes } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "A small feline.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "{{") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[[") == null);
}

test "detailed CLI keeps nested quotation children after their parent across detail streams" {
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .text = "INTRO" }} },
        .{ .kind = .definition, .depth = 1, .list_path = "#", .number = "1", .spans = &.{.{ .text = "SENSE_ONE" }} },
        .{ .kind = .quotation, .depth = 2, .list_path = "#*", .spans = &.{.{ .text = "QUOTE_PARENT", .italic = true }} },
        .{ .kind = .list_item, .depth = 3, .list_path = "#*#", .number = "1.1", .spans = &.{.{ .text = "NUMBERED_CHILD" }} },
        .{ .kind = .example, .depth = 2, .list_path = "#:", .spans = &.{.{ .text = "EXAMPLE_AFTER" }} },
        .{ .kind = .quotation, .depth = 2, .list_path = "#*", .spans = &.{.{ .text = "QUOTE_AFTER" }} },
        .{ .kind = .definition, .depth = 1, .list_path = "#", .number = "2", .spans = &.{.{ .text = "SENSE_TWO" }} },
        .{ .kind = .example, .depth = 2, .list_path = "#:", .spans = &.{.{ .text = "SECOND_EXAMPLE" }} },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "OTHER_BLOCK" }} },
    };
    const sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &blocks }};
    const senses = [_]model.Sense{
        .{ .block = 1, .examples = &.{4}, .notes = &.{3}, .quotations = &.{ 2, 5 } },
        .{ .block = 6, .examples = &.{7} },
    };
    const lexemes = [_]model.Lexeme{.{ .language = "English", .kind = "Noun", .section = 0, .definitions = &senses, .introduction = &.{0}, .other_blocks = &.{8} }};
    const entry: model.Entry = .{ .title = "nested", .kind = .language, .language = "English", .sections = &sections, .organization = .{ .lexemes = &lexemes } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |color| {
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, color, true);
        var position: usize = 0;
        for ([_][]const u8{ "INTRO", "SENSE_ONE", "QUOTE_PARENT", "NUMBERED_CHILD", "EXAMPLE_AFTER", "QUOTE_AFTER", "SENSE_TWO", "SECOND_EXAMPLE", "OTHER_BLOCK" }) |text| {
            const found = std.mem.indexOfPos(u8, out.written(), position, text);
            try std.testing.expect(found != null);
            position = found.? + text.len;
        }
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "      1.1. NUMBERED_CHILD") != null);
        if (color) try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[3m") != null);
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, color, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "SENSE_ONE") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "SENSE_TWO") != null);
        for ([_][]const u8{ "INTRO", "QUOTE_PARENT", "NUMBERED_CHILD", "EXAMPLE_AFTER", "QUOTE_AFTER", "SECOND_EXAMPLE", "OTHER_BLOCK" }) |text| try std.testing.expect(std.mem.indexOf(u8, out.written(), text) == null);
    }
}


test "default text retains unorganized nested lists without classifying meanings" {
    const headword = [_]model.Span{.{ .text = "assamese", .bold = true }};
    const meaning = [_]model.Span{.{ .kind = .link, .text = "অসমীয়া", .target = "অসমীয়া" }};
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &headword },
        .{ .kind = .list_item, .depth = 2, .list_path = ":#", .number = "1", .spans = &meaning },
    };
    const sections = [_]model.Section{
        .{ .level = 2, .title = "নাম", .blocks = &blocks },
        .{ .level = 2, .title = "বিশেষণ", .blocks = &blocks },
    };
    const entry: model.Entry = .{ .title = "assamese", .kind = .language, .language = "Unclassified", .sections = &sections };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryTextWithDetails(&out.writer, entry, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "নাম") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "বিশেষণ") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "1. অসমীয়া"));
    try std.testing.expect(blocks[1].kind == .list_item);
    try std.testing.expectEqualStrings(":#", blocks[1].list_path);
    try std.testing.expectEqual(@as(usize, 0), entry.organization.lexemes.len);
}

test "default text retains complete body when authored lexemes have no senses" {
    const sections = [_]model.Section{
        .{ .level = 2, .title = "English", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "ENTRY_PREFACE" }} }} },
        .{ .level = 3, .title = "Verb", .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "HEADWORD", .bold = true }} },
            .{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &.{.{ .text = "Meaning not yet supplied." }} },
        } },
        .{ .level = 4, .title = "Conjugation", .blocks = &.{.{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &.{.{ .kind = .link, .text = "FORMS", .target = "forms" }} }} },
        .{ .level = 3, .title = "Noun", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "NOUN_SUPPORT" }} }} },
    };
    const lexemes = [_]model.Lexeme{
        .{ .language = "English", .kind = "Verb", .section = 1, .introduction = &.{ 0, 1 }, .related_sections = &.{2} },
        .{ .language = "English", .kind = "Noun", .section = 3, .introduction = &.{0} },
    };
    var entry: model.Entry = .{ .title = "term", .kind = .language, .language = "English", .sections = &sections };
    var unorganized: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer unorganized.deinit();
    var organized: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer organized.deinit();
    for ([_]bool{ false, true }) |color| {
        unorganized.clearRetainingCapacity();
        organized.clearRetainingCapacity();
        entry.organization = .{};
        try entryTextWithDetails(&unorganized.writer, entry, color, true);
        entry.organization = .{ .lexemes = &lexemes, .other_sections = &.{0} };
        try entryTextWithDetails(&organized.writer, entry, color, false);
        try std.testing.expectEqualStrings(unorganized.written(), organized.written());
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, organized.written(), "Meaning not yet supplied."));
        for (entry.organization.lexemes) |lexeme| try std.testing.expectEqual(@as(usize, 0), lexeme.definitions.len);
    }
}

test "default summary keeps real senses when another authored lexeme has none" {
    const sections = [_]model.Section{
        .{ .level = 3, .title = "Verb", .blocks = &.{.{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &.{.{ .text = "Meaning not yet supplied." }} }} },
        .{ .level = 3, .title = "Noun", .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "NOUN_INTRODUCTION" }} },
            .{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &.{.{ .text = "The actual meaning." }} },
        } },
    };
    const lexemes = [_]model.Lexeme{
        .{ .language = "English", .kind = "Verb", .section = 0, .introduction = &.{0} },
        .{ .language = "English", .kind = "Noun", .section = 1, .introduction = &.{0}, .definitions = &.{.{ .block = 1 }} },
    };
    const entry: model.Entry = .{ .title = "term", .kind = .language, .language = "English", .sections = &sections, .organization = .{ .lexemes = &lexemes } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |color| {
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, color, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "The actual meaning.") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "NOUN_INTRODUCTION") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Meaning not yet supplied.") == null);
    }
}

test "default summary preserves unorganized definitions beside recognized lexemes once" {
    const sections = [_]model.Section{
        .{ .level = 3, .title = "Noun", .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "KNOWN_SUPPORT" }} },
            .{ .kind = .definition, .list_path = "#", .spans = &.{.{ .kind = .link, .text = "KNOWN_MEANING", .target = "Known" }} },
        } },
        .{ .level = 3, .title = "Authored unknown heading", .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "UNCLASSIFIED_SUPPORT" }} },
            .{ .kind = .definition, .list_path = "#", .spans = &.{.{ .kind = .link, .text = "OTHER_MEANING", .target = "Other", .target_fragment = "meaning" }} },
        } },
        .{ .level = 3, .title = "Authored nested heading", .blocks = &.{
            .{ .kind = .container, .container = .{ .blocks = &.{
                .{ .kind = .definition, .list_path = "#", .spans = &.{.{ .kind = .link, .text = "NESTED_MEANING", .target = "Nested" }} },
                .{ .kind = .paragraph, .spans = &.{.{ .text = "OWNED_CONTAINER_BODY" }} },
            } } },
        } },
    };
    const lexemes = [_]model.Lexeme{.{ .language = "English", .kind = "Noun", .section = 0,
        .definitions = &.{.{ .block = 1 }}, .introduction = &.{0} }};
    var entry: model.Entry = .{ .title = "mixed", .kind = .language, .language = "English", .language_code = "en",
        .sections = &sections, .organization = .{ .lexemes = &lexemes, .other_sections = &.{ 1, 2 } } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_][]const usize{ &.{ 1, 2 }, &.{ 2, 1, 1, 0 } }) |unorganized| {
        entry.organization.other_sections = unorganized;
        const before = try std.json.Stringify.valueAlloc(std.testing.allocator, entry, .{});
        defer std.testing.allocator.free(before);
        for ([_]bool{ false, true }) |color| {
            out.clearRetainingCapacity();
            try entryTextWithDetails(&out.writer, entry, color, false);
            const plain = try NarrowTableTest.plain(std.testing.allocator, out.written());
            defer std.testing.allocator.free(plain);
            for ([_][]const u8{ "KNOWN_MEANING", "OTHER_MEANING", "NESTED_MEANING", "OWNED_CONTAINER_BODY" }) |body|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, body));
            try std.testing.expect(std.mem.indexOf(u8, plain, "KNOWN_SUPPORT") == null);
            try std.testing.expect(std.mem.indexOf(u8, plain, "UNCLASSIFIED_SUPPORT") == null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "Authored unknown heading"));
            try std.testing.expect(std.mem.indexOf(u8, plain, "Authored unknown heading").? < std.mem.indexOf(u8, plain, "Authored nested heading").?);
        }
        const after = try std.json.Stringify.valueAlloc(std.testing.allocator, entry, .{});
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    const Actions = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.kind == .link) {
                if (std.mem.eql(u8, span.target, "Other")) try std.testing.expectEqualStrings("meaning", span.target_fragment.?);
                self.count += 1;
            };
            return false;
        }
    };
    var actions: Actions = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    try std.testing.expectEqual(@as(usize, 1), entry.organization.lexemes.len);
    try std.testing.expectEqualStrings("Noun", entry.organization.lexemes[0].kind);
}

test "default summary retains the actual MG207 Akan ti unorganized meaning through codec" {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Response, a, @embedFile("testdata/mg207-ti-akan-results.json"), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.entries.len);
    const entry = parsed.value.entries[0];
    try std.testing.expectEqualStrings("ti", entry.title);
    try std.testing.expectEqualStrings("Akan", entry.language.?);
    try std.testing.expectEqualStrings("ak", entry.language_code);
    try std.testing.expectEqual(@as(usize, 1), entry.organization.lexemes.len);
    try std.testing.expectEqualStrings("Noun", entry.organization.lexemes[0].kind);
    try std.testing.expectEqual(@as(usize, 3), entry.organization.lexemes[0].section);
    try std.testing.expectEqual(@as(usize, 2), entry.organization.lexemes[0].definitions.len);
    try std.testing.expectEqualStrings("manindrona", entry.sections[1].blocks[2].spans[0].target);
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const codec = @import("blob_encoder").presentation_codec;
    const wire = try codec.encodeAlloc(arena.allocator(), .{ .entry = entry });
    const decoded = try codec.decodeAlloc(arena.allocator(), wire, "ti", .language, .{ .code = "ak", .heading = "Akan" });
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    for ([_]model.Entry{ entry, decoded.entry }) |value| {
        for ([_]bool{ false, true }) |color| {
            out.clearRetainingCapacity();
            try entryTextWithDetails(&out.writer, value, color, false);
            const plain = try NarrowTableTest.plain(a, out.written()); defer a.free(plain);
            for ([_][]const u8{ "manindrona", "lohany amin'ny ampahany amin'ny vatana", "lohan'ny vondrona iray na fahefana iray" }) |body|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, body));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "Matoanteny"));
            try std.testing.expect(std.mem.indexOf(u8, plain, "Ity pejy ity") == null);
            out.clearRetainingCapacity();
            try entryTextWithDetails(&out.writer, value, color, true);
            const full = try NarrowTableTest.plain(a, out.written()); defer a.free(full);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, full, "manindrona"));
            try std.testing.expect(std.mem.indexOf(u8, full, "Ity pejy ity") != null);
        }
        const Actions = struct {
            count: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                for (values) |span| if (span.kind == .link or span.kind == .external_link) { self.count += 1; };
                return false;
            }
        };
        var actions: Actions = .{}; _ = try visitEntrySpanLists(value, &actions);
        try std.testing.expectEqual(@as(usize, 13), actions.count);
    }
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "default text retains selective definitions when organization is absent" {
    const support = [_]model.Span{.{ .text = "support-only paragraph" }};
    const meaning = [_]model.Span{.{ .text = "recognized meaning" }};
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &support },
        .{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &meaning },
    };
    const sections = [_]model.Section{.{ .level = 2, .title = "Noun", .blocks = &blocks }};
    const entry: model.Entry = .{ .title = "term", .kind = .language, .language = "English", .sections = &sections };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryTextWithDetails(&out.writer, entry, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "recognized meaning") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "support-only paragraph") == null);
}

test "compact terminal output retains the displayed alias destination" {
    const spans = [_]model.Span{.{ .kind = .link, .text = "C", .target = "C#Noun" }};
    var entry: model.Entry = .{
        .title = "B",
        .kind = .alias,
        .preamble_spans = &spans,
        .redirect = .{ .source_title = "A", .target_title = "B", .fragment = "Incoming", .followed = true },
        .alias = .{ .xml_target = "C", .target_title = "C", .fragment = "Noun" },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryTextWithDetails(&out.writer, entry, false, false);
    try std.testing.expectEqualStrings("B  / alias\nC\n", out.written());
    entry.kind = .citations;
    entry.redirect = null;
    entry.alias = null;
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, false);
    try std.testing.expectEqualStrings("B  / citations\n", out.written());
}

/// Empty authored headings remain visible; synthetic empty labels have no IDs.
pub fn foldedSectionVisible(section: model.Section) bool {
    return section.blocks.len != 0 or section.anchor.len != 0 or section.anchor_fallback.len != 0;
}

/// Terminal folds operate on compiled sections, never by reparsing source.
pub fn entryTextFolded(frame: *std.Io.Writer.Allocating, entry: model.Entry, color: bool, preferences: @import("reading_state.zig").Data, expanded: []const usize, selected: usize) !usize {
    return entryTextFoldedProjected(frame, entry, color, preferences, expanded, selected, null);
}
pub fn entryTextFoldedProjected(frame: *std.Io.Writer.Allocating, entry: model.Entry, color: bool, preferences: @import("reading_state.zig").Data, expanded: []const usize, selected: usize, projection: ?*PoemProjection) !usize {
    if (entry.body_adjoining != null) return error.UnsupportedBodyAdjoining;
    const styled_headings = try entrySectionHeadingsPreflight(entry);
    try entryFontFamilyProjection(&frame.writer, entry);
    if (styled_headings) try frame.writer.writeAll(terminal_heading_notice);
    var caption_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer caption_arena.deinit();
    var captions = try VisibleMediaCaptions.init(caption_arena.allocator(), entry.media, preferences.details);
    const w = &frame.writer;
    var selected_offset: usize = 0;
    if (entry.display_title.len != 0) try captions.emitSpans(w, entry.display_title, color, projection) else try terminalText(w, entry.title);
    try w.writeAll("  / ");
    try terminalText(w, entry.language orelse @tagName(entry.kind));
    try w.writeByte('\n');
    if (entry.preamble_spans.len != 0) {
        try captions.emitSpans(w, entry.preamble_spans, color, projection);
        try w.writeByte('\n');
    }
    for (entry.sections, 0..) |section, index| {
        if (!foldedSectionVisible(section)) continue;
        var meaning = false;
        for (section.blocks) |block| if (block.kind == .definition) {
            meaning = true;
            break;
        };
        const initially_closed = if (preferences.details) false else if (std.mem.startsWith(u8, section.title, "Pronunciation")) preferences.collapse_pronunciation else if (std.mem.startsWith(u8, section.title, "Etymology")) preferences.collapse_etymology else if (meaning) preferences.collapse_notes else preferences.collapse_other;
        const toggled = std.mem.indexOfScalar(usize, expanded, index) != null;
        const closed = section.blocks.len != 0 and (initially_closed != toggled);
        try w.writeByte('\n');
        if (section.heading_style != null) {
            const start = frame.written().len;
            const title = try sectionHeadingTextProjected(w, section, color, projection,
                if (selected == index) "> " else "  ", if (closed) (if (meaning) "  [+ notes]" else "  [+]") else "");
            if (selected == index) selected_offset = start + title;
            if (sectionHeadingCompanion(section)) |spans| try captions.observeSpans(spans);
        } else {
            if (selected == index) selected_offset = frame.written().len;
            if (color and selected == index) try w.writeAll("\x1b[1m");
            try w.writeAll(if (selected == index) "> " else "  ");
            try captions.emitLabel(w, section, color, projection);
            if (closed) try w.writeAll(if (meaning) "  [+ notes]" else "  [+]");
            if (color) try w.writeAll("\x1b[0m");
            try w.writeByte('\n');
        }
        const first: usize = if (sectionHeadingCompanion(section) != null) 1 else 0;
        // A companion supplies the visible heading even when its section body is folded.
        if (first != 0) {
            if (projection) |p| if (p.body_links) |links| try links.collectBlock(section.blocks[0],
                .{ .section = index, .block = 0 }, p.disclosures orelse return error.InvalidPresentation);
        }
        var bullet_end: usize = 0;
        for (section.blocks[first..], first..) |block, block_index| {
            if (block.kind == .definition) bullet_end = senseBulletEnd(section.blocks, block_index);
            if (closed and !(meaning and block.kind == .definition)) continue;
            if (projection) |p| if (p.body_links) |links| try links.collectBlock(block,
                .{ .section = index, .block = block_index }, p.disclosures orelse return error.InvalidPresentation);
            if (block_index < bullet_end and plainSenseBullet(block)) {
                try captions.emitSenseBullet(w, block, color, projection);
            } else if (projection != null and projection.?.disclosures != null) {
                try disclosureBlockText(projection.?, &captions, block, color, .{ .section = index, .block = block_index });
            } else try captions.emitBlocks(w, &.{block}, color, projection);
        }
    }
    if (projection) |p| if (p.float_flow) |flow| try flow.stop();
    if (preferences.details) {
        try entryMetadataProjected(w, entry, color, projection, &captions);
    } else if (entryHasAdvisories(entry)) {
        try w.writeAll(if (entry.media.len != 0 or entry.references.len != 0) "\n  d: text details, media and references\n" else "\n  d: text details\n");
    } else if (entryHasAbbreviations(entry)) {
        try w.writeAll(if (entry.media.len != 0 or entry.references.len != 0) "\n  d: abbreviations, media and references\n" else "\n  d: abbreviations\n");
    } else if (entry.media.len != 0 or entry.references.len != 0) try w.writeAll("\n  d: media and references\n");
    return selected_offset;
}
test "ordered list items render numbers without becoming dictionary meanings" {
    const spans = [_]model.Span{.{ .text = "instruction" }};
    const blocks = [_]model.Block{
        .{ .kind = .list_item, .depth = 1, .list_path = "#", .number = "3", .spans = &spans },
        .{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &spans },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try blocksText(&out.writer, &blocks, false);
    try std.testing.expectEqualStrings("  3. instruction\n  • instruction\n", out.written());
}

test "Poem class projection rejects malformed conflicting layout without changing lexical text" {
    const valid = PoemInfo.parse("other wikidict-poem mw-poem-indented wikidict-poem-indent-3 wikidict-poem-dir-rtl");
    try std.testing.expect(valid.marked and valid.depth == 3 and valid.rtl);
    for ([_][]const u8{ "0", "03", "+3", "33", "", "x" }) |suffix| {
        var name: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer name.deinit();
        try name.writer.print("wikidict-poem wikidict-poem-indent-{s}", .{suffix});
        try std.testing.expectEqual(@as(u8, 0), PoemInfo.parse(name.written()).depth);
    }
    try std.testing.expectEqual(@as(u8, 0), PoemInfo.parse("wikidict-poem-indent-3").depth);
    try std.testing.expectEqual(@as(u8, 0), PoemInfo.parse("wikidict-poem wikidict-poem-indent-3 wikidict-poem-indent-3").depth);
    const bad_direction = PoemInfo.parse("wikidict-poem wikidict-poem-indent-3 wikidict-poem-dir-rtl wikidict-poem-dir-ltr");
    try std.testing.expect(bad_direction.depth == 3 and !bad_direction.rtl);
    const spans = [_]model.Span{
        .{ .kind = .link, .text = "cat", .target = "cat", .classes = "wikidict-poem wikidict-poem-indent-2" },
        .{ .text = " word", .classes = "wikidict-poem wikidict-poem-indent-3" },
        .{ .kind = .line_break, .classes = "wikidict-poem wikidict-poem-indent-2" },
    };
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try spansText(&text.writer, &spans, false);
    try std.testing.expectEqualStrings("cat word\n", text.written());
    try std.testing.expectEqualStrings("cat", spans[0].text);
    try std.testing.expectEqualStrings("cat", spans[0].target);
}

test "Poem typed spans preserve links blank stanzas and first and wrapped row margins" {
    terminal.initLocale();
    const classes = "wikidict-poem mw-poem-indented wikidict-poem-indent-2";
    const spans = [_]model.Span{
        .{ .kind = .link, .text = "ab", .target = "cat", .classes = classes },
        .{ .text = "cdef", .bold = true, .classes = classes },
        .{ .kind = .line_break, .classes = classes },
        .{ .kind = .line_break, .classes = "wikidict-poem" },
        .{ .text = "z", .classes = "wikidict-poem" },
        .{ .kind = .line_break, .classes = "wikidict-poem" },
    };
    const codec = @import("blob_encoder").presentation_codec;
    const encoded = try codec.encodeAlloc(std.testing.allocator, .{ .entry = .{ .title = "verse", .kind = .citations, .preamble_spans = &spans } });
    defer std.testing.allocator.free(encoded);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), encoded, "verse", .citations, null);
    try std.testing.expectEqualStrings("ab", decoded.entry.preamble_spans[0].text);
    try std.testing.expectEqualStrings("cat", decoded.entry.preamble_spans[0].target);
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(std.testing.allocator);
    var projection: PoemProjection = .{ .frame = &text, .allocator = std.testing.allocator, .lines = &lines };
    try spansTextProjected(&text.writer, decoded.entry.preamble_spans, true, &projection);
    const rows = try terminal.wrapStyledProjected(std.testing.allocator, text.written(), 5, lines.items);
    defer std.testing.allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    try std.testing.expectEqual(@as(usize, 2), rows[0].left);
    try std.testing.expectEqual(@as(usize, 2), rows[1].left);
    try std.testing.expect(rows[1].carry.bold);
    try std.testing.expectEqual(@as(usize, 0), rows[2].bytes.len);
    try std.testing.expect(std.mem.startsWith(u8, rows[3].bytes, "z"));
    try std.testing.expectEqual(@as(usize, 1), terminal.cellWidth(rows[3].bytes));
    try std.testing.expectEqual(@as(usize, 0), rows[4].bytes.len);
    for (rows) |row| {
        const at = @intFromPtr(row.bytes.ptr) - @intFromPtr(text.written().ptr);
        try std.testing.expect(at <= text.written().len);
        try std.testing.expect(terminal.cellWidth(row.bytes) + row.left + row.right <= 5);
    }
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try spansText(&plain.writer, decoded.entry.preamble_spans, false);
    try std.testing.expectEqualStrings("  abcdef\n\nz\n", plain.written());
}

test "Poem raw line feeds reset depth and explicit RTL margins ignore child direction" {
    terminal.initLocale();
    const raw = [_]model.Span{.{ .text = "first\nnext", .classes = "wikidict-poem wikidict-poem-indent-2 wikidict-poem-dir-rtl", .direction = "ltr" }};
    var cursor: SpanCursor = .{ .spans = &raw };
    const first = cursor.next().?;
    const next = cursor.next().?;
    try std.testing.expect(first.info.depth == 2 and first.info.rtl and first.ends_line);
    try std.testing.expect(next.info.depth == 0 and next.info.rtl and !next.ends_line);

    const spans = [_]model.Span{
        .{ .text = "a\nb", .classes = "wikidict-poem wikidict-poem-indent-2" },
        .{ .kind = .line_break, .classes = "wikidict-poem" },
        .{ .text = "c", .direction = "ltr", .classes = "wikidict-poem wikidict-poem-indent-2 wikidict-poem-dir-rtl" },
        .{ .kind = .line_break, .classes = "wikidict-poem wikidict-poem-indent-2 wikidict-poem-dir-rtl" },
        .{ .text = "ordinary" },
    };
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(std.testing.allocator);
    var projection: PoemProjection = .{ .frame = &text, .allocator = std.testing.allocator, .lines = &lines };
    try spansTextProjected(&text.writer, &spans, false, &projection);
    try std.testing.expectEqualStrings("a\nb\nc\nordinary", text.written());
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqual(@as(usize, 2), lines.items[0].left);
    try std.testing.expectEqual(@as(usize, 0), lines.items[1].left);
    try std.testing.expectEqual(@as(usize, 0), lines.items[2].left);
    try std.testing.expectEqual(@as(usize, 2), lines.items[2].right);
    const rows = try terminal.wrapStyledProjected(std.testing.allocator, text.written(), 5, lines.items);
    defer std.testing.allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 0), rows[3].left);
    try std.testing.expectEqual(@as(usize, 0), rows[3].right);
}

test "Poem wrapping keeps ordinary list and definition leads with verse and valid section offsets" {
    terminal.initLocale();
    const spans = [_]model.Span{.{ .text = "abcdef", .classes = "wikidict-poem wikidict-poem-indent-2" }};
    const blocks = [_]model.Block{
        .{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &spans },
        .{ .kind = .definition, .number = "1", .spans = &spans },
        .{ .kind = .example, .spans = &spans },
    };
    const sections = [_]model.Section{.{ .level = 3, .title = "Verse", .blocks = &blocks }};
    const entry: model.Entry = .{ .title = "verse", .kind = .citations, .sections = &sections };
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(std.testing.allocator);
    var projection: PoemProjection = .{ .frame = &text, .allocator = std.testing.allocator, .lines = &lines };
    const selected = try entryTextFoldedProjected(&text, entry, false, .{ .details = true }, &.{}, 0, &projection);
    try std.testing.expect(std.mem.startsWith(u8, text.written()[selected..], "> Verse"));
    const rows = try terminal.wrapStyledProjected(std.testing.allocator, text.written(), 8, lines.items);
    defer std.testing.allocator.free(rows);
    var list = false;
    var definition = false;
    var example = false;
    for (rows) |row| {
        const offset = @intFromPtr(row.bytes.ptr) - @intFromPtr(text.written().ptr);
        try std.testing.expect(offset <= text.written().len);
        if (std.mem.indexOf(u8, row.bytes, "•")) |_| {
            list = true;
            try std.testing.expect(std.mem.indexOf(u8, row.bytes, "ab") != null);
        }
        if (std.mem.startsWith(u8, row.bytes, "1.")) {
            definition = true;
            try std.testing.expect(std.mem.indexOf(u8, row.bytes, "ab") != null);
        }
        if (std.mem.indexOf(u8, row.bytes, "│")) |_| {
            example = true;
            try std.testing.expect(std.mem.indexOf(u8, row.bytes, "ab") != null);
        }
    }
    try std.testing.expect(list and definition and example);
}

test "Poem ordinary boundary break retains ending indentation and resets following text" {
    terminal.initLocale();
    const spans = [_]model.Span{
        .{ .text = "verse", .classes = "wikidict-poem wikidict-poem-indent-2" },
        .{ .kind = .line_break },
        .{ .text = "ordinary" },
    };
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try spansText(&plain.writer, &spans, false);
    try std.testing.expectEqualStrings("  verse\nordinary", plain.written());
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(std.testing.allocator);
    var projection: PoemProjection = .{ .frame = &text, .allocator = std.testing.allocator, .lines = &lines };
    try spansTextProjected(&text.writer, &spans, false, &projection);
    try std.testing.expectEqual(@as(usize, 1), lines.items.len);
    try std.testing.expectEqual(@as(usize, 2), lines.items[0].left);
    const rows = try terminal.wrapStyledProjected(std.testing.allocator, text.written(), 7, lines.items);
    defer std.testing.allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 2), rows[0].left);
    try std.testing.expectEqualStrings("verse", rows[0].bytes);
    try std.testing.expectEqual(@as(usize, 0), rows[1].left);
}

test "rich heading companion matcher preserves exact title level Unicode and trails" {
    const linked = [_]model.Span{.{ .kind = .link, .text = " \t\xc2\xa0词", .trail = "s\r\n", .target = "SpaceTarget" }};
    const good = [_]model.Block{.{ .kind = .heading, .depth = 0, .level = 3, .spans = &linked }};
    var section: model.Section = .{ .level = 3, .title = "词s", .blocks = &good };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    section.level = 2;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    section.level = 3;
    section.title = "词S";
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    section.title = "词s";
    const wide = [_]model.Span{.{ .kind = .external_link, .text = "\xe2\x80\x83词s\xe2\x80\x83", .target = "https://example.test/" }};
    const wide_blocks = [_]model.Block{.{ .kind = .heading, .depth = 0, .level = 3, .spans = &wide }};
    section.blocks = &wide_blocks;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    section.title = "\xe2\x80\x83词s\xe2\x80\x83";
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    const break_spans = [_]model.Span{ .{ .kind = .link, .text = "French", .target = "BreakTarget" }, .{ .kind = .line_break, .text = "ignored" } };
    const break_blocks = [_]model.Block{.{ .kind = .heading, .depth = 0, .level = 3, .spans = &break_spans }};
    section = .{ .level = 3, .title = "French", .blocks = &break_blocks };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    var bad_break = break_spans;
    bad_break[1].trail = "hidden";
    const bad_blocks = [_]model.Block{.{ .kind = .heading, .depth = 0, .level = 3, .spans = &bad_break }};
    section.blocks = &bad_blocks;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    const later = [_]model.Block{ .{ .kind = .paragraph }, good[0] };
    section = .{ .level = 3, .title = "词s", .blocks = &later };
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    const plain = [_]model.Span{.{ .text = "词s" }};
    const no_link = [_]model.Block{.{ .kind = .heading, .depth = 0, .level = 3, .spans = &plain }};
    section.blocks = &no_link;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    const trailing = [_]model.Span{.{ .kind = .link, .trail = "词s", .target = "TrailTarget" }};
    const trailing_blocks = [_]model.Block{.{ .kind = .heading, .depth = 0, .level = 3, .spans = &trailing }};
    section = .{ .level = 3, .title = "词s", .blocks = &trailing_blocks };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    var wrong_depth = good;
    wrong_depth[0].depth = 3;
    wrong_depth[0].level = 0;
    section.blocks = &wrong_depth;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
}

test "detailed and folded rich headings render once without losing owner links or bodies" {
    const rich = [_]model.Span{.{ .kind = .link, .text = "English", .target = "EnglishTarget" }};
    const body = [_]model.Span{.{ .text = "Retained definition" }};
    const blocks = [_]model.Block{ .{ .kind = .heading, .depth = 0, .level = 2, .spans = &rich }, .{ .kind = .definition, .spans = &body } };
    const sections = [_]model.Section{.{ .level = 2, .title = "English", .blocks = &blocks }};
    const entry: model.Entry = .{ .title = "cat", .kind = .language, .language = "English", .sections = &sections };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, true);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[36mEnglish"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Retained definition"));
    try std.testing.expectEqualStrings("English", entry.sections[0].title);
    try std.testing.expectEqual(@as(u8, 2), entry.sections[0].level);
    for ([_]bool{ false, true }) |closed| {
        out.clearRetainingCapacity();
        const toggles: []const usize = if (closed) &.{0} else &.{};
        _ = try entryTextFolded(&out, entry, true, .{ .details = true }, toggles, 0);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[36mEnglish"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Retained definition"));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "> ") != null);
    }
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "English\n1. Retained definition") != null);
}

test "self link heading companions require exact semantic markers and labels" {
    var spans = [_]model.Span{.{ .text = "Nouns", .bold = true, .italic = true, .classes = "label\tmw-selflink\nselflink" }};
    var blocks = [_]model.Block{.{ .kind = .heading, .level = 3, .spans = &spans }};
    var section: model.Section = .{ .level = 3, .title = "Nouns", .blocks = &blocks };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    // Explicit font-weight:normal can override the self link's default bold.
    spans[0].bold = false;
    spans[0].italic = false;
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    for ([_][]const u8{ "", "mw-selflink", "selflink", "xmw-selflink selflink", "mw-selflink selflink-x" }) |classes| {
        spans[0].classes = classes;
        try std.testing.expect(!selfLinkHeadingSpan(spans[0]));
        // Nonempty authored classes retain presentation even without a self-link pair.
        try std.testing.expectEqual(classes.len != 0, sectionHeadingCompanion(section) != null);
    }
    spans[0].classes = "selflink mw-selflink";
    spans[0].target = "Page";
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    spans[0].target = "";
    spans[0].kind = .line_break;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    spans[0].kind = .text;
    section.title = "Noun";
    try std.testing.expect(sectionHeadingCompanion(section) == null);
    section.title = "Nouns";
    blocks[0].level = 2;
    try std.testing.expect(sectionHeadingCompanion(section) == null);
}

test "self link headings render once in plain styled detailed and folded output" {
    var heading = [_]model.Span{.{ .text = "Nouns", .bold = true, .italic = true, .classes = "mw-selflink selflink" }};
    const definition = [_]model.Span{ .{ .text = "Retained definition " }, .{ .kind = .link, .text = "Related", .target = "Other" } };
    const blocks = [_]model.Block{ .{ .kind = .heading, .level = 3, .spans = &heading }, .{ .kind = .definition, .spans = &definition } };
    const sections = [_]model.Section{.{ .level = 3, .title = "Nouns", .blocks = &blocks }};
    const senses = [_]model.Sense{.{ .block = 1 }};
    const lexemes = [_]model.Lexeme{.{ .language = "English", .kind = "Nouns", .section = 0, .introduction = &.{0}, .definitions = &senses }};
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |organized| {
        const entry: model.Entry = .{ .title = "Page", .kind = .language, .language = "English", .sections = &sections, .organization = .{ .lexemes = if (organized) &lexemes else &.{} } };
        for ([_]bool{ false, true }) |color| {
            for (0..4) |mode| {
                out.clearRetainingCapacity();
                switch (mode) {
                    0 => try entryText(&out.writer, entry, color),
                    1 => try entryTextWithDetails(&out.writer, entry, color, false),
                    2, 3 => {
                        const toggles: []const usize = if (mode == 3) &.{0} else &.{};
                        _ = try entryTextFolded(&out, entry, color, .{ .details = true }, toggles, 0);
                    },
                    else => unreachable,
                }
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Nouns"));
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Retained definition"));
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Related"));
                if (color) {
                    // The existing short display uses a plain lexical label.
                    try std.testing.expectEqual(@as(usize, if (mode == 1) 0 else 1), std.mem.count(u8, out.written(), "\x1b[1m\x1b[3mNouns"));
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[36mRelated"));
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[36m"));
                }
            }
        }
        heading[0].bold = false;
        heading[0].italic = false;
        out.clearRetainingCapacity();
        try entryText(&out.writer, entry, true);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Nouns"));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[3mNouns") == null);
        heading[0].bold = true;
        heading[0].italic = true;
    }
}

test "organized rich homonyms preserve each target heading and shifted sense indices" {
    const heading_a = [_]model.Span{.{ .kind = .link, .text = "Noun", .target = "NounTargetA" }};
    const heading_b = [_]model.Span{.{ .kind = .link, .text = "Noun", .target = "NounTargetB" }};
    const definition_a = [_]model.Span{.{ .text = "first definition" }};
    const definition_b = [_]model.Span{.{ .text = "second definition" }};
    const example_a = [_]model.Span{.{ .text = "first example" }};
    const example_b = [_]model.Span{.{ .text = "second example" }};
    const blocks_a = [_]model.Block{ .{ .kind = .heading, .depth = 0, .level = 3, .spans = &heading_a }, .{ .kind = .definition, .spans = &definition_a }, .{ .kind = .example, .spans = &example_a } };
    const blocks_b = [_]model.Block{ .{ .kind = .heading, .depth = 0, .level = 3, .spans = &heading_b }, .{ .kind = .definition, .spans = &definition_b }, .{ .kind = .example, .spans = &example_b } };
    const sections = [_]model.Section{ .{ .level = 3, .title = "Noun", .blocks = &blocks_a }, .{ .level = 3, .title = "Noun", .blocks = &blocks_b } };
    const senses = [_]model.Sense{.{ .block = 1, .examples = &.{2} }};
    const lexemes = [_]model.Lexeme{ .{ .language = "English", .kind = "Noun", .section = 0, .introduction = &.{0}, .definitions = &senses }, .{ .language = "English", .kind = "Noun", .section = 1, .introduction = &.{0}, .definitions = &senses } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]usize{ 1, 2 }) |parts| {
        const entry: model.Entry = .{ .title = "cat", .kind = .language, .language = "English", .sections = sections[0..parts], .organization = .{ .lexemes = lexemes[0..parts] } };
        out.clearRetainingCapacity();
        try entryText(&out.writer, entry, true);
        try std.testing.expectEqual(parts, std.mem.count(u8, out.written(), "Noun"));
        try std.testing.expectEqual(parts, std.mem.count(u8, out.written(), "\x1b[36mNoun"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "first definition"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "first example"));
        if (parts == 2) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "second definition"));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "second example"));
        }
        try std.testing.expectEqual(@as(usize, 1), entry.organization.lexemes[0].definitions[0].block);
        try std.testing.expectEqual(@as(usize, 2), entry.organization.lexemes[0].definitions[0].examples[0]);
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, false, false);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Noun"));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "first definition") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "first example") == null);
        out.clearRetainingCapacity();
        try json(&out.writer, .{ .operation = .search, .query = "cat", .kind = .language, .language = "English", .record_count = 1, .total_matches = 1, .entries = &.{entry} });
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "NounTargetA") != null);
        if (parts == 2) try std.testing.expect(std.mem.indexOf(u8, out.written(), "NounTargetB") != null);
    }
}

test "detailed text retains the plain section title of both Manx karr nouns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const codec = @import("blob_encoder").presentation_codec;
    const cases = .{
        .{ "br", "Breton", @embedFile("testdata/manx-karr-br.dpr"), "cairt", "gleashtan" },
        .{ "kw", "Cornish", @embedFile("testdata/manx-karr-kw.dpr"), "gleashtan", "ciart" },
    };
    inline for (cases) |case| {
        const doc = try codec.decodeAlloc(a, case[2], "karr", .language, .{ .code = case[0], .heading = case[1] });
        const entry = doc.entry;
        const part = entry.organization.lexemes[0];
        try std.testing.expectEqualStrings("Noun", part.kind);
        try std.testing.expectEqualStrings("Ennymockle", entry.sections[part.section].title);
        for ([_]bool{ false, true }) |details| {
            var text: std.Io.Writer.Allocating = .init(a);
            defer text.deinit();
            try entryTextWithDetails(&text.writer, entry, false, details);
            const bytes = text.written();
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\nNoun\n"));
            try std.testing.expectEqual(@as(usize, @intFromBool(details)), std.mem.count(u8, bytes, "\nEnnymockle\n"));
            const first = std.mem.indexOf(u8, bytes, "1. " ++ case[3]) orelse return error.TestExpectedEqual;
            const second = std.mem.indexOf(u8, bytes, "2. " ++ case[4]) orelse return error.TestExpectedEqual;
            try std.testing.expect(first < second);
            if (details) {
                const heading = std.mem.indexOf(u8, bytes, "\nEnnymockle\n") orelse return error.TestExpectedEqual;
                try std.testing.expect(heading < first);
            }
        }
    }
}

test "plain organized headings and unmatched first blocks keep existing output" {
    const definition = [_]model.Span{.{ .text = "ordinary definition" }};
    const blocks = [_]model.Block{.{ .kind = .definition, .spans = &definition }};
    const sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &blocks }};
    const senses = [_]model.Sense{.{ .block = 0 }};
    const lexemes = [_]model.Lexeme{.{ .language = "English", .kind = "Noun", .section = 0, .definitions = &senses }};
    const entry: model.Entry = .{ .title = "cat", .kind = .language, .language = "English", .sections = &sections, .organization = .{ .lexemes = &lexemes } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    try std.testing.expectEqualStrings("cat  / English\n\nNoun\n1. ordinary definition\n", out.written());
    const mismatch_heading = [_]model.Span{.{ .kind = .link, .text = "Different", .target = "OtherTarget" }};
    const mismatched_blocks = [_]model.Block{ .{ .kind = .heading, .depth = 0, .level = 3, .spans = &mismatch_heading }, blocks[0] };
    out.clearRetainingCapacity();
    try sectionTextProjected(&out.writer, .{ .level = 3, .title = "Noun", .blocks = &mismatched_blocks }, false, null);
    try std.testing.expectEqualStrings("\nNoun\nDifferent\n1. ordinary definition\n", out.written());
}

test "DPR2 rich heading wire fields preserve level trails targets and indexed body" {
    const codec = @import("blob_encoder").presentation_codec;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const heading = [_]model.Span{.{ .kind = .link, .text = "Noun", .trail = "s", .target = "WireTarget" }};
    const definition = [_]model.Span{.{ .text = "wire definition" }};
    const example = [_]model.Span{.{ .text = "wire example" }};
    const blocks = [_]model.Block{
        .{ .kind = .heading, .depth = 0, .level = 3, .spans = &heading },
        .{ .kind = .definition, .spans = &definition },
        .{ .kind = .example, .spans = &example },
    };
    const sections = [_]model.Section{.{ .level = 3, .title = "Nouns", .blocks = &blocks }};
    const senses = [_]model.Sense{.{ .block = 1, .examples = &.{2} }};
    const lexemes = [_]model.Lexeme{.{ .language = "English", .kind = "Nouns", .section = 0, .introduction = &.{0}, .definitions = &senses }};
    const bytes = try codec.encodeAlloc(a, .{ .entry = model.Entry{ .title = "cat", .kind = .language, .language = "English", .language_code = "en", .sections = &sections, .organization = .{ .lexemes = &lexemes } } });
    const decoded = try codec.decodeAlloc(a, bytes, "cat", .language, .{ .code = "en", .heading = "English" });
    const section = decoded.entry.sections[0];
    try std.testing.expectEqual(@as(u8, 0), section.blocks[0].depth);
    try std.testing.expectEqual(@as(u8, 3), section.blocks[0].level);
    try std.testing.expectEqual(@as(u8, 3), section.level);
    try std.testing.expectEqualStrings("WireTarget", section.blocks[0].spans[0].target);
    try std.testing.expectEqualStrings("s", section.blocks[0].spans[0].trail);
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    try std.testing.expectEqual(@as(usize, 1), decoded.entry.organization.lexemes[0].definitions[0].block);
    try std.testing.expectEqual(@as(usize, 2), decoded.entry.organization.lexemes[0].definitions[0].examples[0]);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, decoded.entry, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Nouns"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "wire definition"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "wire example"));
    out.clearRetainingCapacity();
    _ = try entryTextFolded(&out, decoded.entry, false, .{ .details = true }, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Nouns"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "wire definition"));
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, decoded.entry, false, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Nouns"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "wire example") == null);
}

test "visible media captions deduplicate metadata without replacing authored actions through DPR2" {
    const tone = "wikidict-media wikidict-media-file-546f6e652e6f6767";
    const mixed = [_]model.Span{
        .{ .kind = .link, .text = "A ", .target = "File:Tone.ogg", .classes = tone },
        .{ .kind = .link, .text = "domestic cat", .target = "cat", .classes = tone, .bold = true },
        .{ .kind = .link, .text = " and ", .target = "File:Tone.ogg", .classes = tone },
        .{ .kind = .external_link, .text = "external", .target = "https://example.org", .classes = tone },
        .{ .kind = .link, .text = ".", .target = "File:Tone.ogg", .classes = tone },
    };
    const authored = [_]model.Span{
        .{ .kind = .link, .text = "domestic", .trail = " cat", .target = "cat", .classes = tone, .bold = true },
    };
    const codec = @import("blob_encoder").presentation_codec;
    for ([_][]const model.Span{ &mixed, &authored }, [_][]const u8{ "A domestic cat and external.", "domestic cat" }) |values, caption| {
        const media = [_]model.Media{.{ .file = "Tone.ogg", .kind = .audio, .caption = caption }};
        const entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .language_code = "en", .preamble_spans = values, .media = &media };
        const bytes = try codec.encodeAlloc(std.testing.allocator, .{ .entry = entry });
        defer std.testing.allocator.free(bytes);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const decoded = try codec.decodeAlloc(arena.allocator(), bytes, "entry", .language, .{ .code = "en", .heading = "English" });
        const linked_index: usize = if (values.len == 1) 0 else 1;
        try std.testing.expectEqualStrings("cat", decoded.entry.preamble_spans[linked_index].target);
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try entryTextWithDetails(&out.writer, decoded.entry, false, true);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), caption));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg\n") != null);
        out.clearRetainingCapacity();
        _ = try entryTextFolded(&out, decoded.entry, false, .{ .details = true }, &.{}, 0);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), caption));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg\n") != null);
        // Output is a read-only projection: lexical targets and styles survive.
        try std.testing.expectEqualStrings("cat", decoded.entry.preamble_spans[linked_index].target);
        try std.testing.expect(decoded.entry.preamble_spans[linked_index].bold);
    }
}

test "caption deduplication follows actual folded and organized visibility" {
    const owner = "wikidict-media wikidict-media-file-546f6e652e6f6767";
    const caption = [_]model.Span{.{ .kind = .link, .text = "visible caption", .target = "cat", .classes = owner }};
    const meaning = [_]model.Span{.{ .text = "meaning" }};
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &caption },
        .{ .kind = .definition, .depth = 1, .spans = &meaning },
    };
    const sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &blocks }};
    const media = [_]model.Media{.{ .file = "Tone.ogg", .kind = .audio, .caption = "visible caption" }};
    var entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .sections = &sections, .media = &media };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // Explicitly folded body: the fallback caption is its sole visible copy.
    _ = try entryTextFolded(&out, entry, false, .{ .details = true }, &.{0}, 0);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "visible caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg — visible caption") != null);
    out.clearRetainingCapacity();
    _ = try entryTextFolded(&out, entry, false, .{ .details = true }, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "visible caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg\n") != null);
    // Layout indices stay authoritative: an unselected paragraph cannot dedup.
    const senses = [_]model.Sense{.{ .block = 1 }};
    const hidden = [_]model.Lexeme{.{ .kind = "Noun", .section = 0, .definitions = &senses }};
    entry.organization = .{ .lexemes = &hidden };
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, true);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg — visible caption") != null);
    const shown = [_]model.Lexeme{.{ .kind = "Noun", .section = 0, .introduction = &.{0}, .definitions = &senses }};
    entry.organization = .{ .lexemes = &shown };
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, true);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "visible caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg\n") != null);
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "visible caption") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Media") == null);
}

test "media caption owners reject forged ambiguous partial and cross-file matches" {
    const tone = "wikidict-media wikidict-media-file-546f6e652e6f6767";
    const token = "wikidict-media-file-546f6e652e6f6767";
    const media = [_]model.Media{
        .{ .file = "Tone.ogg", .kind = .audio, .caption = "same caption" },
        .{ .file = "Other.ogg", .kind = .audio, .caption = "same caption" },
    };
    var values = [_]model.Span{.{ .kind = .link, .text = "same caption", .target = "cat", .classes = tone }};
    var entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .preamble_spans = &values, .media = &media };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "same caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Other.ogg — same caption") != null);
    // A legacy caption is identified only by the unmarked File/Image action.
    values[0].classes = "wikidict-media";
    values[0].target = "Image:Tone.ogg";
    out.clearRetainingCapacity();
    try entryText(&out.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg\n") != null);
    for ([_][]const u8{
        "wikidict-media wikidict-media-file-",
        "wikidict-media wikidict-media-file-0",
        "wikidict-media wikidict-media-file-ff",
        "wikidict-media wikidict-media-file-546F6E652E6F6767",
        "wikidict-media wikidict-media-file-556e6b6e6f776e2e6f6767",
        "wikidict-media " ++ token ++ " " ++ token,
        "wikidict-media " ++ token ++ " wikidict-media-file-4f746865722e6f6767",
        "not-wikidict-media " ++ token,
    }) |bad| {
        values[0].classes = bad;
        out.clearRetainingCapacity();
        try entryText(&out.writer, entry, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg — same caption") != null);
    }
    const partial = [_]model.Span{
        .{ .kind = .link, .text = "same ", .target = "cat", .classes = tone },
        .{ .kind = .line_break },
        .{ .kind = .link, .text = "caption", .target = "cat", .classes = tone },
    };
    entry.preamble_spans = &partial;
    out.clearRetainingCapacity();
    try entryText(&out.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Tone.ogg — same caption") != null);
    // DPR2 permits break trails and escaped controls. Compare the bytes which
    // this terminal consumer actually displays, not generic HTML whitespace.
    const break_trail = [_]model.Span{
        .{ .kind = .link, .text = "a", .target = "cat", .classes = tone },
        .{ .kind = .line_break, .trail = "EXTRA", .classes = tone },
        .{ .kind = .link, .text = "b", .target = "cat", .classes = tone },
    };
    const ordinary = [_]model.Span{.{ .kind = .link, .text = "a b", .target = "cat", .classes = tone }};
    const cases = [_]struct { values: []const model.Span, caption: []const u8, metadata: []const u8 }{
        .{ .values = &break_trail, .caption = "a b", .metadata = "[audio] Tone.ogg — a b\n" },
        .{ .values = &break_trail, .caption = "a EXTRAb", .metadata = "[audio] Tone.ogg\n" },
        .{ .values = &ordinary, .caption = "a\rb", .metadata = "[audio] Tone.ogg — a\\u{d}b\n" },
        .{ .values = &ordinary, .caption = "a\x0bb", .metadata = "[audio] Tone.ogg — a\\u{b}b\n" },
        .{ .values = &ordinary, .caption = "a\x0cb", .metadata = "[audio] Tone.ogg — a\\u{c}b\n" },
    };
    const codec = @import("blob_encoder").presentation_codec;
    for (cases) |case| {
        const wire_media = [_]model.Media{.{ .kind = .audio, .file = "Tone.ogg", .caption = case.caption }};
        const wire_entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .language_code = "en", .preamble_spans = case.values, .media = &wire_media };
        const bytes = try codec.encodeAlloc(std.testing.allocator, .{ .entry = wire_entry });
        defer std.testing.allocator.free(bytes);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const decoded = try codec.decodeAlloc(arena.allocator(), bytes, "entry", .language, .{ .code = "en", .heading = "English" });
        out.clearRetainingCapacity();
        try entryText(&out.writer, decoded.entry, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), case.metadata) != null);
        if (case.values.len == 3) {
            try std.testing.expectEqualStrings("EXTRA", decoded.entry.preamble_spans[1].trail);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "a\nEXTRAb\n") != null);
        } else try std.testing.expect(std.mem.indexOf(u8, out.written(), "a b\n") != null);
    }
}

test "caption observation keeps table reference and projected span domains local" {
    const unicode_owner = "wikidict-media wikidict-media-file-c38963686f20f09f948a2e6f6767";
    const spans = [_]model.Span{.{ .kind = .link, .text = "unicode caption", .target = "cat", .classes = unicode_owner }};
    const cells = [_]@import("blob_encoder").presentation_types.Cell{.{ .spans = &spans }};
    const rows = [_]@import("blob_encoder").presentation_types.Row{.{ .cells = &cells }};
    const blocks = [_]model.Block{.{ .kind = .table, .table = .{ .rows = &rows } }};
    const sections = [_]model.Section{.{ .level = 3, .title = "Table", .blocks = &blocks }};
    const media = [_]model.Media{.{ .file = "Écho 🔊.ogg", .kind = .audio, .caption = "unicode caption" }};
    var entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .sections = &sections, .media = &media };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "unicode caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Écho 🔊.ogg\n") != null);
    const references = [_]model.Reference{.{ .number = 1, .group_number = 1, .spans = &spans }};
    entry.sections = &.{};
    entry.references = &references;
    out.clearRetainingCapacity();
    try entryText(&out.writer, entry, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "unicode caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Écho 🔊.ogg\n") != null);

    const poem = [_]model.Span{
        .{ .kind = .link, .text = "unicode", .target = "cat", .classes = unicode_owner ++ " wikidict-poem wikidict-poem-indent-2" },
        .{ .kind = .line_break, .classes = unicode_owner ++ " wikidict-poem" },
        .{ .kind = .external_link, .text = "caption", .target = "https://example.org", .classes = unicode_owner ++ " wikidict-poem" },
    };
    entry.references = &.{};
    entry.preamble_spans = &poem;
    out.clearRetainingCapacity();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(std.testing.allocator);
    var projection: PoemProjection = .{ .frame = &out, .allocator = std.testing.allocator, .lines = &lines };
    _ = try entryTextFoldedProjected(&out, entry, false, .{ .details = true }, &.{}, 0, &projection);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "unicode\ncaption") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[audio] Écho 🔊.ogg\n") != null);
    try std.testing.expect(lines.items.len >= 2);
}

test "abbreviation details preserve compact styled labels and independent navigation" {
    const values = [_]model.Span{
        .{ .kind = .link, .text = "f", .target = "Appendix:Glossary#feminine", .explanation = "feminine gender" },
        .{ .text = " " },
        .{ .text = "ab", .explanation = "abbreviation" },
        .{ .text = "br", .italic = true, .explanation = "abbreviation" },
        .{ .text = " " },
        .{ .text = "f", .explanation = "a different meaning" },
    };
    const entry: model.Entry = .{ .title = "entry", .kind = .citations, .preamble_spans = &values };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try spansText(&out.writer, &values, false);
    try std.testing.expectEqualStrings("f abbr f", out.written());
    out.clearRetainingCapacity();
    try entryText(&out.writer, entry, false);
    try std.testing.expectEqualStrings("entry  / citations\nf abbr f\n\nAbbreviations\nf: feminine gender\nabbr: abbreviation\nf: a different meaning\n", out.written());
    out.clearRetainingCapacity();
    _ = try entryTextFolded(&out, entry, false, .{ .details = false }, &.{}, 0);
    try std.testing.expectEqualStrings("entry  / citations\nf abbr f\n\n  d: abbreviations\n", out.written());
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "feminine gender") == null);
    out.clearRetainingCapacity();
    _ = try entryTextFolded(&out, entry, false, .{ .details = true }, &.{}, 0);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "abbr: abbreviation\n") != null);
    out.clearRetainingCapacity();
    try json(&out.writer, .{ .operation = .search, .query = "entry", .kind = .citations, .language = null, .record_count = 1, .total_matches = 1, .entries = &.{entry} });
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const first = parsed.value.object.get("entries").?.array.items[0].object.get("preamble_spans").?.array.items[0].object;
    try std.testing.expectEqualStrings("f", first.get("text").?.string);
    try std.testing.expectEqualStrings("feminine gender", first.get("explanation").?.string);
    try std.testing.expectEqualStrings("Appendix:Glossary#feminine", first.get("target").?.string);
}

test "abbreviation details traverse every compiled span container without crossing boundaries" {
    const types = @import("blob_encoder").presentation_types;
    const display = [_]model.Span{.{ .text = "D", .explanation = "display title" }};
    const preamble = [_]model.Span{.{ .text = "P", .explanation = "preamble" }};
    const first = [_]model.Span{.{ .text = "ab", .explanation = "shared explanation" }};
    const second = [_]model.Span{.{ .text = "br", .explanation = "shared explanation" }};
    const caption = [_]model.Span{.{ .text = "C", .explanation = "caption" }};
    const cell = [_]model.Span{.{ .text = "T", .explanation = "table cell" }};
    const reference = [_]model.Span{.{ .text = "R", .explanation = "reference" }};
    const cells = [_]types.Cell{ .{ .spans = &cell }, .{ .spans = &first } };
    const rows = [_]types.Row{.{ .cells = &cells }};
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &first },
        .{ .kind = .paragraph, .spans = &second },
        .{ .kind = .table, .table = .{ .caption = &caption, .rows = &rows } },
    };
    const sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &blocks }};
    const references = [_]model.Reference{.{ .number = 1, .group_number = 1, .spans = &reference }};
    const entry: model.Entry = .{ .title = "entry", .kind = .citations, .display_title = &display, .preamble_spans = &preamble, .sections = &sections, .references = &references };
    var collected = try Abbreviations.init(std.testing.allocator, entry);
    defer collected.deinit();
    try std.testing.expectEqual(@as(usize, 7), collected.items.items.len);
    const labels = [_][]const u8{ "D", "P", "ab", "br", "C", "T", "R" };
    for (collected.items.items, labels) |item, label| try std.testing.expectEqualStrings(label, item.label);
    try std.testing.expect(entryHasAbbreviations(entry));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try collected.write(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "abbr:") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "ab: shared explanation\n"));
}

test "abbreviation details escape plain metadata and leave unannotated output unchanged" {
    const values = [_]model.Span{.{ .text = "?", .explanation = "uncertain\x1b[31m\u{202e}" }};
    var entry: model.Entry = .{ .title = "entry", .kind = .citations, .preamble_spans = &values };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "?: uncertain\\u{1b}[31m\\u{202e}\n") != null);
    const plain = [_]model.Span{ .{ .text = "?" }, .{ .text = " ", .explanation = "no visible abbreviation" } };
    entry.preamble_spans = &plain;
    try std.testing.expect(!entryHasAbbreviations(entry));
    out.clearRetainingCapacity();
    try entryText(&out.writer, entry, false);
    try std.testing.expectEqualStrings("entry  / citations\n? \n", out.written());
    out.clearRetainingCapacity();
    _ = try entryTextFolded(&out, entry, false, .{ .details = false }, &.{}, 0);
    try std.testing.expectEqualStrings("entry  / citations\n? \n", out.written());
}

test "unlinked styled heading companions render once and keep title and level guards" {
    const styles = [_]model.Span{
        .{ .text = "Noun", .bold = true },
        .{ .text = "Noun", .italic = true },
        .{ .text = "Noun", .code = true },
        .{ .text = "Noun", .small = true },
        .{ .text = "Noun", .font_scale = 1.0 / 1.2 },
        .{ .text = "Noun", .font_scale = 1.2 },
        .{ .text = "Noun", .font_scale = 0 },
        .{ .text = "Noun", .superscript = true },
        .{ .text = "Noun", .subscript = true },
        .{ .text = "Noun", .strike = true },
        .{ .text = "Noun", .underline = true },
        .{ .text = "Noun", .foreground = "#ff0000" },
        .{ .text = "Noun", .background = "#ff0000" },
        .{ .text = "Noun", .classes = "label" },
        .{ .text = "Noun", .language = "fr" },
        .{ .text = "Noun", .direction = "rtl" },
        .{ .text = "Noun", .role = .label },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for (styles) |style| {
        const heading = [_]model.Span{style};
        const meaning = [_]model.Span{.{ .text = "Definition." }};
        const blocks = [_]model.Block{
            .{ .kind = .heading, .level = 3, .spans = &heading },
            .{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &meaning },
        };
        const section: model.Section = .{ .level = 3, .title = "Noun", .blocks = &blocks };
        const entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .sections = &.{section} };
        try std.testing.expect(sectionHeadingCompanion(section) != null);
        var wrong = section;
        wrong.title = "Other";
        try std.testing.expect(sectionHeadingCompanion(wrong) == null);
        wrong = section;
        wrong.level = 2;
        try std.testing.expect(sectionHeadingCompanion(wrong) == null);
        for ([_]bool{ false, true }) |color| for ([_]bool{ false, true }) |folded| {
            out.clearRetainingCapacity();
            if (folded) _ = try entryTextFolded(&out, entry, color, .{ .details = true }, &.{}, 0) else try entryText(&out.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Noun"));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Definition."));
            if (color and style.font_scale != null and style.font_scale.? > 0 and style.font_scale.? < 1) try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[2mNoun") != null);
            if (color and style.italic) try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[3mNoun") != null);
            if (color and style.foreground != null) try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[38;2;255;0;0mNoun") != null);
            if (color and style.background != null) {
                const at = std.mem.indexOf(u8, out.written(), "Noun").?;
                try std.testing.expectEqual([3]u8{ 255, 0, 0 }, TypedColorOutputTest.at(out.written(), at).background.?);
                try std.testing.expectEqual([3]u8{ 0, 0, 0 }, TypedColorOutputTest.at(out.written(), at).foreground.?);
            }
        };
    }
}

test "explained heading companions render once with exact title and level guards" {
    const heading = [_]model.Span{.{ .text = "Noun", .explanation = "part of speech" }};
    const meaning = [_]model.Span{.{ .text = "Definition." }};
    const blocks = [_]model.Block{
        .{ .kind = .heading, .level = 3, .spans = &heading },
        .{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &meaning },
    };
    const sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &blocks }};
    const entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .sections = &sections };
    try std.testing.expect(sectionHeadingCompanion(sections[0]) != null);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |folded| {
        out.clearRetainingCapacity();
        if (folded) _ = try entryTextFolded(&out, entry, false, .{ .details = true }, &.{}, 0) else try entryText(&out.writer, entry, false);
        const note_start = std.mem.indexOf(u8, out.written(), "\nAbbreviations\n").?;
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written()[0..note_start], "Noun"));
        try std.testing.expect(std.mem.indexOf(u8, out.written()[0..note_start], "Definition.") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written()[note_start..], "Noun: part of speech\n") != null);
    }
    var wrong_title = sections[0];
    wrong_title.title = "Other";
    try std.testing.expect(sectionHeadingCompanion(wrong_title) == null);
    var wrong_level = sections[0];
    wrong_level.level = 2;
    try std.testing.expect(sectionHeadingCompanion(wrong_level) == null);
    const plain_heading = [_]model.Span{.{ .text = "Noun" }};
    const plain_blocks = [_]model.Block{.{ .kind = .heading, .level = 3, .spans = &plain_heading }};
    try std.testing.expect(sectionHeadingCompanion(.{ .level = 3, .title = "Noun", .blocks = &plain_blocks }) == null);
}

test "typed color swatches render RGB samples and readable plain labels once" {
    const types = @import("blob_encoder").presentation_types;
    const spans = [_]model.Span{.{ .text = "retained table" }};
    const cells = [_]types.Cell{.{ .spans = &spans }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    const table: model.Table = .{ .rows = &rows };
    const cases = .{
        .{ "#ffff00", "\x1b[48;2;255;255;0m" },
        .{ "#008000", "\x1b[48;2;0;128;0m" },
        .{ "#000000", "\x1b[48;2;0;0;0m" },
        .{ "#ffffff", "\x1b[48;2;255;255;255m" },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    inline for (cases) |case| {
        const block: model.Block = .{ .kind = .table, .depth = 1, .spans = &.{}, .table = table, .feature = .{ .kind = "color_swatch", .data = case[0] } };
        try blocksText(&out.writer, &.{block}, false);
        try std.testing.expectEqualStrings("  Color sample " ++ case[0] ++ "\n\n", out.written());
        out.clearRetainingCapacity();
        try blocksText(&out.writer, &.{block}, true);
        try std.testing.expectEqualStrings("  [" ++ case[1] ++ "  \x1b[0m] Color sample " ++ case[0] ++ "\n\n", out.written());
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), case[0]));
        try std.testing.expectEqual(@as(usize, 27), terminal.cellWidth(std.mem.trimEnd(u8, out.written(), "\n")));
        try std.testing.expectEqualStrings("retained table", block.table.?.rows[0].cells[0].spans[0].text);
        out.clearRetainingCapacity();
    }
}

test "unsupported color features preserve exact existing table output" {
    const types = @import("blob_encoder").presentation_types;
    const spans = [_]model.Span{.{ .kind = .link, .text = "Fallback entry", .target = "fallback", .bold = true }};
    const cells = [_]types.Cell{.{ .spans = &spans }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    var block: model.Block = .{ .kind = .table, .spans = &.{}, .table = .{ .rows = &rows } };
    const features = [_]?model.Feature{
        null,
        .{ .kind = "future_feature", .data = "#ffff00" },
        .{ .kind = "color_swatch", .data = "#FFFF00" },
        .{ .kind = "color_swatch", .data = "#ff0" },
        .{ .kind = "color_swatch", .data = "#ffff000" },
        .{ .kind = "color_swatch", .data = "#ffff0g" },
        .{ .kind = "color_swatch", .data = " #ffff00" },
        .{ .kind = "color_swatch", .data = "#ffff00\x1b[0m" },
        .{ .kind = "color_swatch", .data = "#ffff00", .language = "en" },
        .{ .kind = "color_swatch", .data = "#ffff00", .tail_kind = "text" },
        .{ .kind = "color_swatch", .data = "#ffff00", .tail = "extra" },
    };
    var baseline: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer baseline.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |color| {
        try tableText(&baseline.writer, block.table.?, color, null);
        for (features) |feature| {
            block.feature = feature;
            try blocksText(&out.writer, &.{block}, color);
            try std.testing.expectEqualStrings(baseline.written(), out.written());
            out.clearRetainingCapacity();
        }
        block.feature = .{ .kind = "color_swatch", .data = "#ffff00" };
        block.kind = .paragraph;
        try blocksText(&out.writer, &.{block}, color);
        try std.testing.expectEqualStrings(baseline.written(), out.written());
        out.clearRetainingCapacity();
        block.kind = .table;
        baseline.clearRetainingCapacity();
    }
    block.table = null;
    try std.testing.expect(colorSwatchRgb(block) == null);
}

test "ordinary block display collapses ASCII runs across styles links and trails without editing spans" {
    const values = [_]model.Span{
        .{ .text = "ste  " },
        .{ .kind = .link, .text = " street", .target = "Street target", .trail = "  ", .bold = true },
        .{ .text = "save\t\tword", .italic = true },
    };
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try spansTextDisplayProjected(&plain.writer, &values, false, null, true);
    try std.testing.expectEqualStrings("ste street save word", plain.written());
    var styled: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer styled.deinit();
    try spansTextDisplayProjected(&styled.writer, &values, true, null, true);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[1m") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[3m") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[36mstreet") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "  ") == null);
    try std.testing.expectEqualStrings("ste  ", values[0].text);
    try std.testing.expectEqualStrings(" street", values[1].text);
    try std.testing.expectEqualStrings("Street target", values[1].target);
    try std.testing.expectEqualStrings("  ", values[1].trail);
}

test "ordinary display keeps code Poem NBSP explicit breaks and existing raw span output" {
    const values = [_]model.Span{
        .{ .text = "a\u{a0}\u{a0}b  " },
        .{ .kind = .line_break },
        .{ .text = "  c\t d", .code = true },
        .{ .kind = .line_break },
        .{ .text = "  e\t\t f" },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try spansTextDisplayProjected(&out.writer, &values, false, null, true);
    try std.testing.expectEqualStrings("a\u{a0}\u{a0}b \n  c\t d\n e f", out.written());
    out.clearRetainingCapacity();
    try spansText(&out.writer, &values, false);
    try std.testing.expectEqualStrings("a\u{a0}\u{a0}b  \n  c\t d\n  e\t\t f", out.written());
    const poem = [_]model.Span{
        .{ .text = "p  q" },
        .{ .text = " r  s", .classes = "wikidict-poem" },
    };
    out.clearRetainingCapacity();
    try spansTextDisplayProjected(&out.writer, &poem, false, null, true);
    try std.testing.expectEqualStrings("p  q r  s", out.written());
}

test "human block whitespace projection preserves preformatted table and JSON data" {
    const values = [_]model.Span{.{ .text = "ste  street" }};
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &values },
        .{ .kind = .preformatted, .spans = &values },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try blocksText(&out.writer, &blocks, false);
    try std.testing.expectEqualStrings("ste street\n\n    ste  street\n", out.written());
    out.clearRetainingCapacity();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(std.testing.allocator);
    var projection: PoemProjection = .{ .frame = &out, .allocator = std.testing.allocator, .lines = &lines };
    try blocksTextProjected(&out.writer, &blocks, false, &projection);
    try std.testing.expectEqualStrings("ste street\n\n    ste  street\n", out.written());
    try std.testing.expectEqual(@as(usize, 0), lines.items.len);
    const types = @import("blob_encoder").presentation_types;
    const cells = [_]types.Cell{.{ .spans = &values }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    out.clearRetainingCapacity();
    try tableText(&out.writer, .{ .rows = &rows }, false, null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ste  street") != null);
    const sections = [_]model.Section{.{ .level = 2, .title = "ordinary", .blocks = &blocks }};
    const entries = [_]model.Entry{.{ .title = "entry", .kind = .language, .sections = &sections }};
    out.clearRetainingCapacity();
    try json(&out.writer, .{ .operation = .lookup, .query = "entry", .kind = .language, .language = null, .record_count = 1, .total_matches = 1, .entries = &entries });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ste  street") != null);
    try std.testing.expectEqualStrings("ste  street", entries[0].sections[0].blocks[0].spans[0].text);
}

test "reference display collapses ordinary whitespace and preserves code and Poem" {
    const ordinary = [_]model.Span{
        .{ .text = "one  " },
        .{ .kind = .link, .text = " two", .target = "Two", .trail = "  " },
        .{ .text = "three\t\tfour" },
    };
    const code = [_]model.Span{.{ .text = "code  words", .code = true }};
    const poem = [_]model.Span{.{ .text = "verse  words", .classes = "wikidict-poem" }};
    const references = [_]model.Reference{
        .{ .number = 1, .group_number = 1, .spans = &ordinary },
        .{ .number = 2, .group_number = 2, .spans = &code },
        .{ .number = 3, .group_number = 3, .spans = &poem },
    };
    const entry: model.Entry = .{ .title = "entry", .kind = .citations, .references = &references };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[1] one two three four\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[2] code  words\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "[3] verse  words\n") != null);
    try std.testing.expectEqualStrings("one  ", ordinary[0].text);
    try std.testing.expectEqualStrings(" two", ordinary[1].text);
    try std.testing.expectEqualStrings("  ", ordinary[1].trail);
}

test "script display keeps one marker across source welcome parentheses and external link" {
    const spans = [_]model.Span{
        .{ .kind = .link, .text = "IPA", .target = "IPA" },
        .{ .text = "(", .superscript = true },
        .{ .kind = .external_link, .text = "am", .target = "https://en.wikipedia.org/wiki/Amharic#Phonology", .superscript = true },
        .{ .text = ")", .superscript = true },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |color| {
        out.clearRetainingCapacity();
        try spansText(&out.writer, &spans, color);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "^"));
        try std.testing.expectEqual(@as(usize, 8), terminal.cellWidth(out.written()));
        if (!color) try std.testing.expectEqualStrings("IPA^(am)", out.written());
        if (color) try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[36mam") != null);
    }
    try std.testing.expectEqualStrings("am", spans[2].text);
    try std.testing.expectEqualStrings("https://en.wikipedia.org/wiki/Amharic#Phonology", spans[2].target);
}

test "script display preserves trails references style boundaries and physical lines" {
    const spans = [_]model.Span{
        .{ .kind = .link, .text = "ab", .trail = "cd", .target = "target", .superscript = true },
        .{ .text = "", .italic = true },
        .{ .text = "E", .bold = true, .superscript = true },
        .{ .text = " / " },
        .{ .text = "x", .subscript = true },
        .{ .text = "y", .italic = true, .subscript = true },
        .{ .text = "[1]", .role = .reference, .superscript = true },
        .{ .text = "Z", .superscript = true },
        .{ .kind = .line_break },
        .{ .text = "Q\nR", .superscript = true },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try spansText(&out.writer, &spans, false);
    try std.testing.expectEqualStrings("^abcdE / _xy[1]^Z\n^Q\nR", out.written());
    try std.testing.expectEqualStrings("cd", spans[0].trail);
    out.clearRetainingCapacity();
    try spansText(&out.writer, spans[2..3], false);
    try std.testing.expectEqualStrings("^E", out.written());
}

test "script display table widths ignore semantic span fragmentation" {
    terminal.initLocale();
    const types = @import("blob_encoder").presentation_types;
    const parts = [_]model.Span{
        .{ .text = "(", .superscript = true },
        .{ .kind = .external_link, .text = "am", .target = "https://en.wikipedia.org/wiki/Amharic#Phonology", .superscript = true },
        .{ .text = ")", .superscript = true },
    };
    const whole = [_]model.Span{.{ .text = "(am)", .superscript = true }};
    const plain = [_]model.Span{.{ .text = "next" }};
    const split_cells = [_]types.Cell{ .{ .spans = &parts }, .{ .spans = &plain } };
    const whole_cells = [_]types.Cell{ .{ .spans = &whole }, .{ .spans = &plain } };
    const split_rows = [_]types.Row{.{ .cells = &split_cells }};
    const whole_rows = [_]types.Row{.{ .cells = &whole_cells }};
    var a: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer a.deinit();
    var b: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer b.deinit();
    try tableText(&a.writer, .{ .rows = &split_rows }, false, null);
    try tableText(&b.writer, .{ .rows = &whole_rows }, false, null);
    try std.testing.expectEqualStrings(b.written(), a.written());
    const width = terminal.cellWidth(a.written());
    a.clearRetainingCapacity();
    try tableText(&a.writer, .{ .rows = &split_rows }, true, null);
    try std.testing.expectEqual(width, terminal.cellWidth(a.written()));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, a.written(), "^"));
}

const NarrowTableTest = struct {
    fn plain(a: std.mem.Allocator, text: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var i: usize = 0;
        while (i < text.len) {
            if (terminal.sgrLength(text[i..])) |n| i += n else {
                try out.append(a, text[i]);
                i += 1;
            }
        }
        return out.toOwnedSlice(a);
    }
    fn framed(text: []const u8, columns: usize) !usize {
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or std.mem.startsWith(u8, line, "  Row ")) continue;
            try std.testing.expect(terminal.cellWidth(line) <= columns);
            try std.testing.expect(std.mem.startsWith(u8, line, "  │ "));
            try std.testing.expect(std.mem.endsWith(u8, line, " │"));
            count += 1;
        }
        return count;
    }
};

test "ordinary lists hang at the emitted marker width without changing their text" {
    terminal.initLocale();
    const a = std.testing.allocator;
    const examples = [_]model.Block{
        .{ .kind = .list_item, .depth = 1, .spans = &.{.{ .text = "Lesego o a kua/Lesego o buela kwa godimo" }} },
        .{ .kind = .list_item, .depth = 1, .number = "１０", .spans = &.{ .{ .text = "one two three four" }, .{ .kind = .line_break }, .{ .text = "five" } } },
        .{ .kind = .definition, .spans = &.{.{ .text = "one two three four" }} },
    };
    for ([_]bool{ false, true }) |color| {
        var raw: std.Io.Writer.Allocating = .init(a);
        defer raw.deinit();
        try blocksText(&raw.writer, &examples, color);
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty;
        defer lines.deinit(a);
        var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &lines };
        try blocksTextProjected(&text.writer, &examples, color, &projection);
        try std.testing.expectEqualStrings(raw.written(), text.written());
        try std.testing.expectEqual(@as(usize, 4), lines.items.len);
        for (lines.items, [_]usize{ 4, 8, 8, 3 }) |line, cells| try std.testing.expectEqual(cells, line.continuation_left);
        try std.testing.expectEqual(@as(usize, 8), lines.items[2].left);
        const rows = try terminal.wrapStyledProjected(a, text.written(), 38, lines.items);
        defer a.free(rows);
        try std.testing.expectEqualStrings(if (color) "godimo\x1b[0m" else "godimo", rows[1].bytes);
        try std.testing.expectEqual(@as(usize, 4), rows[1].left);
        const narrow = try terminal.wrapStyledProjected(a, text.written(), 3, lines.items);
        defer a.free(narrow);
        for (narrow) |row| try std.testing.expect(row.left + terminal.cellWidth(row.bytes) <= 3);
    }
}

test "indented paragraphs keep their authored depth across wraps and line breaks" {
    terminal.initLocale();
    const a = std.testing.allocator;
    const block: model.Block = .{ .kind = .indent, .depth = 1, .list_path = ":", .spans = &.{
        .{ .text = "[2] System ti comunicatsia" }, .{ .kind = .line_break }, .{ .text = "anamisa" },
    } };
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(a);
    var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &lines };
    try blocksTextProjected(&text.writer, &.{block}, false, &projection);
    try std.testing.expectEqualStrings("  [2] System ti comunicatsia\nanamisa\n", text.written());
    const rows = try terminal.wrapStyledProjected(a, text.written(), 15, lines.items);
    defer a.free(rows);
    try std.testing.expect(rows.len >= 3);
    try std.testing.expect(std.mem.startsWith(u8, rows[0].bytes, "  [2]"));
    for (rows[1..]) |row| {
        if (row.bytes.len != 0) try std.testing.expectEqual(@as(usize, 2), row.left);
    }
}

test "list table markers share the first row without marking continuation tables" {
    const types = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    terminal.initLocale();
    const cells = [_]types.Cell{.{ .spans = &.{.{ .text = "payload" }} }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    const table: model.Table = .{ .rows = &rows };
    for ([_]bool{ false, true }) |color| {
        for ([_][]const u8{ "", "3.2" }) |number| {
            const item: model.Block = .{ .kind = .list_item, .depth = 2, .list_path = "**", .number = number, .table = table };
            const continuation: model.Block = .{ .kind = .table, .depth = 2, .list_path = "**", .table = table };
            var text: std.Io.Writer.Allocating = .init(a);
            defer text.deinit();
            try blocksText(&text.writer, &.{ item, continuation }, color);
            const visible = try NarrowTableTest.plain(a, text.written());
            defer a.free(visible);
            const prefix = if (number.len == 0) "    • │ payload │\n" else "    3.2. │ payload │\n";
            try std.testing.expect(std.mem.startsWith(u8, visible, prefix));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, visible, if (number.len == 0) "• " else "3.2. "));
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, visible, "payload"));
            var legacy: std.Io.Writer.Allocating = .init(a);
            defer legacy.deinit();
            try tableText(&legacy.writer, table, color, null);
            try std.testing.expect(std.mem.endsWith(u8, text.written(), legacy.written()));
            try std.testing.expectEqualStrings("**", item.list_path);
            try std.testing.expectEqualStrings("payload", item.table.?.rows[0].cells[0].spans[0].text);
        }
    }
}

test "list table captions and narrow styled grids preserve marker and projection geometry" {
    const types = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    terminal.initLocale();
    const caption = [_]model.Span{
        .{ .text = "Caption" }, .{ .kind = .line_break },
        .{ .kind = .line_break, .classes = "wikidict-poem wikidict-poem-indent-5" },
        .{ .text = "Second", .classes = "wikidict-poem wikidict-poem-indent-2" }, .{ .kind = .line_break },
        .{ .text = "RTL", .classes = "wikidict-poem wikidict-poem-indent-3 wikidict-poem-dir-rtl" },
    };
    const content = [_]model.Span{.{ .kind = .link, .text = "猫éABCDEFGHIJKLMNO payload tail", .target = "preserved target", .bold = true }};
    const cells = [_]types.Cell{.{ .spans = &content, .background = "#aabbcc" }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    const block: model.Block = .{ .kind = .list_item, .depth = 1, .list_path = "*", .table = .{ .caption = &caption, .rows = &rows } };
    for ([_]bool{ false, true }) |color| for ([_]usize{ 36, 76, 116 }) |width| {
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        var metadata: std.ArrayList(terminal.PoemLine) = .empty;
        defer metadata.deinit(a);
        var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &metadata, .table_columns = width };
        try blocksTextProjected(&text.writer, &.{block}, color, &projection);
        const visible = try NarrowTableTest.plain(a, text.written());
        defer a.free(visible);
        try std.testing.expect(std.mem.startsWith(u8, visible, "  • Caption\n\n    Second\n    RTL\n"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, visible, "• "));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, visible, "tail"));
        var empty_indented = false;
        var second_indented = false;
        var rtl_indented = false;
        for (metadata.items) |point| {
            empty_indented = empty_indented or (point.left == 5 and point.lead_cells == 0);
            second_indented = second_indented or (point.left == 2 and point.lead_cells == 4);
            rtl_indented = rtl_indented or (point.right == 3 and point.lead_cells == 4);
        }
        try std.testing.expect(empty_indented and second_indented and rtl_indented);
        const wrapped = try terminal.wrapStyledProjected(a, text.written(), width, metadata.items);
        defer a.free(wrapped);
        var first = true;
        var marker_count: usize = 0;
        for (wrapped) |line| {
            try std.testing.expect(terminal.cellWidth(line.bytes) + line.left + line.right <= width);
            marker_count += std.mem.count(u8, line.bytes, "• ");
            if (first) try std.testing.expect(std.mem.startsWith(u8, line.bytes, "  • Caption"));
            first = false;
        }
        try std.testing.expectEqual(@as(usize, 1), marker_count);
        try std.testing.expectEqualStrings("preserved target", content[0].target);
        try std.testing.expectEqualStrings("#aabbcc", cells[0].background.?);
        try std.testing.expect(content[0].bold);
    };
}

test "typed tables fit welcome body widths without changing unbounded display" {
    const types = @import("blob_encoder").presentation_types;
    const heading = [_]model.Span{.{ .text = "translation" }};
    const french = [_]model.Span{ .{ .text = "French : " }, .{ .kind = .link, .text = "Bienvenue sur le Wiktionnaire", .target = "Bienvenue sur le Wiktionnaire" } };
    const greek = [_]model.Span{ .{ .text = "greek : " }, .{ .kind = .link, .text = "καλωσορίσατε στο Βικιλεξικό", .target = "καλωσορίσατε στο Βικιλεξικό" }, .{ .text = "!" } };
    const h = [_]types.Cell{.{ .header = true, .spans = &heading }};
    const f = [_]types.Cell{.{ .spans = &french }};
    const g = [_]types.Cell{.{ .spans = &greek }};
    const rows = [_]types.Row{ .{ .cells = &h }, .{ .cells = &f }, .{ .cells = &g } };
    const table: model.Table = .{ .rows = &rows };
    const a = std.testing.allocator;
    terminal.initLocale();
    for ([_]bool{ false, true }) |color| {
        var baseline: std.Io.Writer.Allocating = .init(a);
        defer baseline.deinit();
        try tableText(&baseline.writer, table, color, null);
        try std.testing.expectEqual(@as(usize, 3), try NarrowTableTest.framed(baseline.written(), 44));
        for ([_]usize{ 40, 80, 120 }) |screen| {
            const column = if (screen < 80) 3 else @min(36, screen / 3) + 3;
            const width = screen - column - 1;
            var text: std.Io.Writer.Allocating = .init(a);
            defer text.deinit();
            var metadata: std.ArrayList(terminal.PoemLine) = .empty;
            defer metadata.deinit(a);
            var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &metadata, .table_columns = width };
            try tableText(&text.writer, table, color, &projection);
            const framed = try NarrowTableTest.framed(text.written(), width);
            try std.testing.expectEqual(@as(usize, 0), metadata.items.len);
            if (screen == 40) try std.testing.expect(framed > 3) else try std.testing.expectEqualStrings(baseline.written(), text.written());
            const visible = try NarrowTableTest.plain(a, text.written());
            defer a.free(visible);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, visible, "translation"));
            const wrapped = try terminal.wrapStyledProjected(a, text.written(), width, metadata.items);
            defer a.free(wrapped);
            var physical: usize = 0;
            for (wrapped) |line| if (line.bytes.len != 0) {
                try std.testing.expect(std.mem.startsWith(u8, line.bytes, "  │ ") and std.mem.endsWith(u8, line.bytes, " │"));
                physical += 1;
            };
            try std.testing.expectEqual(framed, physical);
        }
    }
    try std.testing.expectEqualStrings("Bienvenue sur le Wiktionnaire", french[1].target);
    try std.testing.expectEqualStrings("καλωσορίσατε στο Βικιλεξικό", greek[1].text);
}

test "narrow typed table cells preserve Unicode styles spans and literal whitespace" {
    const types = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    terminal.initLocale();
    const literal = "  猫é猫éABCDEFGHIJKLMNO   tail  ";
    const values = [_]model.Span{.{ .kind = .link, .text = literal, .target = "same target", .bold = true, .italic = true, .code = true }};
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try spansText(&styled.writer, &values, true);
    const cell_lines = try tableCellRows(a, styled.written(), 8);
    defer a.free(cell_lines);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    var carried = false;
    for (cell_lines, 0..) |line, i| {
        try std.testing.expect(terminal.cellWidth(line.bytes) <= 8);
        const visible = try NarrowTableTest.plain(a, line.bytes);
        defer a.free(visible);
        try std.testing.expect(std.unicode.utf8ValidateSlice(visible));
        try joined.appendSlice(a, visible);
        if (i != 0 and line.carry.link and line.carry.bold and line.carry.italic) carried = true;
    }
    try std.testing.expect(carried);
    try std.testing.expectEqualStrings(literal, joined.items);
    const head = [_]model.Span{.{ .text = "wide header with a colspan" }};
    const first = [_]types.Cell{ .{ .spans = &head, .header = true, .colspan = 2 }, .{ .spans = &.{.{ .text = "third" }} } };
    const second = [_]types.Cell{ .{ .spans = &values, .rowspan = 2 }, .{ .spans = &.{.{ .text = "other long unbreakable ABCDEFGHIJKLMNOP" }}, .colspan = 2 } };
    const third = [_]types.Cell{ .{ .spans = &.{.{ .text = "next" }} }, .{ .spans = &.{.{ .text = "last" }} } };
    const rows = [_]types.Row{ .{ .cells = &first }, .{ .cells = &second }, .{ .cells = &third } };
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    var metadata: std.ArrayList(terminal.PoemLine) = .empty;
    defer metadata.deinit(a);
    var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &metadata, .table_columns = 36 };
    try tableText(&text.writer, .{ .rows = &rows }, true, &projection);
    try std.testing.expect(try NarrowTableTest.framed(text.written(), 36) > 3);
    try std.testing.expectEqual(@as(u16, 2), first[0].colspan);
    try std.testing.expectEqual(@as(u16, 2), second[0].rowspan);
    try std.testing.expectEqualStrings("same target", values[0].target);
    // Seven columns cannot each retain a two-cell glyph and separators in36.
    const many = [_]types.Cell{
        .{ .spans = &head, .header = true }, .{ .spans = &values }, .{ .spans = &head },
        .{ .spans = &head },                 .{ .spans = &head },   .{ .spans = &head },
        .{ .spans = &head },
    };
    const crowded = [_]types.Row{.{ .cells = &many }};
    text.clearRetainingCapacity();
    try tableText(&text.writer, .{ .rows = &crowded }, true, &projection);
    try std.testing.expectEqual(@as(usize, 7), std.mem.count(u8, text.written(), "  Row 1, column "));
    try std.testing.expect(try NarrowTableTest.framed(text.written(), 36) >= 7);
}

const TypedColorOutputTest = struct {
    const Colors = struct { foreground: ?[3]u8 = null, background: ?[3]u8 = null };
    // Independent observation of renderer-emitted color and reset atoms only.
    fn at(text: []const u8, limit: usize) Colors {
        var colors: Colors = .{};
        var pos: usize = 0;
        while (pos < limit) {
            if (terminal.sgrLength(text[pos..])) |n| {
                const code = text[pos .. pos + n];
                if (std.mem.eql(u8, code, "\x1b[0m")) colors = .{} else {
                    const foreground = std.mem.startsWith(u8, code, "\x1b[38;2;");
                    if (foreground or std.mem.startsWith(u8, code, "\x1b[48;2;")) {
                        var values = std.mem.splitScalar(u8, code[7 .. code.len - 1], ';');
                        const rgb: [3]u8 = .{
                            std.fmt.parseInt(u8, values.next().?, 10) catch unreachable,
                            std.fmt.parseInt(u8, values.next().?, 10) catch unreachable,
                            std.fmt.parseInt(u8, values.next().?, 10) catch unreachable,
                        };
                        if (foreground) colors.foreground = rgb else colors.background = rgb;
                    }
                }
                pos += n;
            } else pos += 1;
        }
        return colors;
    }
    fn fill(text: []const u8, left: usize, right: usize, rgb: [3]u8) !void {
        var pos = left;
        var visible: usize = 0;
        while (pos < right) {
            if (terminal.sgrLength(text[pos..])) |n| pos += n else {
                try std.testing.expectEqual(rgb, at(text, pos).background.?);
                pos += std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
                visible += 1;
            }
        }
        try std.testing.expect(visible >= 2); // Includes both cell padding spaces.
    }
};

test "typed span foreground preserves plain text links and truecolor wrap state" {
    const a = std.testing.allocator;
    const spans = [_]model.Span{
        .{ .text = "green", .foreground = "#008000" },
        .{ .kind = .link, .text = "blue", .target = "same target", .foreground = "#1c39bb", .italic = true },
        .{ .text = "plain" },
        .{ .text = "invalid", .foreground = "red" },
    };
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try spansText(&plain.writer, &spans, false);
    try spansText(&styled.writer, &spans, true);
    try std.testing.expectEqualStrings("greenblueplaininvalid", plain.written());
    const visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    try std.testing.expectEqual([3]u8{ 0, 128, 0 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "green").?).foreground.?);
    try std.testing.expectEqual([3]u8{ 28, 57, 187 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "blue").?).foreground.?);
    try std.testing.expect(TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "plain").?).foreground == null);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[36m") == null);
    try std.testing.expectEqualStrings("same target", spans[1].target);
    for ([_]?[]const u8{ null, "red", "#FFF000", "#fff", "#ffff0000", "#gggggg", "#ffff00;" }) |invalid| {
        try std.testing.expect(canonicalRgb(invalid) == null);
    }
    const long = [_]model.Span{.{ .text = "ABCDEFGHIJKLMNO", .foreground = "#010924", .bold = true }};
    styled.clearRetainingCapacity();
    try spansText(&styled.writer, &long, true);
    const wrapped = try terminal.wrapStyled(a, styled.written(), 4);
    defer a.free(wrapped);
    try std.testing.expect(wrapped.len >= 3);
    try std.testing.expectEqual([3]u8{ 1, 9, 36 }, wrapped[1].carry.foreground.?);
    try std.testing.expect(wrapped[1].carry.bold and !wrapped[1].carry.strike and !wrapped[1].carry.link);
}

test "typed table backgrounds cover all Bleoh cells padding wraps and rowspans without changing plain output" {
    const types = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    terminal.initLocale();
    const labels = [_][]const u8{ "blæc", "grǣg", "hwīt", "seolfor", "gold", "rēod", "basu", "hǣwen", "grēne", "geolu", "geolorēad" };
    const colors = [_][]const u8{ "#000000", "#808080", "#ffffff", "#c0c0c0", "#ffd700", "#ff0000", "#800080", "#0000ff", "#008000", "#ffff00", "#ffa500" };
    var label_spans: [11][1]model.Span = undefined;
    const blank = [_]model.Span{.{ .text = "\u{a0}" }};
    var cells: [11][2]types.Cell = undefined;
    var rows: [11]types.Row = undefined;
    for (labels, colors, 0..) |label, background, i| {
        label_spans[i] = .{.{ .kind = .link, .text = label, .target = if (i == 3) "Seolfor" else label }};
        cells[i] = .{ .{ .spans = &label_spans[i], .background = "#eeeeee" }, .{ .spans = &blank, .background = background } };
        rows[i] = .{ .cells = &cells[i] };
    }
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try tableText(&plain.writer, .{ .rows = &rows }, false, null);
    try tableText(&styled.writer, .{ .rows = &rows }, true, null);
    const visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    try std.testing.expect(std.mem.indexOfScalar(u8, plain.written(), 0x1b) == null);
    var lines = std.mem.splitScalar(u8, styled.written(), '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const first = std.mem.indexOf(u8, line, "│").?;
        const middle = std.mem.indexOfPos(u8, line, first + "│".len, "│").?;
        const last = std.mem.indexOfPos(u8, line, middle + "│".len, "│").?;
        try TypedColorOutputTest.fill(line, first + "│".len, middle, .{ 238, 238, 238 });
        try TypedColorOutputTest.fill(line, middle + "│".len, last, canonicalRgb(colors[count]).?);
        for ([_]usize{ first, middle, last }) |position| try std.testing.expect(TypedColorOutputTest.at(line, position).background == null);
        try std.testing.expect(std.mem.indexOf(u8, line, labels[count]) != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "\u{a0}") != null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 11), count); // Eleven label cells + eleven swatches.
    try std.testing.expectEqualStrings("Seolfor", label_spans[3][0].target);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "Color sample") == null);
    for (&cells) |*row| {
        for (row) |*cell| cell.background = null;
    }
    var baseline: std.Io.Writer.Allocating = .init(a);
    defer baseline.deinit();
    try tableText(&baseline.writer, .{ .rows = &rows }, false, null);
    try std.testing.expectEqualStrings(baseline.written(), plain.written());

    const long = [_]model.Span{.{ .text = "ABCDEFGH 猫é end", .kind = .link, .target = "unchanged", .foreground = "#010924", .bold = true, .code = true }};
    const first = [_]types.Cell{ .{ .spans = &long, .rowspan = 2, .background = "#01796f" }, .{ .spans = &.{.{ .text = "other" }}, .background = "#ff4040" } };
    const second = [_]types.Cell{.{ .spans = &.{.{ .text = "next" }} }};
    const spanning = [_]types.Row{ .{ .cells = &first }, .{ .cells = &second } };
    plain.clearRetainingCapacity();
    styled.clearRetainingCapacity();
    var pm: std.ArrayList(terminal.PoemLine) = .empty;
    defer pm.deinit(a);
    var sm: std.ArrayList(terminal.PoemLine) = .empty;
    defer sm.deinit(a);
    var pp: PoemProjection = .{ .frame = &plain, .allocator = a, .lines = &pm, .table_columns = 20 };
    var sp: PoemProjection = .{ .frame = &styled, .allocator = a, .lines = &sm, .table_columns = 20 };
    try tableText(&plain.writer, .{ .rows = &spanning }, false, &pp);
    try tableText(&styled.writer, .{ .rows = &spanning }, true, &sp);
    const unstyled = try NarrowTableTest.plain(a, styled.written());
    defer a.free(unstyled);
    try std.testing.expectEqualStrings(plain.written(), unstyled);
    try std.testing.expect(try NarrowTableTest.framed(unstyled, 20) > 2);
    var wrapped_lines = std.mem.splitScalar(u8, styled.written(), '\n');
    while (wrapped_lines.next()) |line| {
        if (line.len == 0) continue;
        const left = std.mem.indexOf(u8, line, "│").?;
        const right = std.mem.indexOfPos(u8, line, left + "│".len, "│").?;
        try TypedColorOutputTest.fill(line, left + "│".len, right, .{ 1, 121, 111 });
    }
    const ordinary = [_]model.Span{.{ .text = "outside" }};
    try spansText(&styled.writer, &ordinary, true);
    const end = std.mem.lastIndexOf(u8, styled.written(), "outside").?;
    try std.testing.expect(TypedColorOutputTest.at(styled.written(), end).background == null);
    try std.testing.expect(TypedColorOutputTest.at(styled.written(), end).foreground == null);
}

test "section heading companions retain authored depth once through plain colored and folded output" {
    const a = std.testing.allocator;
    const title = "Se beiga la conchugazión benasquesa 猫.";
    const rich = [_]model.Span{
        .{ .text = "Se beiga ", .italic = true },
        .{ .kind = .link, .text = "la conchugazión benasquesa 猫", .target = "templlar/conj.BEN", .bold = true, .italic = true, .foreground = "#01796f" },
        .{ .text = ".", .italic = true },
    };
    const plain = [_]model.Span{.{ .text = "Plain indented" }};
    const heading_only = [_]model.Block{.{ .kind = .heading, .level = 4, .depth = 1, .list_path = ":", .spans = &rich }};
    const plain_only = [_]model.Block{.{ .kind = .heading, .level = 4, .depth = 1, .list_path = ":", .spans = &plain }};
    const section: model.Section = .{ .level = 4, .title = title, .blocks = &heading_only };
    const plain_section: model.Section = .{ .level = 4, .title = "Plain indented", .blocks = &plain_only };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    try std.testing.expect(sectionHeadingCompanion(plain_section) != null);
    var zero_blocks = heading_only;
    zero_blocks[0].depth = 0;
    zero_blocks[0].list_path = "";
    const zero: model.Section = .{ .level = 4, .title = title, .blocks = &zero_blocks };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try sectionTextProjected(&out.writer, section, false, null);
    try std.testing.expectEqualStrings("\n  Se beiga la conchugazión benasquesa 猫.\n", out.written());
    out.clearRetainingCapacity();
    try sectionTextProjected(&out.writer, plain_section, false, null);
    try std.testing.expectEqualStrings("\n  Plain indented\n", out.written());
    out.clearRetainingCapacity();
    try sectionTextProjected(&out.writer, zero, false, null);
    try std.testing.expectEqualStrings("\nSe beiga la conchugazión benasquesa 猫.\n", out.written());
    const sections = [_]model.Section{ section, .{ .level = 3, .title = "After", .blocks = &.{} } };
    const entry: model.Entry = .{ .title = "templlar", .kind = .language, .language = "aragonés", .sections = &sections };
    for ([_]bool{ false, true }) |folded| {
        var expected: std.Io.Writer.Allocating = .init(a);
        defer expected.deinit();
        if (folded) _ = try entryTextFolded(&expected, entry, false, .{ .details = true }, &.{}, 0) else try entryText(&expected.writer, entry, false);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, expected.written(), title));
        try std.testing.expect(std.mem.indexOf(u8, expected.written(), "  Se beiga la conchugazión benasquesa 猫.") != null);
        out.clearRetainingCapacity();
        if (folded) _ = try entryTextFolded(&out, entry, true, .{ .details = true }, &.{}, 0) else try entryText(&out.writer, entry, true);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[38;2;1;121;111m") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[1m") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[3m") != null);
        var stripped: std.Io.Writer.Allocating = .init(a);
        defer stripped.deinit();
        var pos: usize = 0;
        while (pos < out.written().len) {
            if (terminal.sgrLength(out.written()[pos..])) |n| pos += n else {
                try stripped.writer.writeByte(out.written()[pos]);
                pos += 1;
            }
        }
        try std.testing.expectEqualStrings(expected.written(), stripped.written());
    }
    try std.testing.expectEqualStrings("templlar/conj.BEN", rich[1].target);
    try std.testing.expectEqualStrings("#01796f", rich[1].foreground.?);
    try std.testing.expect(rich[1].bold and rich[1].italic);
}

test "typed span background paints trails spaces wraps and restores the outer cell base" {
    const types = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    const spans = [_]model.Span{
        .{ .kind = .link, .text = "inner", .trail = "s", .target = "Unchanged", .background = "#ff0000", .foreground = "#0000ff" },
        .{ .text = "  ", .background = "#008000" },
        .{ .text = "outer" },
        .{ .kind = .line_break, .trail = "trail", .background = "#ff0000" },
        .{ .text = "after" },
    };
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try spansText(&plain.writer, &spans, false);
    try spansText(&styled.writer, &spans, true);
    try std.testing.expectEqualStrings("inners  outer\ntrailafter", plain.written());
    const visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    const inner = std.mem.indexOf(u8, styled.written(), "inner").?;
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, TypedColorOutputTest.at(styled.written(), inner).background.?);
    const link_trail = std.mem.indexOfPos(u8, styled.written(), inner + 5, "s").?;
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, TypedColorOutputTest.at(styled.written(), link_trail).background.?);
    const spaces = std.mem.indexOf(u8, styled.written(), "  ").?;
    try std.testing.expectEqual([3]u8{ 0, 128, 0 }, TypedColorOutputTest.at(styled.written(), spaces).background.?);
    try std.testing.expect(TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "outer").?).background == null);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "trail").?).background.?);
    try std.testing.expect(TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "after").?).background == null);
    try std.testing.expectEqualStrings("Unchanged", spans[0].target);

    const painted_spaces = [_]model.Span{ .{ .text = "  ", .background = "#008000" }, .{ .text = "body" } };
    styled.clearRetainingCapacity();
    try spansTextDisplayProjected(&styled.writer, &painted_spaces, true, null, true);
    const painted_visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(painted_visible);
    try std.testing.expectEqualStrings("  body", painted_visible);
    plain.clearRetainingCapacity();
    try spansTextDisplayProjected(&plain.writer, &painted_spaces, false, null, true);
    try std.testing.expectEqualStrings(plain.written(), painted_visible);

    const cells = [_]types.Cell{.{ .spans = spans[0..3], .background = "#abcdef" }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    styled.clearRetainingCapacity();
    try tableText(&styled.writer, .{ .rows = &rows }, true, null);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "inner").?).background.?);
    try std.testing.expectEqual([3]u8{ 171, 205, 239 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "outer").?).background.?);
    const long = [_]model.Span{.{ .text = "ABCDEFGHIJKLMNO", .background = "#010924", .bold = true }};
    styled.clearRetainingCapacity();
    try spansText(&styled.writer, &long, true);
    const wrapped = try terminal.wrapStyled(a, styled.written(), 4);
    defer a.free(wrapped);
    try std.testing.expect(wrapped.len >= 3);
    try std.testing.expectEqual([3]u8{ 1, 9, 36 }, wrapped[1].carry.background.?);
}

test "authored backgrounds select sRGB contrast while explicit foreground and theme links remain authoritative" {
    const types = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, contrastForeground(.{ 255, 253, 208 }));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, contrastForeground(.{ 0, 0, 128 }));
    // This middle gray selects black by the actual contrast ratios.
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, contrastForeground(.{ 119, 119, 119 }));
    const spans = [_]model.Span{
        .{ .text = "pale", .background = "#fffdd0" },
        .{ .text = "dark", .background = "#000080" },
        .{ .text = "authored", .background = "#fffdd0", .foreground = "#123456" },
        .{ .kind = .link, .text = "themeLink", .target = "Theme" },
        .{ .text = "neighbor" },
    };
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try spansText(&plain.writer, &spans, false);
    try spansText(&styled.writer, &spans, true);
    const visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "pale").?).foreground.?);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "dark").?).foreground.?);
    try std.testing.expectEqual([3]u8{ 18, 52, 86 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "authored").?).foreground.?);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[36mthemeLink") != null);
    try std.testing.expect(TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "neighbor").?).foreground == null);

    const long_link = [_]model.Span{.{ .kind = .link, .text = "ABCDEFGHIJKLMNO", .target = "Unchanged", .background = "#fffdd0" }};
    styled.clearRetainingCapacity();
    try spansText(&styled.writer, &long_link, true);
    const wrapped = try terminal.wrapStyled(a, styled.written(), 4);
    defer a.free(wrapped);
    try std.testing.expect(wrapped.len >= 3 and wrapped[1].carry.underline);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, wrapped[1].carry.foreground.?);
    try std.testing.expectEqual([3]u8{ 255, 253, 208 }, wrapped[1].carry.background.?);
    try std.testing.expectEqualStrings("Unchanged", long_link[0].target);

    const cell_spans = [_]model.Span{
        .{ .kind = .link, .text = "cellLink", .target = "Cell" },
        .{ .text = "cellPlain" },
        .{ .text = "override", .background = "#000080" },
        .{ .text = "explicit", .foreground = "#123456" },
    };
    const cells = [_]types.Cell{.{ .spans = &cell_spans, .background = "#fffdd0" }};
    const rows = [_]types.Row{.{ .cells = &cells }};
    styled.clearRetainingCapacity();
    try tableText(&styled.writer, .{ .rows = &rows }, true, null);
    for ([_][]const u8{ "cellLink", "cellPlain" }) |word|
        try std.testing.expectEqual([3]u8{ 0, 0, 0 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), word).?).foreground.?);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "override").?).foreground.?);
    try std.testing.expectEqual([3]u8{ 18, 52, 86 }, TypedColorOutputTest.at(styled.written(), std.mem.indexOf(u8, styled.written(), "explicit").?).foreground.?);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[4m") != null);
}

test "folded reader retains addressable empty parent headings around pronoun tables" {
    // Port:Binaman has literal empty Personal/Demonstratives parents before
    // their pronoun tables. Empty implicit labels are a separate negative control.
    const personal = [_]model.Span{.{ .kind = .link, .text = "ic", .target = "ic" }};
    const demonstrative = [_]model.Span{.{ .kind = .link, .text = "se", .target = "se" }};
    const first_table = [_]model.Block{.{ .kind = .table, .table = .{
        .rows = &.{.{ .cells = &.{.{ .spans = &personal }} }},
    } }};
    const second_table = [_]model.Block{.{ .kind = .table, .table = .{
        .rows = &.{.{ .cells = &.{.{ .spans = &demonstrative }} }},
    } }};
    const sections = [_]model.Section{
        .{ .level = 2, .title = "Unclassified" },
        .{ .level = 1, .title = "Personal", .anchor = "Personal" },
        .{ .level = 2, .title = "1st", .anchor = "1st", .blocks = &first_table },
        .{ .level = 1, .title = "Demonstratives", .anchor = "Demonstratives" },
        .{ .level = 2, .title = "That, those, the", .anchor = "That,_those,_the", .anchor_fallback = "That.2C_those.2C_the", .blocks = &second_table },
        .{ .level = 2, .title = "Legacy empty placeholder" },
    };
    const a = std.testing.allocator;
    const codec = @import("blob_encoder").presentation_codec;
    const bytes = try codec.encodeAlloc(a, .{ .entry = .{
        .title = "pronoun groups",
        .kind = .language,
        .language = "Unclassified",
        .sections = &sections,
    } });
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), bytes, "pronoun groups", .language, .{ .code = "", .heading = "Unclassified" });
    try std.testing.expectEqualStrings("Personal", decoded.entry.sections[1].anchor);
    try std.testing.expectEqualStrings("Demonstratives", decoded.entry.sections[3].anchor);
    var indices: std.ArrayList(usize) = .empty;
    defer indices.deinit(a);
    for (decoded.entry.sections, 0..) |section, index| if (foldedSectionVisible(section)) try indices.append(a, index);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3, 4 }, indices.items);
    for ([_]bool{ false, true }) |details| for ([_]usize{ 1, 3 }) |selected| {
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        const offset = try entryTextFolded(&text, decoded.entry, false, .{ .details = details, .collapse_other = true }, &.{}, selected);
        const rendered = text.written();
        try std.testing.expect(std.mem.startsWith(u8, rendered[offset..], if (selected == 1) "> Personal\n" else "> Demonstratives\n"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "Personal"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "Demonstratives"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "Unclassified"));
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Legacy empty placeholder") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Personal").? < std.mem.indexOf(u8, rendered, "1st").?);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "1st").? < std.mem.indexOf(u8, rendered, "Demonstratives").?);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Demonstratives").? < std.mem.indexOf(u8, rendered, "That, those, the").?);
        try std.testing.expectEqual(details, std.mem.indexOf(u8, rendered, "│ ic") != null);
        try std.testing.expectEqual(details, std.mem.indexOf(u8, rendered, "│ se") != null);
    };
}

test "nested tables remain inside four parent cells and traverse abbreviation metadata" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const child: T.Table = .{ .rows = &.{.{ .cells = &.{
        .{ .spans = &.{}, .header = true },
        .{ .spans = &.{.{ .kind = .link, .text = "child", .target = "destination", .explanation = "nested explanation" }} },
    } }} };
    const table: T.Table = .{ .rows = &.{.{ .cells = &.{
        .{ .spans = &.{}, .nested_table = child },
        .{ .spans = &.{}, .nested_table = child },
        .{ .spans = &.{}, .nested_table = child },
        .{ .spans = &.{}, .nested_table = child },
    } }} };
    const entry: model.Entry = .{ .title = "nested", .kind = .language, .sections = &.{.{ .level = 1, .title = "body", .blocks = &.{.{ .kind = .table, .table = table }} }} };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try tableText(&out.writer, table, false, null);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, out.written(), "child"));
    // Each child frame is enclosed by its parent cell, rather than emitted after
    // a flattened/root-unwrapped grid. Empty child header is still a real cell.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "│   │") != null);
    try std.testing.expectEqual(@as(usize, 4), table.rows[0].cells.len);
    try std.testing.expectEqual(@as(usize, 2), table.rows[0].cells[0].nested_table.?.rows[0].cells.len);
    var narrow: std.Io.Writer.Allocating = .init(a);
    defer narrow.deinit();
    var metadata: std.ArrayList(terminal.PoemLine) = .empty;
    defer metadata.deinit(a);
    var projection: PoemProjection = .{ .frame = &narrow, .allocator = a, .lines = &metadata, .table_columns = 36 };
    try tableText(&narrow.writer, table, false, &projection);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, narrow.written(), "child"));
    var lines = std.mem.splitScalar(u8, narrow.written(), '\n');
    while (lines.next()) |line| try std.testing.expect(terminal.cellWidth(line) <= 36);
    var abbreviations = try Abbreviations.init(a, entry);
    defer abbreviations.deinit();
    var details: std.Io.Writer.Allocating = .init(a);
    defer details.deinit();
    try abbreviations.write(&details.writer);
    try std.testing.expect(std.mem.indexOf(u8, details.written(), "nested explanation") != null);
}

test "authored terminal geometry has explicit border padding and width projection" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    var table: T.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "x" }} }} }} };
    var baseline: std.Io.Writer.Allocating = .init(a);
    defer baseline.deinit();
    try tableText(&baseline.writer, table, false, null);
    try std.testing.expectEqualStrings("  │ x   │\n\n", baseline.written());
    table.geometry = .{ .border = 0, .cell_padding = 0, .cell_spacing = 0, .width = .{ .unit = .px, .value = 80 } };
    var projected: std.Io.Writer.Allocating = .init(a);
    defer projected.deinit();
    try tableText(&projected.writer, table, false, null);
    try std.testing.expect(std.mem.indexOf(u8, projected.written(), "│") == null);
    try std.testing.expectEqual(@as(usize, 10), terminal.cellWidth(std.mem.sliceTo(projected.written(), '\n')));
}

test "nested percent width uses expanded parent content budget without outer overflow" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const child: T.Table = .{
        .geometry = .{ .width = .{ .unit = .percent, .value = 100 } },
        .rows = &.{.{ .cells = &.{
            .{ .spans = &.{.{ .text = "x" }} },
            .{ .spans = &.{.{ .text = "y" }} },
        } }},
    };
    const parent: T.Table = .{
        .geometry = .{ .border = 0, .cell_padding = 0, .width = .{ .unit = .px, .value = 400 } },
        .rows = &.{.{ .cells = &.{.{ .spans = &.{}, .nested_table = child }} }},
    };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try tableText(&out.writer, parent, false, null);
    const first_line = std.mem.sliceTo(out.written(), '\n');
    // The child's closing rule reaches the parent content edge. Trailing parent
    // fill cannot make a natural-width child satisfy this assertion.
    try std.testing.expectEqual(@as(usize, 50), terminal.cellWidth(std.mem.trimEnd(u8, first_line, " ")));
    try std.testing.expect(std.mem.endsWith(u8, first_line, "│"));
}

test "table header emphasis survives span resets trails newlines and painted wrapping" {
    const T = @import("blob_encoder").presentation_types;
    const Observe = struct {
        fn boldAt(text: []const u8, limit: usize) bool {
            var bold = false;
            var pos: usize = 0;
            while (pos < limit) {
                if (terminal.sgrLength(text[pos..])) |n| {
                    const atom = text[pos .. pos + n];
                    if (std.mem.eql(u8, atom, "\x1b[0m") or std.mem.eql(u8, atom, "\x1b[m") or std.mem.eql(u8, atom, "\x1b[22m")) bold = false;
                    if (std.mem.eql(u8, atom, "\x1b[1m")) bold = true;
                    pos += n;
                } else pos += 1;
            }
            return bold;
        }
        fn visibleState(text: []const u8) !void {
            var pos: usize = 0;
            var header_glyphs: usize = 0;
            var ordinary_glyphs: usize = 0;
            while (pos < text.len) {
                if (terminal.sgrLength(text[pos..])) |n| {
                    pos += n;
                    continue;
                }
                const n = try std.unicode.utf8ByteSequenceLength(text[pos]);
                const cp = try std.unicode.utf8Decode(text[pos..][0..n]);
                if ((cp >= 'A' and cp <= 'Z') or (cp >= 0x0600 and cp <= 0x06ff)) {
                    try std.testing.expect(boldAt(text, pos));
                    header_glyphs += 1;
                } else if (cp >= 'a' and cp <= 'z') {
                    try std.testing.expect(!boldAt(text, pos));
                    ordinary_glyphs += 1;
                }
                pos += n;
            }
            try std.testing.expect(header_glyphs > 20 and ordinary_glyphs == 5);
        }
    };
    const a = std.testing.allocator;
    // Exact captured header segmentation: default-false suffix and linked labels.
    const root_spans = [_]model.Span{ .{ .text = "الجذر" }, .{ .text = ": س ف ر" } };
    const linked_spans = [_]model.Span{
        .{ .text = "أسماء " },
        .{ .kind = .link, .text = "فاعل", .target = "فاعل", .trail = "TRAIL\nNEXT", .foreground = "#123456" },
        .{ .text = " " },
        .{ .kind = .link, .text = "ومفعول", .target = "مفعول", .background = "#abcdef" },
        .{ .text = "ABCDEFGHIJKLMNO" },
    };
    const table: T.Table = .{ .rows = &.{
        .{ .cells = &.{.{ .header = true, .spans = &root_spans }} },
        .{ .cells = &.{.{ .header = true, .spans = &linked_spans, .background = "#010924" }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "plain" }} }} },
    } };
    for ([_]?usize{ null, 16 }) |columns| {
        var styled: std.Io.Writer.Allocating = .init(a);
        defer styled.deinit();
        try tableTextWidth(&styled.writer, table, true, null, columns);
        try Observe.visibleState(styled.written());
        const trail = std.mem.indexOfScalar(u8, styled.written(), 'T').?;
        try std.testing.expectEqual([3]u8{ 18, 52, 86 }, TypedColorOutputTest.at(styled.written(), trail).foreground.?);
        const painted = std.mem.indexOf(u8, styled.written(), "و").?;
        try std.testing.expectEqual([3]u8{ 171, 205, 239 }, TypedColorOutputTest.at(styled.written(), painted).background.?);
        var plain: std.Io.Writer.Allocating = .init(a);
        defer plain.deinit();
        try tableTextWidth(&plain.writer, table, false, null, columns);
        const stripped = try NarrowTableTest.plain(a, styled.written());
        defer a.free(stripped);
        try std.testing.expectEqualStrings(plain.written(), stripped);
    }
    try std.testing.expect(!root_spans[1].bold and !linked_spans[1].bold);
    try std.testing.expectEqualStrings("فاعل", linked_spans[1].target);
    try std.testing.expectEqualStrings("TRAIL\nNEXT", linked_spans[1].trail);
}

const OrderedCellOutputTest = struct {
    fn boldAt(text: []const u8, limit: usize) bool {
        var bold = false;
        var pos: usize = 0;
        while (pos < limit) {
            if (terminal.sgrLength(text[pos..])) |n| {
                const atom = text[pos .. pos + n];
                if (std.mem.eql(u8, atom, "\x1b[0m") or std.mem.eql(u8, atom, "\x1b[m") or std.mem.eql(u8, atom, "\x1b[22m")) bold = false;
                if (std.mem.eql(u8, atom, "\x1b[1m")) bold = true;
                pos += n;
            } else pos += 1;
        }
        return bold;
    }
};

test "ordered cell blocks retain heading identity order styles and metadata through codec" {
    const a = std.testing.allocator;
    const E = @import("blob_encoder");
    const T = E.presentation_types;
    const owner = "wikidict-media wikidict-media-file-c38963686f20f09f948a2e6f6767";
    const child: T.Table = .{ .rows = &.{.{ .cells = &.{.{ .blocks = &.{
        .{ .kind = .heading, .level = 4, .anchor = "child", .anchor_fallback = "child_legacy", .spans = &.{.{ .kind = .link, .text = "CHILD", .target = "deep" }} },
    } }} }} };
    const body = [_]T.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "BEFORE", .target = "before" }} },
        .{ .kind = .heading, .level = 3, .anchor = "cell_heading", .anchor_fallback = "cell.20heading", .spans = &.{.{ .kind = .link, .text = "HEADING", .target = "middle", .explanation = "heading expansion" }} },
        .{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &.{.{ .text = "LIST", .explanation = "list expansion" }}, .feature = .{ .kind = "native-test-language", .language = "ang" } },
        .{ .kind = .rule },
        .{ .kind = .table, .table = child },
        .{ .kind = .paragraph, .spans = &.{ .{ .text = "AFTER " }, .{ .kind = .link, .text = "owned caption", .target = "caption-target", .classes = owner } } },
    };
    const table: T.Table = .{ .rows = &.{.{ .cells = &.{
        .{ .blocks = &body, .header = true, .background = "#ffffe0" },
        .{ .spans = &.{.{ .text = "control" }} },
    } }} };
    const entry: model.Entry = .{
        .title = "ordered",
        .kind = .language,
        .language = "Unclassified",
        .sections = &.{.{ .level = 2, .title = "Outer", .anchor = "Outer", .blocks = &.{.{ .kind = .table, .table = table }} }},
        .media = &.{.{ .file = "Écho 🔊.ogg", .kind = .audio, .caption = "owned caption" }},
    };
    const bytes = try E.presentation_codec.encodeAlloc(a, .{ .entry = entry });
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const stored = try E.presentation_codec.decodeAlloc(arena.allocator(), bytes, "ordered", .language, .{ .code = "", .heading = "Unclassified" });
    const restored = stored.entry.sections[0].blocks[0].table.?;
    const ordered = restored.rows[0].cells[0].blocks.?;
    try std.testing.expectEqual(@as(usize, 1), stored.entry.sections.len);
    try std.testing.expectEqual(@as(u8, 3), ordered[1].level);
    try std.testing.expectEqualStrings("cell_heading", ordered[1].anchor);
    try std.testing.expectEqualStrings("cell.20heading", ordered[1].anchor_fallback);
    try std.testing.expectEqual(@as(u8, 4), ordered[4].table.?.rows[0].cells[0].blocks.?[0].level);
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    try tableText(&plain.writer, restored, false, null);
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try tableText(&styled.writer, restored, true, null);
    const stripped = try NarrowTableTest.plain(a, styled.written());
    defer a.free(stripped);
    try std.testing.expectEqualStrings(plain.written(), stripped);
    var previous: usize = 0;
    for ([_][]const u8{ "BEFORE", "HEADING", "LIST", "CHILD", "AFTER", "owned caption" }) |label| {
        const at = std.mem.indexOf(u8, plain.written(), label).?;
        try std.testing.expect(at >= previous);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), label));
        previous = at + label.len;
        const styled_at = std.mem.indexOf(u8, styled.written(), label).?;
        try std.testing.expect(OrderedCellOutputTest.boldAt(styled.written(), styled_at));
        try std.testing.expectEqual([3]u8{ 0, 0, 0 }, TypedColorOutputTest.at(styled.written(), styled_at).foreground.?);
    }
    try std.testing.expect(OrderedCellOutputTest.boldAt(styled.written(), std.mem.indexOf(u8, styled.written(), "[ang]").?));
    try std.testing.expect(OrderedCellOutputTest.boldAt(styled.written(), std.mem.indexOf(u8, styled.written(), "•").?));
    try std.testing.expect(OrderedCellOutputTest.boldAt(styled.written(), std.mem.indexOf(u8, styled.written(), "────────────────────────").?));
    try std.testing.expect(!OrderedCellOutputTest.boldAt(styled.written(), std.mem.indexOf(u8, styled.written(), "control").?));
    const Links = struct {
        targets: [4][]const u8 = undefined,
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.kind == .link or span.kind == .external_link) {
                if (self.count >= self.targets.len) return error.TooManyLinks;
                self.targets[self.count] = span.target;
                self.count += 1;
            };
            return false;
        }
    };
    var links: Links = .{};
    _ = try visitEntrySpanLists(stored.entry, &links);
    try std.testing.expectEqual(@as(usize, 4), links.count);
    for ([_][]const u8{ "before", "middle", "deep", "caption-target" }, links.targets) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    var abbreviations = try Abbreviations.init(a, stored.entry);
    defer abbreviations.deinit();
    try std.testing.expectEqual(@as(usize, 2), abbreviations.items.items.len);
    try std.testing.expectEqualStrings("HEADING", abbreviations.items.items[0].label);
    try std.testing.expectEqualStrings("LIST", abbreviations.items.items[1].label);
    var captions = try VisibleMediaCaptions.init(arena.allocator(), stored.entry.media, true);
    try captions.observeBlocks(stored.entry.sections[0].blocks);
    try std.testing.expect(captions.seen[0]);
    var folded: std.Io.Writer.Allocating = .init(a);
    defer folded.deinit();
    _ = try entryTextFolded(&folded, stored.entry, false, .{ .details = true }, &.{}, 0);
    try std.testing.expect(std.mem.indexOf(u8, folded.written(), "> Outer\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded.written(), "> HEADING") == null);
}

test "ordered cell tables retain owning width and explicit empty authority" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const child: T.Table = .{ .geometry = .{ .width = .{ .unit = .percent, .value = 100 } }, .rows = &.{.{ .cells = &.{
        .{ .spans = &.{.{ .text = "x" }} }, .{ .spans = &.{.{ .text = "y" }} },
    } }} };
    const parent: T.Table = .{
        .geometry = .{ .border = 0, .cell_padding = 0, .width = .{ .unit = .px, .value = 400 } },
        .rows = &.{.{ .cells = &.{.{ .blocks = &.{
            .{ .kind = .heading, .level = 3, .anchor = "top", .spans = &.{.{ .text = "TOP" }} },
            .{ .kind = .table, .table = child },
            .{ .kind = .paragraph, .spans = &.{.{ .text = "TAIL" }} },
        } }} }},
    };
    for ([_]?usize{ null, 36, 76, 116 }) |columns| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try tableTextWidth(&out.writer, parent, false, null, columns);
        const top = std.mem.indexOf(u8, out.written(), "TOP").?;
        const child_at = std.mem.indexOfScalar(u8, out.written(), 'x').?;
        const tail = std.mem.indexOf(u8, out.written(), "TAIL").?;
        try std.testing.expect(top < child_at and child_at < tail);
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        while (lines.next()) |line| {
            try std.testing.expect(terminal.cellWidth(line) <= (columns orelse 50));
            if (std.mem.indexOfScalar(u8, line, 'x') != null) {
                try std.testing.expectEqual(@min(columns orelse 50, 50), terminal.cellWidth(std.mem.trimEnd(u8, line, " ")));
                try std.testing.expect(std.mem.endsWith(u8, line, "│"));
            }
        }
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try tableCellText(&out.writer, .{ .blocks = &.{}, .header = true, .background = "#123456" }, false, 20, 1, null);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try tableCellText(&out.writer, .{ .spans = &.{.{ .text = "legacy" }} }, false, 20, 1, null);
    try std.testing.expectEqualStrings("legacy", out.written());
    try std.testing.expectError(error.InvalidPresentation, tableCellText(&out.writer, .{ .blocks = &.{}, .spans = &.{.{ .text = "mixed" }} }, false, 20, 1, null));
}

test "native ordered cell walks keep the enclosing table depth limit" {
    const T = @import("blob_encoder").presentation_types;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var table: T.Table = .{ .rows = &.{} };
    for (0..T.max_table_depth) |_| {
        const blocks = try a.alloc(T.Block, 1);
        blocks[0] = .{ .kind = .table, .table = table };
        const cells = try a.alloc(T.Cell, 1);
        cells[0] = .{ .blocks = blocks };
        const rows = try a.alloc(T.Row, 1);
        rows[0] = .{ .cells = cells };
        table = .{ .rows = rows };
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expectError(error.InvalidPresentation, tableText(&out.writer, table, false, null));
    const Visitor = struct {
        fn spans(_: *@This(), _: []const model.Span) error{}!bool {
            return false;
        }
    };
    var visitor: Visitor = .{};
    try std.testing.expectError(error.InvalidPresentation, visitTableSpanLists(table, &visitor));
    var captions = try VisibleMediaCaptions.init(a, &.{.{ .file = "depth-control.ogg", .kind = .audio, .caption = "" }}, true);
    try std.testing.expectError(error.InvalidPresentation, captions.observeBlocks(&.{.{ .kind = .table, .table = table }}));
}

test "detail continuation lines retain quotation rails and terminate once" {
    const example = [_]model.Span{
        .{ .text = "ORIGINAL", .italic = true },
        .{ .kind = .line_break },
        .{ .text = "TRANSLATION", .bold = true },
        .{ .kind = .line_break },
        .{ .kind = .line_break },
    };
    const quotation = [_]model.Span{.{ .text = "QUOTE_ONE\nQUOTE_TWO\n", .italic = true }};
    const blocks = [_]model.Block{
        .{ .kind = .example, .depth = 2, .spans = &example },
        .{ .kind = .quotation, .depth = 1, .spans = &quotation },
    };
    const expected = "    │ ORIGINAL\n    │ TRANSLATION\n  │ QUOTE_ONE\n  │ QUOTE_TWO\n\n";
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try blocksText(&plain.writer, &blocks, false);
    try std.testing.expectEqualStrings(expected, plain.written());
    var ansi: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ansi.deinit();
    try blocksText(&ansi.writer, &blocks, true);
    const visible = try NarrowTableTest.plain(std.testing.allocator, ansi.written());
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings(expected, visible);
    try std.testing.expect(std.mem.indexOf(u8, ansi.written(), "ORIGINAL\x1b[0m\n    │ \x1b[1mTRANSLATION\x1b[0m\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, ansi.written(), "QUOTE_TWO\x1b[0m\n\n"));
}

test "only empty leaf reference placeholders with actual references are omitted" {
    const sections = [_]model.Section{
        .{ .level = 3, .title = "References" },
        .{ .level = 3, .title = "Further reading" },
    };
    const refs = [_]model.Reference{.{ .number = 1, .group_number = 1, .spans = &.{.{ .text = "REFERENCE_BODY" }} }};
    var entry: model.Entry = .{ .title = "test", .kind = .language, .language = "English", .sections = &sections, .references = &refs };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |organized| {
        entry.organization = if (organized) .{ .lexemes = &.{.{ .kind = "Noun", .section = 1 }}, .other_sections = &.{0} } else .{};
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, false, true);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\nReferences\n"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "REFERENCE_BODY"));
    }
    entry.organization = .{};
    entry.sections = &.{ .{ .level = 3, .title = "References" }, .{ .level = 4, .title = "Child" }, .{ .level = 3, .title = "Other empty heading" } };
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, true);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "\nReferences\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Other empty heading") != null);
    entry.sections = &sections;
    entry.references = &.{};
    out.clearRetainingCapacity();
    try entryTextWithDetails(&out.writer, entry, false, true);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\nReferences\n"));
}

test "detail blank rows stay unprefixed and poem blocks retain their layout" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const prose = [_]model.Span{.{ .text = "ORIGINAL\n\nTRANSLATION\n" }};
    const verse = [_]model.Span{
        .{ .text = "VERSE_A", .classes = "wikidict-poem wikidict-poem-indent-2" },
        .{ .kind = .line_break, .classes = "wikidict-poem wikidict-poem-indent-2" },
        .{ .kind = .line_break, .classes = "wikidict-poem" },
        .{ .text = "VERSE_B", .classes = "wikidict-poem wikidict-poem-indent-2" },
        .{ .kind = .line_break, .classes = "wikidict-poem wikidict-poem-indent-2" },
    };
    for ([_]model.Block{ .{ .kind = .example }, .{ .kind = .quotation } }) |sample| {
        const kind = sample.kind;
        out.clearRetainingCapacity();
        try blocksText(&out.writer, &.{.{ .kind = kind, .depth = 1, .spans = &prose }}, false);
        const expected = if (kind == .quotation) "  │ ORIGINAL\n\n  │ TRANSLATION\n\n" else "  │ ORIGINAL\n\n  │ TRANSLATION\n";
        try std.testing.expectEqualStrings(expected, out.written());
        out.clearRetainingCapacity();
        try blocksText(&out.writer, &.{.{ .kind = kind, .depth = 1, .spans = &verse }}, false);
        const expected_verse = if (kind == .quotation) "  │   VERSE_A\n\n  VERSE_B\n\n\n" else "  │   VERSE_A\n\n  VERSE_B\n\n";
        try std.testing.expectEqualStrings(expected_verse, out.written());
    }
}

test "reference fragments retain rich footer content without a synthesized label" {
    const fragments = [_]model.Span{.{ .kind = .link, .text = "ORPHAN", .target = "Destination", .bold = true }};
    const refs = [_]model.Reference{
        .{ .kind = .fragment, .number = 8, .group_number = null, .group = "notes", .spans = &fragments },
        .{ .number = 2, .group_number = 1, .group = "notes", .spans = &.{.{ .text = "NUMBERED" }} },
    };
    const entry: model.Entry = .{ .title = "entry", .kind = .supplemental, .references = &refs };
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    var ansi: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ansi.deinit();
    try entryText(&plain.writer, entry, false);
    try entryText(&ansi.writer, entry, true);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "\nReferences\nORPHAN\n[notes 1] NUMBERED\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "[notes 8]") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "null") == null);
    const visible = try NarrowTableTest.plain(std.testing.allocator, ansi.written());
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    try std.testing.expect(std.mem.indexOf(u8, ansi.written(), "\x1b[1m\x1b[36mORPHAN\x1b[0m") != null);
    try std.testing.expectEqualStrings("Destination", entry.references[0].spans[0].target);
    try std.testing.expectEqual(@as(usize, 8), entry.references[0].number);
}


test "numeric reduced text preserves legacy dim cue plain bytes and terminal escaping" {
    const cases = [_]struct { scale: ?f32, legacy: bool = false, dim: bool = false }{
        .{ .scale = null },
        .{ .scale = 1.0 / 1.2, .dim = true },
        .{ .scale = 0.01, .dim = true },
        .{ .scale = 1 },
        .{ .scale = 1.2 },
        .{ .scale = 0 },
        .{ .scale = null, .legacy = true, .dim = true },
        .{ .scale = 1.2, .legacy = true, .dim = true },
    };
    const text = "A\x1b[31mB C";
    const baseline = [_]model.Span{.{ .text = text }};
    var plain_reference: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain_reference.deinit();
    try spansText(&plain_reference.writer, &baseline, false);
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    var colored: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer colored.deinit();
    for (cases) |case| {
        const spans = [_]model.Span{.{ .text = text, .font_scale = case.scale, .small = case.legacy }};
        plain.clearRetainingCapacity();
        colored.clearRetainingCapacity();
        try spansText(&plain.writer, &spans, false);
        try spansText(&colored.writer, &spans, true);
        try std.testing.expectEqualStrings(plain_reference.written(), plain.written());
        try std.testing.expectEqual(case.dim, std.mem.indexOf(u8, colored.written(), "\x1b[2m") != null);
        try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[31m") == null);
        try std.testing.expect(std.mem.indexOf(u8, colored.written(), plain_reference.written()) != null);
        try std.testing.expectEqualStrings(text, spans[0].text);
        try std.testing.expectEqual(case.scale, spans[0].font_scale);
    }
}


test "reference blocks preserve HR table order rich visitors and note identity" {
    const T = @import("blob_encoder").presentation_types;
    const a = std.testing.allocator;
    const headers = [_][]const u8{ "Latinski", "Talijanski", "Njemački", "Hrvatski", "Madžarski" };
    const values = [_][]const u8{ "Locuſta", "Locusta", "Heüſchreück", "Szkakavicza", "Saaská" };
    var header_cells: [5]T.Cell = undefined;
    var body_cells: [5]T.Cell = undefined;
    var header_spans: [5][1]model.Span = undefined;
    var body_spans: [5][1]model.Span = undefined;
    for (headers, values, 0..) |header, value, i| {
        header_spans[i] = .{.{ .text = header }};
        body_spans[i] = .{.{ .kind = .link, .text = value, .target = value, .font_scale = 0.8, .font_scale_basis = .normal_body, .explanation = "HR lexical form" }};
        header_cells[i] = .{ .header = true, .spans = &header_spans[i] };
        body_cells[i] = .{ .spans = &body_spans[i] };
    }
    const body = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .text = "CITATION_PROSE" }} },
        .{ .kind = .table, .table = .{ .rows = &.{ .{ .cells = &header_cells }, .{ .cells = &body_cells } } } },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "owned caption", .classes = "wikidict-media wikidict-media-file-736f756e642e6f6767" }} },
    };
    const refs = [_]model.Reference{
        .{ .number = 91, .group_number = 2, .group = "notes", .blocks = &body },
        .{ .kind = .fragment, .number = 92, .group_number = null, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "FOOTER_FRAGMENT" }} }} },
    };
    const entry: model.Entry = .{ .title = "HR", .kind = .citations, .references = &refs, .media = &.{.{ .file = "sound.ogg", .kind = .audio, .caption = "owned caption" }} };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try entryText(&out.writer, entry, false);
    const text = out.written();
    const prose = std.mem.indexOf(u8, text, "[notes 2] CITATION_PROSE").?;
    for (headers, values) |header, value| {
        try std.testing.expect(std.mem.indexOf(u8, text, header).? > prose);
        try std.testing.expect(std.mem.indexOf(u8, text, value).? > std.mem.indexOf(u8, text, header).?);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "owned caption"));
    try std.testing.expect(std.mem.indexOf(u8, text, "[92]") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "FOOTER_FRAGMENT") != null);
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try entryText(&styled.writer, entry, true);
    const plain = try NarrowTableTest.plain(a, styled.written());
    defer a.free(plain);
    try std.testing.expectEqualStrings(text, plain);
    for (headers) |header| try std.testing.expect(OrderedCellOutputTest.boldAt(styled.written(), std.mem.indexOf(u8, styled.written(), header).?));
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[2m") != null);
    const Links = struct {
        count: usize = 0,
        fn spans(self: *@This(), span_items: []const model.Span) !bool {
            for (span_items) |span| if (span.kind == .link) {
                try std.testing.expectEqualStrings(span.text, span.target);
                try std.testing.expectEqual(@as(?f32, 0.8), span.font_scale);
                try std.testing.expectEqual(@import("blob_encoder").presentation_types.FontScaleBasis.normal_body, span.font_scale_basis);
                self.count += 1;
            };
            return false;
        }
    };
    var links: Links = .{};
    _ = try visitEntrySpanLists(entry, &links);
    try std.testing.expectEqual(@as(usize, 5), links.count);
    var abbreviations = try Abbreviations.init(a, entry);
    defer abbreviations.deinit();
    try std.testing.expectEqual(@as(usize, 5), abbreviations.items.items.len);
    try std.testing.expectEqual(@as(usize, 91), entry.references[0].number);
}

test "reference block empty authority legacy null and mixed payload rejection" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const entry: model.Entry = .{ .title = "control", .kind = .citations, .references = &.{
        .{ .number = 1, .group_number = 1, .spans = &.{.{ .text = "LEGACY" }} },
        .{ .number = 2, .group_number = 2, .blocks = &.{} },
        .{ .kind = .fragment, .number = 3, .group_number = null, .blocks = &.{} },
    } };
    try entryText(&out.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\nReferences\n[1] LEGACY\n[2] \n\n") != null);
    var invalid = entry;
    invalid.references = &.{.{ .number = 1, .group_number = 1, .blocks = &.{}, .spans = &.{.{ .text = "MIXED" }} }};
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidPresentation, entryText(&out.writer, invalid, false));
    const Visitor = struct {
        fn spans(_: *@This(), _: []const model.Span) error{}!bool { return false; }
    };
    var visitor: Visitor = .{};
    try std.testing.expectError(error.InvalidPresentation, visitEntrySpanLists(invalid, &visitor));
}


test "reference blocks pass poem metadata to the owning frame projection" {
    const a = std.testing.allocator;
    const entry: model.Entry = .{ .title = "poem", .kind = .citations, .references = &.{.{
        .kind = .fragment, .number = 1, .group_number = null,
        .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "VERSE", .classes = "wikidict-poem wikidict-poem-indent-2" }} }},
    }} };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty;
    defer lines.deinit(a);
    var projection: PoemProjection = .{ .frame = &out, .allocator = a, .lines = &lines };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var captions = try VisibleMediaCaptions.init(arena.allocator(), entry.media, true);
    try entryMetadataProjected(&out.writer, entry, false, &projection, &captions);
    try std.testing.expectEqual(@as(usize, 1), lines.items.len);
    try std.testing.expectEqual(@as(usize, 2), lines.items[0].left);
    try std.testing.expect(std.mem.startsWith(u8, out.written()[lines.items[0].offset..], "VERSE"));
}


test "table first reference note labels leave every grid row aligned" {
    const a = std.testing.allocator;
    const body = [_]model.Block{.{ .kind = .table, .table = .{ .rows = &.{
        .{ .cells = &.{.{ .header = true, .spans = &.{.{ .text = "HEADER" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "value" }} }} },
    } } }};
    const entry: model.Entry = .{ .title = "grid", .kind = .citations, .references = &.{.{ .number = 77, .group_number = 3, .group = "notes", .blocks = &body }} };
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var ansi: std.Io.Writer.Allocating = .init(a);
    defer ansi.deinit();
    try entryText(&plain.writer, entry, false);
    try entryText(&ansi.writer, entry, true);
    const visible = try NarrowTableTest.plain(a, ansi.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    const label = std.mem.indexOf(u8, visible, "[notes 3] \n").?;
    const grid = visible[label + "[notes 3] \n".len..];
    var lines = std.mem.splitScalar(u8, grid, '\n');
    const first = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first, "  │"));
    const width = terminal.cellWidth(first);
    var rows: usize = 1;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        try std.testing.expectEqual(width, terminal.cellWidth(line));
        try std.testing.expect(std.mem.startsWith(u8, line, "  │"));
        rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), rows);
}


test "typed table surface reaches reference cells without changing terminal geometry" {
    const a = std.testing.allocator;
    const spans = [_]model.Span{.{ .kind = .link, .text = "SURFACE", .target = "Destination" }};
    const table: model.Table = .{ .style = .{ .background = "#010924" }, .rows = &.{.{ .cells = &.{
        .{ .spans = &spans },
        .{ .background = "#ffffe0", .header = true, .spans = &.{.{ .text = "OVERRIDE" }} },
    } }} };
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try tableText(&plain.writer, table, false, null);
    try tableText(&styled.writer, table, true, null);
    const visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    const link = std.mem.indexOf(u8, styled.written(), "SURFACE").?;
    try std.testing.expectEqual([3]u8{ 1, 9, 36 }, TypedColorOutputTest.at(styled.written(), link).background.?);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, TypedColorOutputTest.at(styled.written(), link).foreground.?);
    const cell = std.mem.indexOf(u8, styled.written(), "OVERRIDE").?;
    try std.testing.expectEqual([3]u8{ 255, 255, 224 }, TypedColorOutputTest.at(styled.written(), cell).background.?);
    try std.testing.expect(OrderedCellOutputTest.boldAt(styled.written(), cell));
    var legacy = table;
    legacy.style = null;
    var unpainted: std.Io.Writer.Allocating = .init(a);
    defer unpainted.deinit();
    try tableText(&unpainted.writer, legacy, false, null);
    try std.testing.expectEqualStrings(unpainted.written(), plain.written());
    try std.testing.expectEqualStrings("Destination", spans[0].target);
}

test "typed graphical lengths remain data rather than terminal column guesses" {
    const a = std.testing.allocator;
    var table: model.Table = .{ .rows = &.{.{ .cells = &.{.{
        .spans = &.{.{ .text = "DATA" }},
        .style = .{ .text_align = .center, .padding = .{
            .top = .{ .unit = .em, .value = 0 }, .right = .{ .unit = .px, .value = 10 },
            .bottom = .{ .unit = .em, .value = 1.5 }, .left = .{ .unit = .px, .value = 0 },
        } },
    }} }} };
    table.style = .{ .collapse = .collapse, .border = .{ .solid = .{ .width = .{ .unit = .em, .value = 0 }, .color = "#123456" } }, .margins = .{
        .top = .{ .unit = .px, .value = 0 }, .right = .{ .unit = .em, .value = 1 },
        .bottom = .{ .unit = .px, .value = 10 }, .left = .{ .unit = .em, .value = 0 },
    } };
    var projected: std.Io.Writer.Allocating = .init(a);
    defer projected.deinit();
    try tableText(&projected.writer, table, false, null);
    var legacy = table;
    legacy.style = null;
    legacy.rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "DATA" }} }} }};
    var expected: std.Io.Writer.Allocating = .init(a);
    defer expected.deinit();
    try tableText(&expected.writer, legacy, false, null);
    try std.testing.expectEqualStrings(expected.written(), projected.written());
    var encoded: std.Io.Writer.Allocating = .init(a);
    defer encoded.deinit();
    try std.json.Stringify.value(table, .{}, &encoded.writer);
    for ([_][]const u8{ "\"margins\"", "\"padding\"", "\"text_align\":\"center\"", "\"unit\":\"em\"", "\"value\":0", "#123456" }) |field|
        try std.testing.expect(std.mem.indexOf(u8, encoded.written(), field) != null);
}


test "typed cell alignment uses visible terminal width including Unicode and ANSI" {
    terminal.initLocale();
    const line: terminal.RenderRow = .{ .bytes = "\x1b[1m猫\x1b[0m", .carry = .{} };
    const right: @import("blob_encoder").presentation_types.Cell = .{ .style = .{ .text_align = .right } };
    const center: @import("blob_encoder").presentation_types.Cell = .{ .style = .{ .text_align = .center } };
    try std.testing.expectEqual(@as(usize, 4), cellLineLeading(right, line, 6));
    try std.testing.expectEqual(@as(usize, 2), cellLineLeading(center, line, 6));
    try std.testing.expectEqual(@as(usize, 0), cellLineLeading(.{}, line, 6));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try tableWrappedAlignedLine(&out.writer, line, 6, true, null, 1, cellLineLeading(right, line, 6));
    const plain = try NarrowTableTest.plain(std.testing.allocator, out.written());
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("     猫 ", plain);
}


test "inline images keep occurrence order and heading text authority separate" {
    const a = std.testing.allocator;
    const spans = [_]model.Span{
        .{ .text = "Heading " },
        .{ .kind = .link, .target = "File:Vraagteken-2.svg", .font_scale = 0, .image = .{ .file = "Vraagteken-2.svg", .width_px = 15 } },
        .{ .text = " AFTER " },
        .{ .kind = .external_link, .target = "https://example.test/image", .image = .{ .file = "X mark.svg", .width_px = 15, .alt = "איקס", .tooltip = "TOOLTIP_ONLY" } },
        .{ .image = .{ .file = "Yes check.svg", .height_px = 15, .alt = "", .tooltip = "" } },
    };
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var styled: std.Io.Writer.Allocating = .init(a);
    defer styled.deinit();
    try spansText(&plain.writer, &spans, false);
    try spansText(&styled.writer, &spans, true);
    try std.testing.expectEqualStrings("Heading [image] AFTER [image: איקס][image]", plain.written());
    const visible = try NarrowTableTest.plain(a, styled.written());
    defer a.free(visible);
    try std.testing.expectEqualStrings(plain.written(), visible);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "Vraagteken") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "TOOLTIP_ONLY") == null);
    const section: model.Section = .{ .level = 3, .title = "Heading  AFTER", .anchor = "unchanged", .blocks = &.{.{ .kind = .heading, .level = 3, .spans = &spans }} };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    var heading: std.Io.Writer.Allocating = .init(a);
    defer heading.deinit();
    var cursor: HeadingBytes = .{ .spans = &spans };
    while (cursor.next()) |byte| try heading.writer.writeByte(byte);
    try std.testing.expectEqualStrings("Heading  AFTER ", heading.written());
    try std.testing.expectEqualStrings("unchanged", section.anchor);
    try std.testing.expectEqualStrings("", spans[1].text);
    try std.testing.expectEqualStrings("File:Vraagteken-2.svg", spans[1].target);
    try std.testing.expectEqual(@as(?u32, 15), spans[1].image.?.width_px);
}

test "inline media ownership preserves unmatched captions and counts repeated occurrences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const media = [_]model.Media{
        .{ .file = "same.svg", .kind = .image, .caption = "authored distinct caption" },
        .{ .file = "match.svg", .kind = .image, .caption = "וי" },
    };
    const occurrences = [_]model.Span{
        .{ .kind = .link, .target = "File:same.svg", .image = .{ .file = "same.svg", .width_px = 15, .alt = "איקס" } },
        .{ .image = .{ .file = "same.svg", .width_px = 30, .alt = "" } },
        .{ .image = .{ .file = "match.svg", .alt = "וי", .tooltip = "וי" } },
    };
    var captions = try VisibleMediaCaptions.init(a, &media, true);
    try captions.observeSpans(&occurrences);
    try std.testing.expect(captions.inline_seen[0] and captions.inline_seen[1]);
    try std.testing.expect(!captions.seen[0] and captions.seen[1]);
    const entry: model.Entry = .{ .title = "media", .kind = .citations, .media = &media, .references = &.{.{ .kind = .fragment, .number = 1, .group_number = null, .blocks = &.{.{ .kind = .paragraph, .spans = &occurrences }} }} };
    const original_graph = try std.json.Stringify.valueAlloc(a, entry, .{});
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer std.debug.print("inline media ownership detailed output ({d} bytes):\n{s}\n", .{ out.written().len, out.written()[0..@min(out.written().len, 8192)] });
    try entryText(&out.writer, entry, false);
    // The own tooltip is separate details metadata, not a second visible caption.
    const advisory_footer = "\nText details\nוי: וי\n";
    try std.testing.expect(std.mem.endsWith(u8, out.written(), advisory_footer));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), advisory_footer));
    const body = out.written()[0 .. out.written().len - advisory_footer.len];
    try std.testing.expect(std.mem.endsWith(u8, body, "\nReferences\n[image: איקס][image][image: וי]\n\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "[image] same.svg — authored distinct caption\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "[image] match.svg\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "authored distinct caption"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "וי"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "וי"));
    try std.testing.expectEqualStrings(original_graph, try std.json.Stringify.valueAlloc(a, entry, .{}));
    try std.testing.expectEqual(@as(usize, 2), entry.media.len);
}

test "inline image visitors retain empty action spans across recursive sinks and JSON" {
    const a = std.testing.allocator;
    const image = [_]model.Span{.{ .kind = .link, .target = "Target", .image = .{ .file = "asset.svg", .width_px = 15, .alt = "", .tooltip = "" } }};
    const child: model.Table = .{ .caption = &image, .rows = &.{.{ .cells = &.{.{ .blocks = &.{.{ .kind = .paragraph, .spans = &image }} }} }} };
    const entry: model.Entry = .{ .title = "recursive", .kind = .citations, .preamble_spans = &image,
        .sections = &.{.{ .level = 3, .title = "Section", .blocks = &.{.{ .kind = .table, .table = child }} }},
        .references = &.{
            .{ .number = 1, .group_number = 1, .spans = &image },
            .{ .kind = .fragment, .number = 2, .group_number = null, .blocks = &.{.{ .kind = .table, .table = child }} },
        },
        .media = &.{.{ .file = "asset.svg", .kind = .image, .caption = "" }},
    };
    const Images = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.image) |item| {
                try std.testing.expectEqualStrings("", span.text);
                try std.testing.expectEqualStrings("Target", span.target);
                try std.testing.expectEqualStrings("asset.svg", item.file);
                self.count += 1;
            };
            return false;
        }
    };
    var images: Images = .{};
    _ = try visitEntrySpanLists(entry, &images);
    try std.testing.expectEqual(@as(usize, 6), images.count);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.json.Stringify.value(image[0], .{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"image\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"alt\":\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"tooltip\":\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "height_px") == null);
    out.clearRetainingCapacity();
    try std.json.Stringify.value(model.Span{ .text = "legacy" }, .{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"image\"") == null);
}


test "default text exposes Slovak child meanings through their local noun sense addresses" {
    const cases = .{
        .{ "biola", "slovenčina", "sk", "slangový výraz pre biológiu." },
        .{ "houslista", "čeština", "cs", "huslista" },
    };
    inline for (cases) |case| {
        const gender = [_]model.Span{.{ .text = "parent gender support" }};
        const meaning = [_]model.Span{.{ .text = case[3] }};
        const parent_blocks = [_]model.Block{.{ .kind = .list_item, .list_path = "*", .depth = 1, .spans = &gender }};
        const child_blocks = [_]model.Block{.{ .kind = .definition, .list_path = "#", .number = "1", .depth = 1, .spans = &meaning }};
        const sections = [_]model.Section{
            .{ .level = 3, .title = "Podstatné meno", .blocks = &parent_blocks },
            .{ .level = 4, .title = "Význam", .blocks = &child_blocks },
        };
        const senses = [_]model.Sense{.{ .block = 0 }};
        const lexemes = [_]model.Lexeme{.{ .language = case[1], .kind = "Noun", .section = 1, .definitions = &senses }};
        const entry: model.Entry = .{
            .title = case[0], .kind = .language, .language = case[1], .language_code = case[2], .sections = &sections,
            .organization = .{ .lexemes = &lexemes, .other_sections = &.{0} },
        };
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        for ([_]bool{ false, true }) |color| {
            out.clearRetainingCapacity();
            try entryTextWithDetails(&out.writer, entry, color, false);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Noun") != null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), case[3]));
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "parent gender support") == null);
        }
    }
}

test "default text exposes Croatian inline senses and details retain every local support block" {
    const cases = .{
        .{ "skakavica", "Noun", "(1.1) (čakavski) kukci, pripadnici reda ravnokrilaca; skakavac.[1]", true },
        .{ "intrigantan", "Adjective", "intrigàntan prid. <odr. intrigàntnī> koji pobuđuje na razmišljanje, koji izaziva asocijacije, takav da se može problematizirati [~ fenomen plasmana Hrvatske na Biennalu nije samo odabir umjetnika]", false },
    };
    inline for (cases) |case| {
        const blocks = [_]model.Block{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "headword support" }} },
            .{ .kind = .paragraph, .spans = &.{.{ .text = "inflection support" }} },
            .{ .kind = .paragraph, .spans = &.{.{ .text = "authored POS marker" }} },
            .{ .kind = if (case[3]) .indent else .list_item, .list_path = if (case[3]) ":" else "*", .depth = 1, .spans = &.{.{ .text = case[2] }} },
            .{ .kind = .indent, .list_path = ":", .depth = 1, .spans = &.{.{ .text = "empty source marker support" }} },
            .{ .kind = .paragraph, .spans = &.{.{ .text = "synonyms and related-word support" }} },
        };
        const sections = [_]model.Section{
            .{ .level = 2, .title = "authored headword", .blocks = &blocks },
            .{ .level = 3, .title = "translations", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "translation support" }} }} },
            .{ .level = 2, .title = "source", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "bibliography support" }} }} },
        };
        const senses = [_]model.Sense{.{ .block = 3 }};
        const lexemes = [_]model.Lexeme{.{ .language = "hrvatski", .kind = case[1], .section = 0, .definitions = &senses, .introduction = &.{ 0, 1, 2 }, .other_blocks = &.{ 4, 5 }, .related_sections = &.{1} }};
        const entry: model.Entry = .{ .title = case[0], .kind = .language, .language = "hrvatski", .language_code = "hr", .sections = &sections, .organization = .{ .lexemes = &lexemes, .other_sections = &.{2} } };
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try entryTextWithDetails(&out.writer, entry, false, false);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}  / hrvatski\n\n{s}\n  {s}{s}\n", .{ case[0], case[1], if (case[3]) "" else "• ", case[2] });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, out.written());
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, false, true);
        for ([_][]const u8{ "headword support", "inflection support", "authored POS marker", case[2], "empty source marker support", "synonyms and related-word support", "translation support", "bibliography support" }) |witness|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), witness));
    }
}

test "bordered image text projection stays honest while JSON retains decoration and action" {
    const a = std.testing.allocator;
    const spans = [_]model.Span{ .{ .text = "before " }, .{ .kind = .link, .target = "File:Flag of Poland.svg", .image = .{ .file = "Flag of Poland.svg", .width_px = 40, .alt = "Poland", .border = true } }, .{ .text = " after" } };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try spansText(&out.writer, &spans, false);
    try std.testing.expectEqualStrings("before [image: Poland] after", out.written());
    out.clearRetainingCapacity();
    try std.json.Stringify.value(spans[1], .{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"border\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"width_px\":40") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "File:Flag of Poland.svg") != null);
}

test "explicit terminal block alignment overrides cell inheritance after styled Unicode wrapping" {
    terminal.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "1", .target = "One" }} },
        .{ .kind = .paragraph, .text_align = .center, .spans = &.{.{ .kind = .link, .text = "猫אב猫אב", .target = "Two", .bold = true, .foreground = "#123456" }} },
        .{ .kind = .paragraph, .text_align = .left, .spans = &.{.{ .kind = .external_link, .text = "3", .trail = "!", .target = "https://example.test/three" }} },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "4" }} },
    };
    const cell: @import("blob_encoder").presentation_types.Cell = .{ .blocks = &blocks, .style = .{ .text_align = .right } };
    const original = try std.json.Stringify.valueAlloc(a, cell, .{});
    for ([_]usize{ 4, 8, 16 }) |width| for ([_]bool{ false, true }) |color| {
        var text: std.Io.Writer.Allocating = .init(a);
        var alignments: BlockAlignments = .{ .allocator = a, .frame = &text };
        try tableCellTextProjected(&text.writer, cell, color, width, 1, null, &alignments, .{});
        try std.testing.expectEqual(@as(usize, 4), alignments.points.items.len);
        const rows = try tableCellRows(a, text.written(), width);
        var seen_center = false;
        var seen_left = false;
        var seen_last = false;
        for (rows) |row| {
            if (terminal.cellWidth(row.bytes) == 0) continue;
            const offset = @intFromPtr(row.bytes.ptr) - @intFromPtr(text.written().ptr);
            const leading = cellProjectedLeading(cell, row, width, text.written(), alignments.points.items);
            if (offset >= alignments.points.items[3].offset) {
                seen_last = true;
                try std.testing.expectEqual(width - 1, leading);
            } else if (offset >= alignments.points.items[2].offset) {
                seen_left = true;
                try std.testing.expectEqual(@as(usize, 0), leading);
            } else if (offset >= alignments.points.items[1].offset) {
                seen_center = true;
                try std.testing.expectEqual((width -| terminal.cellWidth(row.bytes)) / 2, leading);
            } else try std.testing.expectEqual(width - 1, leading);
            try std.testing.expect(terminal.cellWidth(row.bytes) <= width);
        }
        try std.testing.expect(seen_center and seen_left and seen_last);
        const plain = try NarrowTableTest.plain(a, text.written());
        try std.testing.expect(std.mem.indexOf(u8, plain, "猫אב猫אב") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "3!") != null);
    };
    try std.testing.expectEqualStrings(original, try std.json.Stringify.valueAlloc(a, cell, .{}));
}

test "terminal number cell renders right center right in the actual grid at bounded widths" {
    terminal.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paragraphs = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "1", .target = "One" }} },
        .{ .kind = .paragraph, .text_align = .center, .spans = &.{.{ .kind = .link, .text = "2", .target = "Two", .bold = true, .font_scale = 2 }} },
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "3", .target = "Three" }} },
    };
    const table: model.Table = .{
        .rows = &.{.{ .cells = &.{.{ .blocks = &paragraphs, .style = .{ .text_align = .right }, .background = "#b4cdcd" }} }},
        .geometry = .{ .width = .{ .unit = .px, .value = 128 } },
    };
    for ([_]usize{ 12, 16, 40 }) |width| for ([_]bool{ false, true }) |color| {
        var text: std.Io.Writer.Allocating = .init(a);
        try tableTextWidth(&text.writer, table, color, null, width);
        const plain = try NarrowTableTest.plain(a, text.written());
        var lines = std.mem.splitScalar(u8, plain, '\n');
        var positions: [3]usize = undefined;
        var count: usize = 0;
        while (lines.next()) |line| {
            for ("123", 0..) |number, index| if (std.mem.indexOfScalar(u8, line, number)) |at| {
                positions[index] = terminal.cellWidth(line[0..at]);
                count += 1;
                try std.testing.expect(terminal.cellWidth(line) <= width);
            };
        }
        try std.testing.expectEqual(@as(usize, 3), count);
        try std.testing.expectEqual(positions[0], positions[2]);
        try std.testing.expect(positions[1] < positions[0]);
        try std.testing.expectEqual(@as(usize, 4) + (positions[0] - 4) / 2, positions[1]);
    };
}

test "terminal null block alignment keeps legacy grid and bounded body bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "old" }} }} }} };
    var grid: std.Io.Writer.Allocating = .init(a);
    try tableTextWidth(&grid.writer, table, false, null, 40);
    try std.testing.expectEqualStrings("  │ old │\n\n", grid.written());
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .text_align = null, .spans = &.{.{ .kind = .link, .text = "same", .trail = "s", .target = "Same", .italic = true }} },
        .{ .kind = .table, .table = table },
    };
    for ([_]bool{ false, true }) |color| {
        var unchanged: std.Io.Writer.Allocating = .init(a);
        var suppressed: std.Io.Writer.Allocating = .init(a);
        try blocksTextInContext(&unchanged.writer, &blocks, color, null, .{ .columns = 40 });
        try blocksTextInContext(&suppressed.writer, &blocks, color, null, .{ .columns = 40, .alignment_suppressed = true });
        try std.testing.expectEqualStrings(suppressed.written(), unchanged.written());
    }
}

test "bounded top level alignment uses physical sides and keeps source spans unchanged" {
    terminal.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spans = [_]model.Span{.{ .kind = .link, .text = "猫אב", .trail = "!", .target = "Target", .bold = true, .foreground = "#123456" }};
    const before = try std.json.Stringify.valueAlloc(a, spans, .{});
    for ([_]usize{ 8, 16, 36 }) |width| for ([_]TextAlign{ .left, .center, .right }) |alignment| for ([_]bool{ false, true }) |color| {
        const block: model.Block = .{ .kind = .paragraph, .text_align = alignment, .spans = &spans };
        var text: std.Io.Writer.Allocating = .init(a);
        var metadata: std.ArrayList(terminal.PoemLine) = .empty;
        var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &metadata, .table_columns = width };
        try blocksTextProjected(&text.writer, &.{block}, color, &projection);
        const plain = try NarrowTableTest.plain(a, text.written());
        const expected = switch (alignment) { .left => @as(usize, 0), .center => (width - 5) / 2, .right => width - 5 };
        try std.testing.expectEqual(expected, std.mem.indexOf(u8, plain, "猫אב!").?);
        const rows = try terminal.wrapStyledProjected(a, text.written(), width, metadata.items);
        for (rows) |row| try std.testing.expect(terminal.cellWidth(row.bytes) + row.left + row.right <= width);
        var unbounded: std.Io.Writer.Allocating = .init(a);
        var legacy: std.Io.Writer.Allocating = .init(a);
        try blocksText(&unbounded.writer, &.{block}, color);
        var no_alignment = block;
        no_alignment.text_align = null;
        try blocksText(&legacy.writer, &.{no_alignment}, color);
        try std.testing.expectEqualStrings(legacy.written(), unbounded.written());
    };
    try std.testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, spans, .{}));
}

test "aligned nested cell blocks and stacked narrow grids retain per block alignment metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paragraphs = [_]model.Block{
        .{ .kind = .paragraph, .text_align = .left, .spans = &.{.{ .text = "L" }} },
        .{ .kind = .paragraph, .text_align = .center, .spans = &.{.{ .text = "M" }} },
    };
    const child: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .blocks = &paragraphs, .style = .{ .text_align = .right } }} }} };
    const outer: model.Table = .{ .rows = &.{.{ .cells = &.{
        .{ .blocks = &.{.{ .kind = .table, .table = child }} },
        .{ .blocks = &paragraphs, .style = .{ .text_align = .right } },
    } }} };
    for ([_]usize{ 12, 24, 60 }) |width| {
        var text: std.Io.Writer.Allocating = .init(a);
        try tableTextWidth(&text.writer, outer, true, null, width);
        const plain = try NarrowTableTest.plain(a, text.written());
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, plain, "L"));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, plain, "M"));
        if (width == 12) {
            const second = std.mem.indexOf(u8, plain, "Row 1, column 2").?;
            try std.testing.expect(std.mem.indexOf(u8, plain[second..], "\n  │ L") != null);
            try std.testing.expect(std.mem.indexOf(u8, plain[second..], "\n  │   M") != null);
        } else {
            var left_columns: [2]usize = undefined;
            var middle_columns: [2]usize = undefined;
            var left_count: usize = 0;
            var middle_count: usize = 0;
            var lines = std.mem.splitScalar(u8, plain, '\n');
            while (lines.next()) |line| for (line, 0..) |byte, offset| {
                if (byte == 'L') { left_columns[left_count] = terminal.cellWidth(line[0..offset]); left_count += 1; }
                if (byte == 'M') { middle_columns[middle_count] = terminal.cellWidth(line[0..offset]); middle_count += 1; }
            };
            try std.testing.expectEqual(@as(usize, 2), left_count);
            try std.testing.expectEqual(@as(usize, 2), middle_count);
            for (left_columns, middle_columns) |left, middle| try std.testing.expectEqual(left + 1, middle);
        }
    }
}

test "aligned terminal definitions share numbering with ordinary siblings" {
    const a = std.testing.allocator;
    const blocks = [_]model.Block{
        .{ .kind = .definition, .spans = &.{.{ .text = "A" }} },
        .{ .kind = .definition, .text_align = .center, .spans = &.{.{ .text = "B" }} },
        .{ .kind = .definition, .spans = &.{.{ .text = "C" }} },
        .{ .kind = .definition, .text_align = .right, .spans = &.{.{ .text = "D" }} },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try blocksTextInContext(&out.writer, &blocks, false, null, .{ .columns = 12 });
    try std.testing.expectEqualStrings("1. A\n    2. B\n3. C\n        4. D\n", out.written());
}


const CrossSectionFloatTest = struct {
    // Source-derived/synthetic expected E shape; not an earned EU Reader fixture.
    const entry: model.Entry = .{
        .title = "dwa", .kind = .language, .language = "poloniera", .language_code = "pl",
        .sections = &.{
            .{ .level = 2, .title = "Poloniera", .blocks = &.{.{ .kind = .table, .table = .{
                .geometry = .{ .width = .{ .unit = .px, .value = 250 }, .border = 2, .cell_padding = 4, .cell_spacing = 0 },
                .style = .{ .float_side = .right, .margins = .{ .top = .{ .unit = .px, .value = 0 }, .right = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .px, .value = 0 }, .left = .{ .unit = .px, .value = 20 } } },
                .rows = &.{
                    .{ .cells = &.{.{ .colspan = 2, .background = "#b4cdcd", .style = .{ .text_align = .right }, .blocks = &.{
                        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "N_ONE", .target = "one" }} },
                        .{ .kind = .paragraph, .text_align = .center, .spans = &.{.{ .kind = .link, .text = "N_TWO", .target = "two", .bold = true }} },
                        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "N_TRI", .target = "three" }} },
                    } }} },
                    .{ .cells = &.{ .{ .spans = &.{.{ .text = "cardinal" }} }, .{ .spans = &.{.{ .text = "dwa" }} } } },
                    .{ .cells = &.{ .{ .spans = &.{.{ .text = "ordinal" }} }, .{ .spans = &.{.{ .text = "drugi" }} } } },
                },
            } }} },
            .{ .level = 3, .title = "Ahoskera", .blocks = &.{
                .{ .kind = .list_item, .depth = 2, .list_path = ":*", .spans = &.{.{ .kind = .link, .text = "AHO_A", .target = "pronunciation", .trail = "!", .foreground = "#123456" }} },
                .{ .kind = .list_item, .depth = 2, .list_path = ":*", .spans = &.{.{ .text = "AHO_B" }} },
            } },
            .{ .level = 3, .title = "Adjektiboa", .blocks = &.{
                .{ .kind = .indent, .depth = 1, .list_path = ":", .spans = &.{.{ .text = "ADJ_I" }} },
                .{ .kind = .list_item, .depth = 2, .list_path = ":#", .spans = &.{.{ .kind = .external_link, .text = "ADJ_L", .target = "https://example.test/two" }} },
            } },
            .{ .level = 3, .title = "Later", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "AFTER_FLOW" }} }} },
        },
        .references = &.{.{ .number = 1, .group_number = 1, .spans = &.{.{ .text = "FOOT_NOTE" }} }},
    };
    const Capture = struct {
        text: []u8, events: []FlowEvent, poems: []terminal.PoemLine, selected: usize,
        fn deinit(self: Capture, a: std.mem.Allocator) void { a.free(self.poems); a.free(self.events); a.free(self.text); }
    };
    fn capture(a: std.mem.Allocator, value: model.Entry, width: usize, color: bool, expanded: []const usize) !Capture {
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        var poems: std.ArrayList(terminal.PoemLine) = .empty;
        defer poems.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &text, .columns = width };
        defer flow.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &poems, .table_columns = width, .float_flow = &flow };
        const selected = try entryTextFoldedProjected(&text, value, color, .{ .details = true }, expanded, 1, &projection);
        const owned = try text.toOwnedSlice();
        errdefer a.free(owned);
        const events = try flow.events.toOwnedSlice(a);
        errdefer a.free(events);
        return .{ .text = owned, .events = events, .poems = try poems.toOwnedSlice(a), .selected = selected };
    }
    fn column(line: []const u8, marker: []const u8) ?usize {
        const at = std.mem.indexOf(u8, line, marker) orelse return null;
        return terminal.cellWidth(line[0..at]);
    }
};

test "cross section terminal float admits source derived EU heading list and indent shape" {
    terminal.initLocale();
    const a = std.testing.allocator;
    const F = CrossSectionFloatTest;
    const before = try std.json.Stringify.valueAlloc(a, F.entry, .{});
    defer a.free(before);
    const captured = try F.capture(a, F.entry, 52, true, &.{});
    defer captured.deinit(a);
    const layout = try floatLayoutAlloc(a, captured.text, 52, captured.poems, captured.events, true);
    defer layout.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
    const plain = try NarrowTableTest.plain(a, layout.text);
    defer a.free(plain);
    for ([_][]const u8{ "N_ONE", "N_TWO", "N_TRI", "AHO_A!", "AHO_B", "ADJ_I", "ADJ_L", "AFTER_FLOW", "FOOT_NOTE" }) |marker| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, marker));
    var crossed_heading = false;
    var crossed_list = false;
    var crossed_indent = false;
    var lines = std.mem.splitScalar(u8, plain, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "Ahoskera") != null) { crossed_heading = std.mem.indexOf(u8, line, "│") != null; }
        if (std.mem.indexOf(u8, line, "AHO_A!") != null) { crossed_list = std.mem.indexOf(u8, line, "│") != null; }
        if (std.mem.indexOf(u8, line, "ADJ_I") != null) { crossed_indent = std.mem.indexOf(u8, line, "│") != null; }
    }
    try std.testing.expect(crossed_heading and crossed_list and crossed_indent);
    const selected_row = layout.rowForOffset(captured.selected);
    const selected_plain = try NarrowTableTest.plain(a, layout.rows[selected_row].bytes);
    defer a.free(selected_plain);
    try std.testing.expect(std.mem.indexOf(u8, selected_plain, "Ahoskera") != null);
    const after = try std.json.Stringify.valueAlloc(a, F.entry, .{});
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "cross section terminal floats use physical sides checked px and explicit unsupported metrics" {
    terminal.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = CrossSectionFloatTest;
    for ([_]@import("blob_encoder").presentation_types.TableFloatSide{ .left, .right }) |side| {
        const sections = try a.dupe(model.Section, F.entry.sections);
        const blocks = try a.dupe(model.Block, sections[0].blocks);
        blocks[0].table.?.style.?.float_side = side;
        sections[0].blocks = blocks;
        var value = F.entry;
        value.sections = sections;
        const captured = try F.capture(a, value, 52, false, &.{});
        const layout = try floatLayoutAlloc(a, captured.text, 52, captured.poems, captured.events, false);
        try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
        var saw = false;
        for (layout.rows) |row| if (std.mem.indexOf(u8, row.bytes, "AHO_A!") != null) {
            saw = true;
            const prose_column = F.column(row.bytes, "AHO_A!").?;
            const border_column = F.column(row.bytes, "│").?;
            if (side == .right) {
                try std.testing.expectEqual(@as(usize, 20), border_column);
                try std.testing.expect(prose_column < border_column);
            } else {
                try std.testing.expectEqual(@as(usize, 3), border_column);
                try std.testing.expect(prose_column > border_column);
            }
            try std.testing.expect(terminal.cellWidth(row.bytes) <= 52);
        };
        try std.testing.expect(saw);
        for ([_]usize{ 36, 47 }) |columns| {
            const narrow = try F.capture(a, value, columns, false, &.{});
            const narrow_layout = try floatLayoutAlloc(a, narrow.text, columns, narrow.poems, narrow.events, false);
            try std.testing.expectEqual(@as(usize, 1), narrow_layout.unsupported);
            for (narrow_layout.rows) |row| if (std.mem.indexOf(u8, row.bytes, "AHO_A!") != null) try std.testing.expect(std.mem.indexOf(u8, row.bytes, "│") == null);
        }
    }
    try std.testing.expect(floatRowsWithinBudget(24, 52, 4 * 1024 * 1024));
    try std.testing.expect(!floatRowsWithinBudget(std.math.maxInt(usize), 52, 4 * 1024 * 1024));
    try std.testing.expectEqual(@as(?usize, 3), horizontalFloatMargin(.{ .unit = .px, .value = 20 }, 52));
    try std.testing.expectEqual(@as(?usize, 0), horizontalFloatMargin(.{ .unit = .em, .value = 0 }, 52));
    try std.testing.expect(horizontalFloatMargin(.{ .unit = .em, .value = 0.5 }, 52) == null);
    try std.testing.expect(horizontalFloatMargin(.{ .unit = .px, .value = std.math.floatMax(f32) }, 52) == null);
    const sections = try a.dupe(model.Section, F.entry.sections);
    const blocks = try a.dupe(model.Block, sections[0].blocks);
    blocks[0].table.?.style.?.margins.?.top = .{ .unit = .px, .value = 1 };
    sections[0].blocks = blocks;
    var value = F.entry;
    value.sections = sections;
    const captured = try F.capture(a, value, 52, false, &.{});
    const layout = try floatLayoutAlloc(a, captured.text, 52, captured.poems, captured.events, false);
    try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
}

test "high terminal float drains before normal wide grid and footer references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = CrossSectionFloatTest;
    const rows = try a.alloc(@import("blob_encoder").presentation_types.Row, 24);
    for (rows, 0..) |*row, index| {
        const cells = try a.alloc(@import("blob_encoder").presentation_types.Cell, 1);
        const spans = try a.alloc(model.Span, 1);
        spans[0] = .{ .text = try std.fmt.allocPrint(a, "HIGH_{d}", .{index}) };
        cells[0] = .{ .spans = spans };
        row.* = .{ .cells = cells };
    }
    const sections = try a.dupe(model.Section, F.entry.sections);
    const first = try a.dupe(model.Block, sections[0].blocks);
    first[0].table.?.rows = rows;
    sections[0].blocks = first;
    var value = F.entry;
    value.sections = sections;
    const captured = try F.capture(a, value, 52, true, &.{});
    const layout = try floatLayoutAlloc(a, captured.text, 52, captured.poems, captured.events, true);
    const plain = try NarrowTableTest.plain(a, layout.text);
    try std.testing.expect(std.mem.indexOf(u8, plain, "HIGH_23").? < std.mem.indexOf(u8, plain, "References").?);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "FOOT_NOTE"));
    for (layout.rows) |row| {
        const visible = try NarrowTableTest.plain(a, row.bytes);
        if (std.mem.indexOf(u8, visible, "References") != null or std.mem.indexOf(u8, visible, "FOOT_NOTE") != null) try std.testing.expect(std.mem.indexOf(u8, visible, "│") == null);
    }
    const later = try a.dupe(model.Block, sections[3].blocks);
    later[0] = .{ .kind = .table, .table = .{ .geometry = .{ .width = .{ .unit = .px, .value = 400 } }, .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "WIDE_LATER" }} }} }} } };
    sections[3].blocks = later;
    const with_grid = try F.capture(a, value, 52, false, &.{});
    const with_grid_layout = try floatLayoutAlloc(a, with_grid.text, 52, with_grid.poems, with_grid.events, false);
    try std.testing.expect(std.mem.indexOf(u8, with_grid_layout.text, "HIGH_23").? < std.mem.indexOf(u8, with_grid_layout.text, "WIDE_LATER").?);
    // A fitting ordinary table is one rectangular box even when the adjacent
    // float ends before its final row. Both physical sides retain that origin.
    const prefix = "│F0│\n│F1│\n";
    const logical = prefix ++ "│G0│\n│G1│\n│G2│\n│G3│\n";
    for ([_]@import("blob_encoder").presentation_types.TableFloatSide{ .left, .right }) |side| for ([_]?TextAlign{ null, .center, .right }) |alignment| {
        const events = [_]FlowEvent{
            .{ .kind = .float_grid, .start = 0, .end = prefix.len, .side = side },
            .{ .kind = .grid, .start = prefix.len, .end = logical.len, .alignment = alignment },
        };
        const fixed = try floatLayoutAlloc(a, logical, 16, &.{}, &events, false);
        var grid_rows: usize = 0;
        for (fixed.rows) |row| if (CrossSectionFloatTest.column(row.bytes, "│G")) |column| {
            grid_rows += 1;
            const extra: usize = if (alignment == .right) 8 else if (alignment == .center) 4 else 0;
            try std.testing.expectEqual(@as(usize, if (side == .left) 4 else 0) + extra, column);
            try std.testing.expect(terminal.cellWidth(row.bytes) <= 16);
        };
        try std.testing.expectEqual(@as(usize, 4), grid_rows);
    };
    // Exercise the real capture route as well as the fixed-rectangle event case.
    later[0] = .{ .kind = .table, .table = .{ .geometry = .{ .width = .{ .unit = .px, .value = 64 } }, .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "AG" }} }} }} } };
    for ([_]@import("blob_encoder").presentation_types.TableFloatSide{ .left, .right }) |side| {
        first[0].table.?.style.?.float_side = side;
        var prior_column: ?usize = null;
        for ([_]?TextAlign{ null, .center, .right }) |alignment| {
            later[0].text_align = alignment;
            const aligned = try F.capture(a, value, 52, false, &.{});
            var saw_aligned_grid = false;
            for (aligned.events) |event| if (event.kind == .grid and event.alignment == alignment) { saw_aligned_grid = true; };
            try std.testing.expect(saw_aligned_grid);
            const placed = try floatLayoutAlloc(a, aligned.text, 52, aligned.poems, aligned.events, false);
            var marker_column: ?usize = null;
            for (placed.rows) |row| if (F.column(row.bytes, "AG")) |column| { marker_column = column; };
            try std.testing.expect(marker_column != null);
            if (prior_column) |column| try std.testing.expect(marker_column.? > column);
            prior_column = marker_column;
        }
    }
}

test "Romanian percentage float stacks full width before prose in a narrow terminal" {
    terminal.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Compact model from retained ro-native83 casă: the 33% table, first three
    // rows and the linked shop definition that the 45x24 screen squeezed beside it.
    const table: model.Table = .{
        .geometry = .{ .cell_spacing = 1, .width = .{ .unit = .percent, .value = 33 } },
        .style = .{ .background = "#bbbbdd", .float_side = .right },
        .rows = &.{
            .{ .cells = &.{.{ .colspan = 3, .background = "#ccccee", .style = .{ .text_align = .center }, .spans = &.{
                .{ .text = "Declinarea substantivului ", .bold = true, .foreground = "#666688" },
                .{ .kind = .line_break, .text = "\n", .bold = true },
                .{ .text = "casă", .bold = true, .foreground = "#333355" },
            } }} },
            .{ .cells = &.{
                .{ .background = "#ccccee", .style = .{ .text_align = .center }, .spans = &.{.{ .text = "f.", .bold = true, .italic = true }} },
                .{ .background = "#ccccee", .style = .{ .text_align = .center }, .spans = &.{.{ .text = "Singular", .bold = true }} },
                .{ .background = "#ccccee", .style = .{ .text_align = .center }, .spans = &.{.{ .text = "Plural", .bold = true }} },
            } },
            .{ .cells = &.{
                .{ .background = "#ccccee", .style = .{ .text_align = .center }, .spans = &.{.{ .text = "Nominativ-Acuzativ ", .bold = true }} },
                .{ .background = "#ddddff", .style = .{ .text_align = .center }, .spans = &.{.{ .text = "casă", .bold = true }} },
                .{ .background = "#ddddff", .style = .{ .text_align = .center }, .spans = &.{.{ .text = "case", .bold = true }} },
            } },
        },
    };
    const definition: model.Block = .{ .kind = .definition, .spans = &.{
        .{ .kind = .link, .text = "masă", .target = "masă" }, .{ .text = ", " },
        .{ .kind = .link, .text = "pupitru", .target = "pupitru" }, .{ .text = " sau " },
        .{ .kind = .link, .text = "birou", .target = "birou" }, .{ .text = " într-un " },
        .{ .kind = .link, .text = "magazin", .target = "magazin" }, .{ .text = ", unde se " },
        .{ .kind = .link, .text = "achită", .target = "achita" }, .{ .text = " " },
        .{ .kind = .link, .text = "cost", .target = "cost" },
        .{ .kind = .link, .text = "ul", .target = "cost" }, .{ .text = " " },
        .{ .kind = .link, .text = "cumpărăturilor", .target = "cumpărătură" }, .{ .text = "." },
    } };
    for ([_]@import("blob_encoder").presentation_types.TableFloatSide{ .left, .right }) |side| {
        var floated = table;
        floated.style.?.float_side = side;
        const blocks = [_]model.Block{ .{ .kind = .table, .table = floated }, definition };
        const sections = [_]model.Section{
            .{ .level = 2, .title = "Substantiv", .blocks = &blocks },
            .{ .level = 3, .title = "Referințe", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "DEX '98 via dexonline" }} }} },
        };
        const entry: model.Entry = .{ .title = "casă", .kind = .language, .language = "română", .language_code = "ro", .sections = &sections };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{});
        for ([_]usize{ 41, 56, 80, 160 }) |columns| for ([_]bool{ false, true }) |color| {
            const captured = try CrossSectionFloatTest.capture(a, entry, columns, color, &.{});
            const layout = try floatLayoutAlloc(a, captured.text, columns, captured.poems, captured.events, color);
            const plain = try NarrowTableTest.plain(a, layout.text);
            for ([_][]const u8{ "masă", "pupitru", "birou", "magazin", "achită", "cumpărăturilor", "DEX '98 via dexonline" }) |word|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, word));
            for (layout.rows) |row| try std.testing.expect(terminal.cellWidth(row.bytes) <= columns);
            const selected = try NarrowTableTest.plain(a, layout.rows[layout.rowForOffset(captured.selected)].bytes);
            try std.testing.expect(std.mem.indexOf(u8, selected, "Referințe") != null);
            if (columns != 160) {
                try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
                for ([_][]const u8{ "Singular", "Plural", "Nominativ-Acuzativ" }) |word|
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, word));
                if (columns == 41) {
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "Row 3, column 3"));
                    try std.testing.expect(std.mem.indexOf(u8, plain, "Row 3, column 3").? < std.mem.indexOf(u8, plain, "masă").?);
                } else try std.testing.expect(std.mem.indexOf(u8, plain, "Row 3, column 3") == null);
                const prose_at = std.mem.indexOf(u8, captured.text, "masă").?;
                const last_cell = std.mem.indexOf(u8, captured.text, if (columns == 41) "Row 3, column 3" else "Nominativ-Acuzativ").?;
                try std.testing.expect(layout.rowForOffset(last_cell) < layout.rowForOffset(prose_at));
                for (layout.rows) |row| if (std.mem.indexOf(u8, row.bytes, "masă") != null or std.mem.indexOf(u8, row.bytes, "cumpărăturilor") != null)
                    try std.testing.expect(std.mem.indexOf(u8, row.bytes, "│") == null);
            } else {
                try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
                try std.testing.expect(std.mem.indexOf(u8, plain, "Row 3, column 3") == null);
                for ([_][]const u8{ "Singular", "Plural", "Nominativ-Acuzativ" }) |word|
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, word));
                var table_width: usize = 0;
                for (captured.events) |event| if (event.kind == .float_grid) {
                    var rows = std.mem.splitScalar(u8, captured.text[event.start..event.end], '\n');
                    while (rows.next()) |row| table_width = @max(table_width, terminal.cellWidth(row));
                };
                try std.testing.expectEqual(columns * 33 / 100, table_width);
                var shared_row = false;
                for (layout.rows) |row| if (std.mem.indexOf(u8, row.bytes, "masă") != null) {
                    shared_row = std.mem.indexOf(u8, row.bytes, "│") != null;
                };
                try std.testing.expect(shared_row);
            }
        };
        const Targets = struct {
            next: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                const expected = [_][]const u8{ "masă", "pupitru", "birou", "magazin", "achita", "cost", "cost", "cumpărătură" };
                for (values) |span| if (span.kind == .link) {
                    try std.testing.expect(self.next < expected.len);
                    try std.testing.expectEqualStrings(expected[self.next], span.target);
                    self.next += 1;
                };
                return false;
            }
        };
        var targets: Targets = .{};
        _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 8), targets.next);
        try std.testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, entry, .{}));
    }
}

test "terminal authored float readability keeps short cells and stacks a cramped full width grid" {
    terminal.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short_cells = [_]@import("blob_encoder").presentation_types.Cell{
        .{ .spans = &.{.{ .text = "LONG_COLUMN_LABEL" }} },
        .{ .spans = &.{.{ .text = "q" }} },
    };
    const long_cells = [_]@import("blob_encoder").presentation_types.Cell{
        .{ .spans = &.{.{ .text = "LONG_COLUMN_ONE" }} },
        .{ .spans = &.{.{ .text = "LONG_COLUMN_TWO" }} },
        .{ .spans = &.{.{ .text = "LONG_COLUMN_THREE" }} },
    };
    for ([_]bool{ false, true }) |cramped| {
        const columns: usize = if (cramped) 32 else 56;
        const cells: []const @import("blob_encoder").presentation_types.Cell = if (cramped) &long_cells else &short_cells;
        const rows = [_]@import("blob_encoder").presentation_types.Row{.{ .cells = cells }};
        const table: model.Table = .{
            .geometry = .{ .width = .{ .unit = .percent, .value = if (cramped) 75 else 43 } },
            .style = .{ .float_side = .right }, .rows = &rows,
        };
        const blocks = [_]model.Block{ .{ .kind = .table, .table = table }, .{ .kind = .paragraph, .spans = &.{.{ .text = "PROSE_OK" }} } };
        const sections = [_]model.Section{
            .{ .level = 2, .title = "Table", .blocks = &blocks },
            .{ .level = 3, .title = "After", .blocks = &.{} },
        };
        const value: model.Entry = .{ .title = "fit", .kind = .language, .language = "English", .language_code = "en", .sections = &sections };
        const captured = try CrossSectionFloatTest.capture(a, value, columns, false, &.{});
        const layout = try floatLayoutAlloc(a, captured.text, columns, captured.poems, captured.events, false);
        try std.testing.expectEqual(@as(usize, @intFromBool(cramped)), layout.unsupported);
        for (layout.rows) |row| try std.testing.expect(terminal.cellWidth(row.bytes) <= columns);
        if (cramped) {
            for (long_cells) |cell| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, layout.text, cell.spans[0].text));
            try std.testing.expect(std.mem.indexOf(u8, layout.text, "Row 1, column 3").? < std.mem.indexOf(u8, layout.text, "PROSE_OK").?);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, layout.text, "Row 1, column") == null);
            var shared_row = false;
            for (layout.rows) |row| if (std.mem.indexOf(u8, row.bytes, "PROSE_OK") != null) {
                shared_row = std.mem.indexOf(u8, row.bytes, "│") != null;
            };
            try std.testing.expect(shared_row);
        }
    }
}

test "terminal float minimum gap keeps wide glyph rows within tiny viewports" {
    terminal.initLocale();
    const a = std.testing.allocator;
    const prefix = "FF\n";
    const text = prefix ++ "猫\n";
    for ([_]usize{ 2, 3 }) |columns| for ([_]@import("blob_encoder").presentation_types.TableFloatSide{ .left, .right }) |side| {
        const events = [_]FlowEvent{
            .{ .kind = .float_grid, .start = 0, .end = prefix.len, .side = side, .table_float = true },
            .{ .kind = .text, .start = prefix.len, .end = text.len },
        };
        const layout = try floatLayoutAlloc(a, text, columns, &.{}, &events, false);
        defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
        try std.testing.expectEqualStrings(text, layout.text);
        for (layout.rows) |row| try std.testing.expect(terminal.cellWidth(row.bytes) <= columns);
        try std.testing.expectEqual(@as(usize, 1), layout.rowForOffset(prefix.len));
    };
}

test "terminal float ending mid prose reflows original Unicode with seeded SGR and origins" {
    terminal.initLocale();
    const a = std.testing.allocator;
    const prefix = "│F0│\n│F1│\n";
    const logical = prefix ++ "\x1b[1;38;2;18;52;86mאב猫é 👩‍💻 אב猫é 👩‍💻 אב猫é 👩‍💻 END_MARK\x1b[0m\n";
    const events = [_]FlowEvent{
        .{ .kind = .float_grid, .start = 0, .end = prefix.len, .side = .right },
        .{ .kind = .text, .start = prefix.len, .end = logical.len },
    };
    const layout = try floatLayoutAlloc(a, logical, 18, &.{}, &events, true);
    defer layout.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
    const plain = try NarrowTableTest.plain(a, layout.text);
    defer a.free(plain);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "END_MARK"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, plain, "猫"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, plain, "👩‍💻"));
    try std.testing.expect(layout.rows.len > 2);
    try std.testing.expect(std.mem.indexOf(u8, layout.rows[2].bytes, "\x1b[38;2;18;52;86m") != null);
    for (layout.rows) |row| try std.testing.expect(terminal.cellWidth(row.bytes) <= 18);
    try std.testing.expectEqual(@as(usize, 0), layout.rowForOffset(prefix.len));
    try std.testing.expect(layout.rowForOffset(logical.len - 8) >= 2);
}

test "terminal float layout allocation failures keep borrowed logical input unchanged" {
    const Case = struct {
        fn run(a: std.mem.Allocator) !void {
            const prefix = "│F│\n";
            const text = prefix ++ "word word word\n";
            const events = [_]FlowEvent{
                .{ .kind = .float_grid, .start = 0, .end = prefix.len, .side = .left },
                .{ .kind = .text, .start = prefix.len, .end = text.len },
            };
            // All output writers inside this call are Writer.Allocating. Its
            // installed drain maps allocation failure to WriteFailed; normalize
            // only that known harness boundary for the allocator-failure sweep.
            const layout = floatLayoutAlloc(a, text, 16, &.{}, &events, true) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
            defer layout.deinit(a);
            try std.testing.expectEqualStrings("│F│\nword word word\n", text);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "terminal float render budget falls back to complete serial body without model changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = CrossSectionFloatTest;
    const sections = try a.dupe(model.Section, F.entry.sections);
    const blocks = try a.dupe(model.Block, sections[0].blocks);
    blocks[0].table.?.caption = &.{.{ .kind = .link, .text = "BUDGET_CAPTION", .target = "caption-target", .trail = "!" }};
    sections[0].blocks = blocks;
    var value = F.entry;
    value.sections = sections;
    const before = try std.json.Stringify.valueAlloc(a, value, .{});
    const captured = try F.capture(a, value, 52, false, &.{});
    const serial = try floatLayoutWithBudgetAlloc(a, captured.text, 52, captured.poems, captured.events, false, 1);
    try std.testing.expectEqual(@as(usize, 1), serial.unsupported);
    // Every line fits: declining placement must preserve exact serial output,
    // including the authored caption/trail and the article/reference remainder.
    try std.testing.expectEqualStrings(captured.text, serial.text);
    for ([_][]const u8{ "BUDGET_CAPTION!", "N_ONE", "N_TWO", "N_TRI", "AHO_A!", "AHO_B", "ADJ_I", "ADJ_L", "AFTER_FLOW", "FOOT_NOTE" }) |marker| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, serial.text, marker));
    const after = try std.json.Stringify.valueAlloc(a, value, .{});
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqualStrings("caption-target", value.sections[0].blocks[0].table.?.caption[0].target);
}


test "generic advisory details preserve plain ANSI body links and distinct abbreviation meaning" {
    const a = std.testing.allocator;
    const spans = [_]model.Span{
        .{ .kind = .link, .text = "label", .target = "Destination", .tooltip = "link advice" },
        .{ .text = " " }, .{ .text = "abbr", .explanation = "expansion B" },
        .{ .text = " clear", .tooltip = "" },
        .{ .kind = .line_break, .tooltip = "line advice" },
        .{ .image = .{ .file = "Diagram.svg", .alt = "  " }, .tooltip = "image advice" },
        .{ .image = .{ .file = "Empty.svg", .tooltip = "" }, .tooltip = "blocked ancestor" },
        .{ .image = .{ .file = "Own.svg", .tooltip = "own image" }, .tooltip = "blocked ancestor" },
        .{ .text = "zero", .font_scale = 0, .tooltip = "zero advice" },
    };
    const entry: model.Entry = .{ .title = "advice", .kind = .citations, .preamble_spans = &spans };
    const plain_spans = try a.dupe(model.Span, &spans); defer a.free(plain_spans);
    for (plain_spans) |*span| span.tooltip = null;
    var plain = entry; plain.preamble_spans = plain_spans;
    var actual: std.Io.Writer.Allocating = .init(a); defer actual.deinit();
    var expected: std.Io.Writer.Allocating = .init(a); defer expected.deinit();
    for ([_]bool{ false, true }) |color| {
        actual.clearRetainingCapacity(); expected.clearRetainingCapacity();
        try entryTextWithDetails(&actual.writer, entry, color, false);
        try entryTextWithDetails(&expected.writer, plain, color, false);
        try std.testing.expectEqualStrings(expected.written(), actual.written());
    }
    var advice = try Advisories.init(a, entry); defer advice.deinit();
    try std.testing.expectEqual(@as(usize, 5), advice.items.items.len);
    try std.testing.expectEqualStrings("label", advice.items.items[0].label);
    try std.testing.expectEqualStrings("link advice", advice.items.items[0].tooltip);
    try std.testing.expectEqualStrings("", advice.items.items[1].label);
    try std.testing.expectEqualStrings("line advice", advice.items.items[1].tooltip);
    try std.testing.expectEqualStrings("Diagram.svg", advice.items.items[2].label);
    try std.testing.expectEqualStrings("image advice", advice.items.items[2].tooltip);
    try std.testing.expectEqualStrings("Own.svg", advice.items.items[3].label);
    try std.testing.expectEqualStrings("own image", advice.items.items[3].tooltip);
    try std.testing.expectEqualStrings("zero advice", advice.items.items[4].tooltip);
    var abbreviation = try Abbreviations.init(a, entry); defer abbreviation.deinit();
    try std.testing.expectEqual(@as(usize, 1), abbreviation.items.items.len);
    try std.testing.expectEqualStrings("expansion B", abbreviation.items.items[0].explanation);
    actual.clearRetainingCapacity(); try entryText(&actual.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), "\nAbbreviations\nabbr: expansion B\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), "\nText details\nlabel: link advice\nline advice\nDiagram.svg: image advice\nOwn.svg: own image\nzero: zero advice\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), "blocked ancestor") == null);
    actual.clearRetainingCapacity(); _ = try entryTextFolded(&actual, entry, false, .{ .details = false }, &.{}, 0);
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), "d: text details") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual.written(), "link advice") == null);
    try std.testing.expectEqualStrings("Destination", spans[0].target);
    const own_only = [_]model.Span{.{ .image = .{ .file = "Own.svg", .tooltip = "own image" } }};
    const own_entry: model.Entry = .{ .title = "own image", .kind = .citations, .preamble_spans = &own_only };
    try std.testing.expect(entryHasAdvisories(own_entry));
}

test "tooltip only heading companions render once and advisory traversal keeps nested scopes" {
    const a = std.testing.allocator;
    const heading = [_]model.Span{.{ .text = "Noun", .tooltip = "" }};
    const body = [_]model.Span{.{ .text = "Body." }};
    const normal_blocks = [_]model.Block{.{ .kind = .paragraph, .spans = &body }};
    const rich_blocks = [_]model.Block{.{ .kind = .heading, .level = 3, .spans = &heading }, .{ .kind = .paragraph, .spans = &body }};
    const normal_sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &normal_blocks }};
    const rich_sections = [_]model.Section{.{ .level = 3, .title = "Noun", .blocks = &rich_blocks }};
    const entry: model.Entry = .{ .title = "entry", .kind = .language, .language = "English", .sections = &rich_sections };
    var normal = entry; normal.sections = &normal_sections;
    try std.testing.expect(sectionHeadingCompanion(rich_sections[0]) != null);
    var actual: std.Io.Writer.Allocating = .init(a); defer actual.deinit();
    var expected: std.Io.Writer.Allocating = .init(a); defer expected.deinit();
    try entryText(&actual.writer, entry, false); try entryText(&expected.writer, normal, false);
    try std.testing.expectEqualStrings(expected.written(), actual.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, actual.written(), "Noun"));
    const advice_span = [_]model.Span{.{ .kind = .link, .text = "cell", .target = "Cell", .tooltip = "nested advice" }};
    const child_blocks = [_]model.Block{.{ .kind = .paragraph, .spans = &advice_span }};
    const rows = [_]@import("blob_encoder").presentation_types.Row{.{ .cells = &.{.{ .blocks = &child_blocks }} }};
    const tables = [_]model.Block{.{ .kind = .table, .table = .{ .rows = &rows } }};
    const refs = [_]model.Reference{.{ .number = 1, .group_number = 1, .blocks = &tables }};
    var nested = entry; nested.references = &refs;
    var advice = try Advisories.init(a, nested); defer advice.deinit();
    try std.testing.expectEqual(@as(usize, 1), advice.items.items.len);
    try std.testing.expectEqualStrings("cell", advice.items.items[0].label);
    try std.testing.expectEqualStrings("nested advice", advice.items.items[0].tooltip);
    try std.testing.expect(entryHasAdvisories(nested));
    actual.clearRetainingCapacity(); try advice.write(&actual.writer);
    try std.testing.expectEqualStrings("\nText details\ncell: nested advice\n", actual.written());
}


test "generic advisory details clean every owned label allocation failure" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            const values = [_]model.Span{
                .{ .kind = .link, .text = "word", .target = "Word", .tooltip = "one" },
                .{ .text = " " }, .{ .kind = .line_break, .tooltip = "two" },
                .{ .image = .{ .file = "Picture.svg" }, .tooltip = "three" },
            };
            const entry: model.Entry = .{ .title = "advice allocation", .kind = .citations, .preamble_spans = &values };
            var advice = try Advisories.init(a, entry); defer advice.deinit();
            try std.testing.expectEqual(@as(usize, 3), advice.items.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

// Source-only J figure controls. An older H model must report these skipped,
// never earn figure qualification merely by compiling the compatibility helper.
const FigureOutputTest = struct {
    fn block(kind: @FieldType(model.Block, "kind")) model.Block {
        const T = @import("blob_encoder").presentation_types;
        const edges = T.StyleEdges.all(.{ .unit = .px, .value = 0 });
        return .{ .kind = kind, .figure = .{
            .caption = &.{.{ .kind = .link, .text = "Caption", .target = "Caption target", .bold = true,
                .explanation = "Caption expansion", .tooltip = "Caption advice" }},
            .content = .{ .image = .{ .span = .{ .kind = .link, .target = "File:Map.svg", .tooltip = "Image advice", .image = .{
                .file = "Map.svg", .width_px = 400, .alt = "Map", .border = true, .map = .{
                    .regions = &.{.{ .shape = .rectangle, .coordinates = &.{ 0, 0, 400, 200 },
                        .action = .{ .kind = .internal, .target = "Region target", .target_fragment = "Part", .label = "Region label" } }},
                    .default_action = .{ .kind = .external, .target = "https://example.invalid/default", .label = "Default label" },
                    .description = .bottom_right,
                },
            } }, .sizing = .requested_fit } },
            .format = .thumbnail,  .placement = .float_right, .clear = .right,
            .margins = edges, .image_insets = edges, .caption_padding = edges,
            .caption_font_scale = 0.884, .caption_line_height = .{ .unit = .em, .value = 1.2376 },
            .frame_background = .{ .kind = .native_theme }, .frame_border = .{ .kind = .none },
            .image_background = .{ .kind = .transparent }, .image_border = .{ .kind = .none },
            .caption_foreground = .{ .kind = .native_theme }, .caption_background = .{ .kind = .transparent },
        } };
    }
    fn entry() model.Entry {
        return comptime fixture: {
        var numbered = block(.list_item);
        numbered.depth = 2; numbered.list_path = "*#"; numbered.number = "7";
        numbered.figure.?.content.image.span.image.?.width_px = 200;
        break :fixture .{ .title = "Figure", .kind = .language, .language = "Unclassified", .sections = &.{.{ .level = 3, .title = "Body", .blocks = &.{
            block(.paragraph),
            .{ .kind = .paragraph, .spans = &.{
                .{ .kind = .link, .text = "Region fallback", .target = "Region target", .target_fragment = "Part" },
                .{ .kind = .text, .text = " / " },
                .{ .kind = .external_link, .text = "Default fallback", .target = "https://example.invalid/default" },
            } },
            .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{.{ .blocks = &.{numbered} }} }} } },
        } }}, .references = &.{.{ .kind = .fragment, .number = 1, .group_number = null, .blocks = &.{block(.paragraph)} }},
            .media = &.{.{ .file = "Map.svg", .kind = .image, .caption = "Map" }} };
        };
    }
};

test "figure logical body keeps image caption order and list marker outside once" {
    if (comptime @hasField(model.Block, "figure")) {
        const a = std.testing.allocator;
        var value = FigureOutputTest.block(.paragraph);
        const before = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(before);
        for ([_]bool{ false, true }) |color| {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try blocksText(&out.writer, &.{value}, color);
            const plain = try NarrowTableTest.plain(a, out.written());
            defer a.free(plain);
            try std.testing.expectEqualStrings("[image: Map] Caption\n\n", plain);
            if (color) try std.testing.expect(OrderedCellOutputTest.boldAt(out.written(), std.mem.indexOf(u8, out.written(), "Caption").?));
            out.clearRetainingCapacity();
            value.kind = .list_item; value.depth = 2; value.list_path = "*#"; value.number = "7";
            try blocksTextInContext(&out.writer, &.{value}, color, null, .{ .columns = 80 });
            const numbered = try NarrowTableTest.plain(a, out.written());
            defer a.free(numbered);
            try std.testing.expectEqualStrings("    7. [image: Map] Caption\n", numbered);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, numbered, "7. "));
            value = FigureOutputTest.block(.paragraph);
        }
        var captionless = value; captionless.figure.?.caption = &.{};
        var empty: std.Io.Writer.Allocating = .init(a); defer empty.deinit();
        try blocksText(&empty.writer, &.{captionless}, false);
        try std.testing.expectEqualStrings("[image: Map]\n\n", empty.written());
        // Caption alignment is not placement for the whole image/list item.
        value.text_align = .right;
        empty.clearRetainingCapacity();
        try blocksTextInContext(&empty.writer, &.{value}, false, null, .{ .columns = 80 });
        try std.testing.expectEqualStrings("[image: Map] Caption\n\n", empty.written());
        value.text_align = null;
        // Physical figure paint is preserved as data, not invented ANSI frame
        // geometry. Both explicit no-paint and solid/RGB tags remain unchanged.
        var painted = value;
        painted.figure.?.frame_background = .{ .kind = .rgb, .value = "#ffeecc" };
        painted.figure.?.frame_border = .{ .kind = .solid, .width = .{ .unit = .px, .value = 2 }, .color = .{ .kind = .transparent } };
        const paint_before = try std.json.Stringify.valueAlloc(a, painted, .{}); defer a.free(paint_before);
        empty.clearRetainingCapacity();
        try blocksText(&empty.writer, &.{painted}, false);
        try std.testing.expectEqualStrings("[image: Map] Caption\n\n", empty.written());
        const paint_after = try std.json.Stringify.valueAlloc(a, painted, .{}); defer a.free(paint_after);
        try std.testing.expectEqualStrings(paint_before, paint_after);
        const after = try std.json.Stringify.valueAlloc(a, value, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        try std.testing.expect(value.figure.?.content.image.span.image.?.border);
        try std.testing.expect(value.figure.?.image_border.kind == .none);
        try std.testing.expect(value.figure.?.image_background.kind == .transparent);
        try std.testing.expectEqualStrings("Region target", value.figure.?.content.image.span.image.?.map.?.regions[0].action.target);
        try std.testing.expectEqualStrings("https://example.invalid/default", value.figure.?.content.image.span.image.?.map.?.default_action.?.target);
        try std.testing.expectEqualSlices(f64, &.{ 0, 0, 400, 200 }, value.figure.?.content.image.span.image.?.map.?.regions[0].coordinates);
    } else return error.SkipZigTest;
}

test "figure recursive visitors keep real actions details and media ownership once" {
    if (comptime @hasField(model.Block, "figure")) {
        const a = std.testing.allocator;
        const value = FigureOutputTest.entry();
        const before = try std.json.Stringify.valueAlloc(a, value, .{}); defer a.free(before);
        const Links = struct {
            count: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                const expected = [_][]const u8{ "File:Map.svg", "Caption target", "Region target", "https://example.invalid/default", "File:Map.svg", "Caption target", "File:Map.svg", "Caption target" };
                for (values) |span| if (span.kind == .link or span.kind == .external_link) {
                    try std.testing.expect(self.count < expected.len);
                    try std.testing.expectEqualStrings(expected[self.count], span.target);
                    self.count += 1;
                };
                return false;
            }
        };
        var links: Links = .{}; _ = try visitEntrySpanLists(value, &links);
        try std.testing.expectEqual(@as(usize, 8), links.count);
        var abbreviations = try Abbreviations.init(a, value); defer abbreviations.deinit();
        try std.testing.expectEqual(@as(usize, 1), abbreviations.items.items.len);
        try std.testing.expectEqualStrings("Caption expansion", abbreviations.items.items[0].explanation);
        var advice = try Advisories.init(a, value); defer advice.deinit();
        try std.testing.expectEqual(@as(usize, 2), advice.items.items.len);
        try std.testing.expectEqualStrings("Image advice", advice.items.items[0].tooltip);
        try std.testing.expectEqualStrings("Caption advice", advice.items.items[1].tooltip);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        var captions = try VisibleMediaCaptions.init(arena.allocator(), value.media, true);
        try captions.observeBlocks(value.sections[0].blocks);
        try std.testing.expect(captions.inline_seen[0] and captions.seen[0]);
        var rendered: std.Io.Writer.Allocating = .init(a); defer rendered.deinit();
        try entryText(&rendered.writer, value, false);
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, rendered.written(), "[image: Map]"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.written(), "Map.svg"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.written(), "Region fallback"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.written(), "Default fallback"));
        var image_only = FigureOutputTest.block(.paragraph); image_only.figure.?.caption = &.{};
        const image_entry: model.Entry = .{ .title = "Image advice", .kind = .language, .sections = &.{.{ .level = 3, .title = "Body", .blocks = &.{image_only} }} };
        try std.testing.expect(entryHasAdvisories(image_entry));
        const after = try std.json.Stringify.valueAlloc(a, value, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    } else return error.SkipZigTest;
}

test "figure detail labels clean every owned allocation failure" {
    if (comptime @hasField(model.Block, "figure")) {
        const Routine = struct {
            fn run(a: std.mem.Allocator) !void {
                const value = FigureOutputTest.entry();
                var abbreviations = try Abbreviations.init(a, value); defer abbreviations.deinit();
                var advice = try Advisories.init(a, value); defer advice.deinit();
                try std.testing.expectEqual(@as(usize, 1), abbreviations.items.items.len);
                try std.testing.expectEqual(@as(usize, 2), advice.items.items.len);
            }
        };
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Routine.run, .{});
    } else return error.SkipZigTest;
}

test "figure caption ANSI inherits RGB paint while child overrides and logical text stay intact" {
    if (comptime @hasField(model.Block, "figure")) {
        const a = std.testing.allocator;
        const T = @import("blob_encoder").presentation_types;
        const inherited = [3]u8{ 119, 136, 153 };
        const following: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .text = "Following body" }} };
        const Render = struct {
            fn run(allocator: std.mem.Allocator, block: model.Block, tail: model.Block, color: bool) ![]u8 {
                var out: std.Io.Writer.Allocating = .init(allocator); defer out.deinit();
                try blocksTextInContext(&out.writer, &.{ block, tail }, color, null,
                    .{ .cell_style = .{ .background = .{ 119, 136, 153 } } });
                return allocator.dupe(u8, out.written());
            }
        };
        var value = FigureOutputTest.block(.paragraph);
        value.figure.?.caption = &.{
            .{ .kind = .link, .text = "Fallback   spacing ", .target = "Paint target" },
            .{ .text = "Child foreground ", .foreground = "#cc0000" },
            .{ .text = "Child background", .background = "#000000" },
            .{ .kind = .line_break, .trail = "Break   trail" },
        };
        value.figure.?.caption_foreground = .{ .kind = .rgb, .value = "#123456" };
        const Case = struct { caption: T.FigureColor, frame: T.FigureColor, expected: ?[3]u8 };
        const cases = [_]Case{
            .{ .caption = .{ .kind = .rgb, .value = "#ffeecc" }, .frame = .{ .kind = .rgb, .value = "#334455" }, .expected = .{ 255, 238, 204 } },
            .{ .caption = .{ .kind = .transparent }, .frame = .{ .kind = .rgb, .value = "#334455" }, .expected = .{ 51, 68, 85 } },
            .{ .caption = .{ .kind = .transparent }, .frame = .{ .kind = .transparent }, .expected = inherited },
            .{ .caption = .{ .kind = .native_theme }, .frame = .{ .kind = .rgb, .value = "#334455" }, .expected = null },
            .{ .caption = .{ .kind = .transparent }, .frame = .{ .kind = .native_theme }, .expected = null },
        };
        var old_body: std.Io.Writer.Allocating = .init(a); defer old_body.deinit();
        try blocksTextInContext(&old_body.writer, &.{following}, true, null, .{ .cell_style = .{ .background = inherited } });
        const expected_following = TypedColorOutputTest.at(old_body.written(), std.mem.indexOf(u8, old_body.written(), "Following").?);
        var old_image: std.Io.Writer.Allocating = .init(a); defer old_image.deinit();
        try spansTextDisplayOnBackground(&old_image.writer, &.{value.figure.?.content.image.span}, true, null, false, inherited, false);
        const expected_image = TypedColorOutputTest.at(old_image.written(), std.mem.indexOf(u8, old_image.written(), "[image").?);
        for (cases) |case| {
            value.figure.?.caption_background = case.caption; value.figure.?.frame_background = case.frame;
            const before = try std.json.Stringify.valueAlloc(a, value, .{}); defer a.free(before);
            const plain = try Render.run(a, value, following, false); defer a.free(plain);
            const ansi = try Render.run(a, value, following, true); defer a.free(ansi);
            const ansi_plain = try NarrowTableTest.plain(a, ansi); defer a.free(ansi_plain);
            try std.testing.expectEqualStrings(plain, ansi_plain);
            try std.testing.expect(std.mem.indexOf(u8, plain, "Fallback spacing") != null);
            try std.testing.expect(std.mem.indexOf(u8, plain, "Break trail") != null);
            const at = struct {
                fn text(bytes: []const u8, needle: []const u8) TypedColorOutputTest.Colors {
                    return TypedColorOutputTest.at(bytes, std.mem.indexOf(u8, bytes, needle).?);
                }
            }.text;
            const fallback = at(ansi, "Fallback");
            const child_foreground = at(ansi, "Child foreground");
            const child_background = at(ansi, "Child background");
            const trail = at(ansi, "Break");
            try std.testing.expectEqual(@as(?[3]u8, .{ 18, 52, 86 }), fallback.foreground);
            try std.testing.expectEqual(case.expected, fallback.background);
            try std.testing.expectEqual(@as(?[3]u8, .{ 204, 0, 0 }), child_foreground.foreground);
            try std.testing.expectEqual(case.expected, child_foreground.background);
            try std.testing.expectEqual(@as(?[3]u8, .{ 18, 52, 86 }), child_background.foreground);
            try std.testing.expectEqual(@as(?[3]u8, .{ 0, 0, 0 }), child_background.background);
            try std.testing.expectEqualDeep(fallback, trail);
            try std.testing.expectEqualDeep(expected_image, at(ansi, "[image"));
            try std.testing.expectEqualDeep(expected_following, at(ansi, "Following"));
            const after = try std.json.Stringify.valueAlloc(a, value, .{}); defer a.free(after);
            try std.testing.expectEqualStrings(before, after);
        }
        // Native-theme uses the default terminal palette, not frame/inherited
        // author RGB. Transparent ink has no terminal alpha simulation claim.
        for ([_]T.FigureColor{ .{ .kind = .native_theme }, .{ .kind = .transparent } }) |foreground| {
            value.figure.?.caption_foreground = foreground;
            value.figure.?.caption_background = .{ .kind = .native_theme };
            value.figure.?.frame_background = .{ .kind = .rgb, .value = "#334455" };
            const plain = try Render.run(a, value, following, false); defer a.free(plain);
            const ansi = try Render.run(a, value, following, true); defer a.free(ansi);
            const ansi_plain = try NarrowTableTest.plain(a, ansi); defer a.free(ansi_plain);
            try std.testing.expectEqualStrings(plain, ansi_plain);
            const fallback = TypedColorOutputTest.at(ansi, std.mem.indexOf(u8, ansi, "Fallback").?);
            try std.testing.expect(fallback.foreground == null and fallback.background == null);
            const child = TypedColorOutputTest.at(ansi, std.mem.indexOf(u8, ansi, "Child foreground").?);
            try std.testing.expectEqual(@as(?[3]u8, .{ 204, 0, 0 }), child.foreground);
        }
    } else return error.SkipZigTest;
}

// Revised J content ownership controls. These are source-authored, not executed.
test "figure flow keeps anonymous inline figure suffix and parent marker once" {
    if (comptime @hasField(model.Block, "flow")) {
        const a = std.testing.allocator;
        const figure = FigureOutputTest.block(.paragraph).figure.?;
        const parts = [_]@import("blob_encoder").presentation_types.FlowPart{
            .{ .kind = .@"inline", .spans = &.{.{ .text = "Before  " }} },
            .{ .kind = .@"inline", .spans = &.{.{ .text = " prefix " }} },
            .{ .kind = .figure, .figure = figure },
            .{ .kind = .@"inline", .spans = &.{.{ .text = " suffix" }} },
        };
        var owner: model.Block = .{ .kind = .paragraph, .flow = &parts };
        const before = try std.json.Stringify.valueAlloc(a, owner, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
            try blocksText(&out.writer, &.{owner}, color);
            const plain = try NarrowTableTest.plain(a, out.written()); defer a.free(plain);
            try std.testing.expectEqualStrings("Before prefix [image: Map] Caption suffix\n\n", plain);
            owner.kind = .list_item; owner.number = "4"; owner.list_path = "#";
            out.clearRetainingCapacity(); try blocksText(&out.writer, &.{owner}, color);
            const listed = try NarrowTableTest.plain(a, out.written()); defer a.free(listed);
            try std.testing.expectEqualStrings("4. Before   prefix [image: Map] Caption suffix\n", listed);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed, "4. "));
            owner.kind = .paragraph; owner.number = ""; owner.list_path = "";
        }
        var spaced_figure = figure;
        spaced_figure.caption = &.{.{ .text = "Caption   spacing", .trail = "   trail" }};
        const spaced_owner: model.Block = .{ .kind = .paragraph, .flow = &.{
            .{ .kind = .@"inline", .spans = &.{.{ .text = "Before " }} },
            .{ .kind = .figure, .figure = spaced_figure },
            .{ .kind = .@"inline", .spans = &.{.{ .text = " suffix" }} },
        } };
        for ([_]bool{false, true}) |color| {
            var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
            try blocksText(&out.writer, &.{spaced_owner}, color);
            const plain = try NarrowTableTest.plain(a, out.written()); defer a.free(plain);
            try std.testing.expectEqualStrings("Before [image: Map] Caption spacing trail suffix\n\n", plain);
        }
        const after = try std.json.Stringify.valueAlloc(a, owner, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    } else return error.SkipZigTest;
}

test "figure rich captions tables references and flow visit real spans once in order" {
    if (comptime @hasField(model.Block, "flow")) {
        const a = std.testing.allocator;
        const fixture: model.Entry = comptime make: {
            var nested = FigureOutputTest.block(.paragraph).figure.?;
            nested.content.image.span.image.?.alt = "Inner";
            nested.content.image.span.target = "Inner file";
            nested.content.image.span.tooltip = null;
            nested.caption = &.{.{ .kind = .link, .text = "Inner caption", .target = "Inner caption target", .tooltip = "Inner advice" }};
            var outer = FigureOutputTest.block(.paragraph).figure.?;
            outer.caption = &.{};
            outer.caption_foreground = .{ .kind = .rgb, .value = "#123456" };
            outer.caption_background = .{ .kind = .rgb, .value = "#ffeecc" };
            outer.caption_blocks = &.{
                .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "Rich first", .target = "Rich target", .explanation = "Rich expansion" }} },
                .{ .kind = .table, .table = .{ .caption_blocks = &.{.{ .kind = .paragraph, .flow = &.{
                    .{ .kind = .@"inline", .spans = &.{.{ .kind = .link, .text = "Table caption", .target = "Table caption target", .tooltip = "Table advice" }} },
                    .{ .kind = .@"inline", .spans = &.{.{ .text = " child paint", .foreground = "#cc0000", .background = "#000000" }} },
                } }}, .rows = &.{.{ .cells = &.{.{ .blocks = &.{.{ .kind = .paragraph, .flow = &.{.{ .kind = .figure, .figure = nested }} }} }} }} } },
                .{ .kind = .paragraph, .spans = &.{.{ .text = "Rich last" }} },
            };
            break :make .{ .title = "Rich fixture", .kind = .language, .sections = &.{.{ .level = 3, .title = "Body", .blocks = &.{.{ .kind = .paragraph, .flow = &.{.{ .kind = .figure, .figure = outer }, .{ .kind = .@"inline", .spans = &.{.{ .kind = .link, .text = " suffix", .target = "Suffix target" }} }} }} }}, .references = &.{.{ .number = 1, .group_number = 1, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "Reference", .target = "Reference target" }} }} }}, .media = &.{.{ .file = "Map.svg", .kind = .image, .caption = "Map" }} };
        };
        const before = try std.json.Stringify.valueAlloc(a, fixture, .{}); defer a.free(before);
        const Links = struct {
            count: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                const expected = [_][]const u8{ "File:Map.svg", "Rich target", "Table caption target", "Inner file", "Inner caption target", "Suffix target", "Reference target" };
                for (values) |span| if (span.kind == .link or span.kind == .external_link) {
                    try std.testing.expect(self.count < expected.len);
                    try std.testing.expectEqualStrings(expected[self.count], span.target);
                    self.count += 1;
                };
                return false;
            }
        };
        var links: Links = .{}; _ = try visitEntrySpanLists(fixture, &links);
        try std.testing.expectEqual(@as(usize, 7), links.count);
        var advice = try Advisories.init(a, fixture); defer advice.deinit();
        try std.testing.expectEqual(@as(usize, 3), advice.items.items.len);
        var abbreviations = try Abbreviations.init(a, fixture); defer abbreviations.deinit();
        try std.testing.expectEqual(@as(usize, 1), abbreviations.items.items.len);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        var media = try VisibleMediaCaptions.init(arena.allocator(), fixture.media, true);
        try media.observeBlocks(fixture.sections[0].blocks);
        try std.testing.expect(media.inline_seen[0]);
        var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
        var ansi: std.Io.Writer.Allocating = .init(a); defer ansi.deinit();
        try blocksText(&plain.writer, fixture.sections[0].blocks, false);
        try blocksText(&ansi.writer, fixture.sections[0].blocks, true);
        const stripped = try NarrowTableTest.plain(a, ansi.written()); defer a.free(stripped);
        try std.testing.expectEqualStrings(plain.written(), stripped);
        for ([_][]const u8{ "[image: Map]", "Rich first", "Table caption", "[image: Inner]", "Inner caption", "Rich last suffix" }) |needle|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), needle));
        try std.testing.expect(std.mem.indexOf(u8, plain.written(), "Rich first").? < std.mem.indexOf(u8, plain.written(), "Table caption").?);
        try std.testing.expect(std.mem.indexOf(u8, plain.written(), "Table caption").? < std.mem.indexOf(u8, plain.written(), "[image: Inner]").?);
        const first_color = TypedColorOutputTest.at(ansi.written(), std.mem.indexOf(u8, ansi.written(), "Rich first").?);
        try std.testing.expectEqual(@as(?[3]u8, .{18,52,86}), first_color.foreground);
        try std.testing.expectEqual(@as(?[3]u8, .{255,238,204}), first_color.background);
        const table_color = TypedColorOutputTest.at(ansi.written(), std.mem.indexOf(u8, ansi.written(), "Table caption").?);
        try std.testing.expectEqual(@as(?[3]u8, .{18,52,86}), table_color.foreground);
        try std.testing.expectEqual(@as(?[3]u8, .{255,238,204}), table_color.background);
        const child_color = TypedColorOutputTest.at(ansi.written(), std.mem.indexOf(u8, ansi.written(), "child paint").?);
        try std.testing.expectEqual(@as(?[3]u8, .{204,0,0}), child_color.foreground);
        try std.testing.expectEqual(@as(?[3]u8, .{0,0,0}), child_color.background);
        const after = try std.json.Stringify.valueAlloc(a, fixture, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    } else return error.SkipZigTest;
}

test "figure authoritative empty rich captions have no flat duplicate or added gap" {
    if (comptime @hasField(model.Block, "flow")) {
        const a = std.testing.allocator;
        var value = FigureOutputTest.block(.paragraph);
        value.figure.?.caption = &.{}; value.figure.?.caption_blocks = &.{};
        const owner: model.Block = .{ .kind = .paragraph, .flow = &.{
            .{ .kind = .@"inline", .spans = &.{.{ .text = "A" }} },
            .{ .kind = .figure, .figure = value.figure },
            .{ .kind = .@"inline", .spans = &.{.{ .text = "B" }} },
        } };
        var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
        try blocksText(&out.writer, &.{owner}, false);
        try std.testing.expectEqualStrings("A[image: Map]B\n\n", out.written());
        const empty_table: model.Table = .{ .caption_blocks = &.{}, .rows = &.{} };
        out.clearRetainingCapacity(); try tableTextWidth(&out.writer, empty_table, false, null, null);
        try std.testing.expectEqualStrings("\n", out.written());
        value.figure.?.caption = &.{.{ .text = "invalid duplicate" }};
        try std.testing.expectError(error.InvalidPresentation, blocksText(&out.writer, &.{value}, false));
    } else return error.SkipZigTest;
}

// Compiled scope tests exercise the terminal's logical image/caption projection,
// not native float geometry or an unobserved terminal bidi implementation.
test "compiled bidi scopes enclose complete logical figures without marker or language labels" {
    if (comptime @hasField(model.Block, "flow")) {
        const T = @import("blob_encoder").presentation_types;
        if (comptime !@hasField(T.FlowPart, "scope")) return error.SkipZigTest;
        const a = std.testing.allocator;
        for ([_]?[]const u8{ null, "", "he" }) |language| for ([_]T.BidiResolvedDirection{ .ltr, .rtl }) |direction| for ([_]T.BidiMode{ .isolate, .isolate_override }) |mode| {
            const scope: T.BidiScope = .{ .mode = mode, .authored_direction = if (mode == .isolate) .auto else if (direction == .ltr) .ltr else .rtl,
                .resolved_direction = direction, .language = language, .parts = &.{
                    .{ .kind = .@"inline", .spans = &.{.{ .text = "A" }} },
                    .{ .kind = .figure, .figure = FigureOutputTest.block(.paragraph).figure },
                    .{ .kind = .@"inline", .spans = &.{.{ .text = "Z" }} },
                } };
            const owner: model.Block = .{ .kind = .list_item, .number = "9", .list_path = "#", .flow = &.{.{ .kind = .scope, .scope = scope }} };
            const before = try std.json.Stringify.valueAlloc(a, owner, .{}); defer a.free(before);
            for ([_]bool{false, true}) |color| {
                var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
                try blocksText(&out.writer, &.{owner}, color);
                const plain = try NarrowTableTest.plain(a, out.written()); defer a.free(plain);
                const prefix = if (direction == .ltr) "\u{2066}" else "\u{2067}";
                const override = if (mode == .isolate) "" else if (direction == .ltr) "\u{202d}" else "\u{202e}";
                const close_override = if (mode == .isolate) "" else "\u{202c}";
                const expected = try std.fmt.allocPrint(a,"9. {s}{s}A[image: Map] CaptionZ{s}{s}\n",.{prefix,override,close_override,"\u{2069}"}); defer a.free(expected);
                try std.testing.expectEqualStrings(expected, plain);
                try std.testing.expectEqual(@as(usize,1), std.mem.count(u8,plain,"9. "));
            }
            const after = try std.json.Stringify.valueAlloc(a, owner, .{}); defer a.free(after);
            try std.testing.expectEqualStrings(before,after);
            const parsed = try std.json.parseFromSlice(model.Block,a,before,.{}); defer parsed.deinit();
            try std.testing.expectEqualDeep(language,parsed.value.flow.?[0].scope.?.language);
        };
    } else return error.SkipZigTest;
}

test "scope nesting preserves whitespace scripts authored controls and recursive figure details once" {
    if (comptime @hasField(model.Block, "flow")) {
        const T = @import("blob_encoder").presentation_types;
        if (comptime !@hasField(T.FlowPart, "scope")) return error.SkipZigTest;
        const a = std.testing.allocator;
        const entry: model.Entry = comptime fixture: {
            var figure = FigureOutputTest.block(.paragraph).figure.?;
            figure.caption = &.{};
            figure.caption_blocks = &.{.{ .kind = .paragraph, .flow = &.{.{ .kind = .scope, .scope = .{
                .mode = .isolate, .resolved_direction = .rtl, .language = "", .parts = &.{.{ .kind = .@"inline", .spans = &.{.{ .kind = .link, .text = "Caption", .target = "Caption target", .explanation = "Caption expansion", .tooltip = "Caption advice" }} }},
            } }} }};
            break :fixture .{ .title = "Scoped", .kind = .language, .sections = &.{.{ .level = 3, .title = "Body", .blocks = &.{.{ .kind = .paragraph, .flow = &.{
                .{ .kind = .@"inline", .spans = &.{.{ .text = "Before " }} },
                .{ .kind = .scope, .scope = .{ .mode = .isolate, .authored_direction = .auto, .resolved_direction = .ltr, .parts = &.{
                    .{ .kind = .@"inline", .spans = &.{.{ .text = "  A", .superscript = true }} },
                    .{ .kind = .scope, .scope = .{ .mode = .isolate, .resolved_direction = .rtl, .language = "he", .parts = &.{.{ .kind = .@"inline", .spans = &.{.{ .text = "B", .superscript = true }} }} } },
                    .{ .kind = .figure, .figure = figure },
                    .{ .kind = .@"inline", .spans = &.{.{ .text = " authored\u{202e}" }} },
                } } },
                .{ .kind = .@"inline", .spans = &.{.{ .text = " after" }} },
            } }} }}, .references = &.{.{ .number = 1, .group_number = 1, .blocks = &.{.{ .kind = .table, .table = .{ .caption_blocks = &.{.{ .kind = .paragraph, .flow = &.{.{ .kind = .scope, .scope = .{ .mode = .isolate, .resolved_direction = .ltr, .parts = &.{.{ .kind = .@"inline", .spans = &.{.{ .kind = .link, .text = "Reference", .target = "Reference target" }} }} } }} }}, .rows = &.{} } }} }}, .media = &.{.{ .file = "Map.svg", .kind = .image, .caption = "Map" }} };
        };
        const before = try std.json.Stringify.valueAlloc(a,entry,.{}); defer a.free(before);
        const Links = struct {
            count: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                const expected = [_][]const u8{"File:Map.svg","Caption target","Reference target"};
                for (values) |span| if (span.kind == .link) { try std.testing.expect(self.count < expected.len); try std.testing.expectEqualStrings(expected[self.count],span.target); self.count += 1; };
                return false;
            }
        };
        var links: Links = .{}; _ = try visitEntrySpanLists(entry,&links); try std.testing.expectEqual(@as(usize,3),links.count);
        var advice = try Advisories.init(a,entry); defer advice.deinit(); try std.testing.expectEqual(@as(usize,2),advice.items.items.len);
        var abbreviations = try Abbreviations.init(a,entry); defer abbreviations.deinit(); try std.testing.expectEqual(@as(usize,1),abbreviations.items.items.len);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        var media = try VisibleMediaCaptions.init(arena.allocator(),entry.media,true); try media.observeBlocks(entry.sections[0].blocks); try std.testing.expect(media.inline_seen[0]);
        var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
        try blocksText(&out.writer,entry.sections[0].blocks,false);
        try std.testing.expectEqualStrings("Before \u{2066}^A\u{2067}B\u{2069}[image: Map] \u{2067}Caption\u{2069} authored\\u{202e}\u{2069} after\n\n",out.written());
        const after = try std.json.Stringify.valueAlloc(a,entry,.{}); defer a.free(after); try std.testing.expectEqualStrings(before,after);
    } else return error.SkipZigTest;
}

test "scope content depth carries through figures and rejects invalid inactive payloads" {
    if (comptime @hasField(model.Block, "flow")) {
        const T = @import("blob_encoder").presentation_types;
        if (comptime !@hasField(T.FlowPart, "scope")) return error.SkipZigTest;
        const a = std.testing.allocator;
        var nodes: [16]T.FlowPart = undefined;
        var i: usize = nodes.len;
        while (i != 0) { i -= 1; nodes[i] = .{ .kind = .scope, .scope = .{ .mode = .isolate, .resolved_direction = .ltr, .parts = if (i+1 == nodes.len) &.{} else nodes[i+1..][0..1] } }; }
        const Visitor = struct { fn spans(_: *@This(), _: []const model.Span) !bool { return false; } };
        var visitor: Visitor = .{};
        var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
        const accepted: model.Block = .{ .kind = .paragraph, .flow = nodes[1..2] };
        try blocksText(&out.writer,&.{accepted},false); _ = try visitBlockSpanLists(&.{accepted},&visitor,0);
        const too_deep: model.Block = .{ .kind = .paragraph, .flow = nodes[0..1] };
        try std.testing.expectError(error.InvalidPresentation,blocksText(&out.writer,&.{too_deep},false));
        try std.testing.expectError(error.InvalidPresentation,visitBlockSpanLists(&.{too_deep},&visitor,0));
        var figure = FigureOutputTest.block(.paragraph).figure.?; figure.caption = &.{}; figure.caption_blocks = &.{accepted};
        const through_caption: model.Block = .{ .kind = .paragraph, .figure = figure };
        try std.testing.expectError(error.InvalidPresentation,blocksText(&out.writer,&.{through_caption},false));
        try std.testing.expectError(error.InvalidPresentation,visitBlockSpanLists(&.{through_caption},&visitor,0));
        const bad: model.Block = .{ .kind = .paragraph, .flow = &.{.{ .kind = .scope, .spans = &.{.{ .text = "duplicate" }}, .scope = .{ .mode = .isolate, .resolved_direction = .ltr, .parts = &.{} } }} };
        try std.testing.expectError(error.InvalidPresentation,blocksText(&out.writer,&.{bad},false));
        try std.testing.expectError(error.InvalidPresentation,visitBlockSpanLists(&.{bad},&visitor,0));
    } else return error.SkipZigTest;
}

test "scope paragraph boundaries reopen compiled direction around rich captions and retain poem offsets" {
    if (comptime @hasField(model.Block, "flow")) {
        const T = @import("blob_encoder").presentation_types;
        if (comptime !@hasField(T.FlowPart, "scope")) return error.SkipZigTest;
        const a = std.testing.allocator;
        var figure = FigureOutputTest.block(.paragraph).figure.?;
        figure.caption = &.{}; figure.caption_blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "One" }} },
            .{ .kind = .paragraph, .spans = &.{.{ .text = "Two" }} },
        };
        const owner: model.Block = .{ .kind = .paragraph, .flow = &.{.{ .kind = .scope, .scope = .{
            .mode = .isolate_override, .authored_direction = .rtl, .resolved_direction = .rtl, .parts = &.{
                .{ .kind = .figure, .figure = figure }, .{ .kind = .@"inline", .spans = &.{.{ .text = " suffix" }} },
            },
        } }} };
        var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
        try blocksText(&out.writer,&.{owner},false);
        try std.testing.expectEqualStrings("\u{2067}\u{202e}[image: Map] One\u{202c}\u{2069}\n\u{2067}\u{202e}\u{202c}\u{2069}\n\u{2067}\u{202e}Two suffix\u{202c}\u{2069}\n\n",out.written());
        out.clearRetainingCapacity();
        var metadata: std.ArrayList(terminal.PoemLine) = .empty; defer metadata.deinit(a);
        var projection: PoemProjection = .{ .allocator = a, .frame = &out, .lines = &metadata };
        const poem: model.Block = .{ .kind = .paragraph, .flow = &.{
            .{ .kind = .@"inline", .spans = &.{.{ .text = "prefix " }} },
            .{ .kind = .scope, .scope = .{ .mode = .isolate, .resolved_direction = .ltr, .parts = &.{
                .{ .kind = .@"inline", .spans = &.{
                    .{ .text = "first", .classes = "wikidict-poem wikidict-poem-indent-2" },
                    .{ .kind = .line_break, .classes = "wikidict-poem wikidict-poem-indent-2" },
                    .{ .text = "second", .classes = "wikidict-poem wikidict-poem-indent-2" },
                } },
            } } },
        } };
        try blocksTextInContext(&out.writer,&.{poem},false,&projection,.{});
        try std.testing.expectEqualStrings("prefix \u{2066}first\u{2069}\n\u{2066}second\u{2069}\n\n",out.written());
        try std.testing.expectEqual(@as(usize,2),metadata.items.len);
        try std.testing.expectEqual(@as(usize,0),metadata.items[0].offset);
        try std.testing.expectEqual(@as(usize,7+3),metadata.items[0].lead_bytes);
        try std.testing.expectEqual(@as(usize,7),metadata.items[0].lead_cells);
        try std.testing.expectEqual(std.mem.indexOfScalar(u8,out.written(),'\n').?+1,metadata.items[1].offset);
        try std.testing.expectEqual(@as(usize,3),metadata.items[1].lead_bytes);
        try std.testing.expectEqual(@as(usize,0),metadata.items[1].lead_cells);
        try std.testing.expectEqual(@as(usize,2),metadata.items[0].left);
        try std.testing.expectEqual(@as(usize,2),metadata.items[1].left);
    } else return error.SkipZigTest;
}

test "scope preserves all compiled list roles and discovers rich caption grids for narrow projection" {
    if (comptime @hasField(model.Block, "flow")) {
        const T = @import("blob_encoder").presentation_types;
        if (comptime !@hasField(T.FlowPart, "scope")) return error.SkipZigTest;
        const a = std.testing.allocator;
        for ([_]T.BlockKind{ .list_item, .definition, .example, .quotation, .term, .list_detail, .indent }) |kind| {
            var ordinary: model.Block = .{ .kind = kind, .depth = 1, .list_path = "#:", .number = "3", .spans = &.{.{ .text = "X" }} };
            var old: std.Io.Writer.Allocating = .init(a); defer old.deinit();
            try blocksText(&old.writer,&.{ordinary},false);
            ordinary.spans = &.{}; ordinary.flow = &.{.{ .kind = .scope, .scope = .{ .mode = .isolate, .resolved_direction = .ltr, .parts = &.{.{ .kind = .@"inline", .spans = &.{.{ .text = "X" }} }} } }};
            var scoped: std.Io.Writer.Allocating = .init(a); defer scoped.deinit();
            try blocksText(&scoped.writer,&.{ordinary},false);
            const at = std.mem.indexOf(u8,old.written(),"X").?;
            const expected = try std.fmt.allocPrint(a,"{s}{s}X{s}{s}",.{old.written()[0..at],"\u{2066}","\u{2069}",old.written()[at+1..]}); defer a.free(expected);
            try std.testing.expectEqualStrings(expected,scoped.written());
        }
        var figure = FigureOutputTest.block(.paragraph).figure.?;
        figure.caption = &.{}; figure.caption_blocks = &.{.{ .kind = .table, .table = .{ .geometry = .{ .width = .{ .unit = .percent, .value = 100 } }, .rows = &.{.{ .cells = &.{
            .{ .spans = &.{.{ .text = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron" }} },
            .{ .spans = &.{.{ .text = "tail" }} },
        } }} } }};
        const cell: T.Cell = .{ .blocks = &.{.{ .kind = .paragraph, .flow = &.{.{ .kind = .scope, .scope = .{ .mode = .isolate, .resolved_direction = .ltr, .parts = &.{.{ .kind = .figure, .figure = figure }} } }} }} };
        try std.testing.expect(cellHasTable(cell));
        const table: model.Table = .{ .rows = &.{.{ .cells = &.{cell} }} };
        const before = try std.json.Stringify.valueAlloc(a,table,.{}); defer a.free(before);
        var wide: std.Io.Writer.Allocating = .init(a); defer wide.deinit();
        var narrow: std.Io.Writer.Allocating = .init(a); defer narrow.deinit();
        try tableTextWidth(&wide.writer,table,false,null,null); try tableTextWidth(&narrow.writer,table,false,null,40);
        const Max = struct { fn width(text: []const u8) usize { var lines=std.mem.splitScalar(u8,text,'\n');var result:usize=0;while(lines.next()) |line| result=@max(result,terminal.cellWidth(line));return result; } };
        try std.testing.expect(Max.width(narrow.written()) < Max.width(wide.written()));
        for ([_][]const u8{"[image: Map]","alpha","omicron","tail"}) |needle| try std.testing.expectEqual(@as(usize,1),std.mem.count(u8,narrow.written(),needle));
        const after = try std.json.Stringify.valueAlloc(a,table,.{}); defer a.free(after); try std.testing.expectEqualStrings(before,after);
    } else return error.SkipZigTest;
}

test "definition direct and anonymous figure captions share ordinary whitespace and ANSI policy" {
    if (comptime @hasField(model.Block, "flow")) {
        const a = std.testing.allocator;
        var direct = FigureOutputTest.block(.definition);
        direct.number = "2";
        direct.figure.?.caption = &.{.{ .kind = .link, .text = "Spacing   words", .trail = "   trail", .target = "Caption target" }};
        direct.figure.?.caption_foreground = .{ .kind = .rgb, .value = "#123456" };
        direct.figure.?.caption_background = .{ .kind = .rgb, .value = "#ffeecc" };
        var anonymous = direct; anonymous.figure = null;
        anonymous.flow = &.{.{ .kind = .figure, .figure = direct.figure }};
        const before = try std.json.Stringify.valueAlloc(a,&.{direct,anonymous},.{}); defer a.free(before);
        for ([_]bool{false,true}) |color| {
            var direct_out: std.Io.Writer.Allocating = .init(a); defer direct_out.deinit();
            var flow_out: std.Io.Writer.Allocating = .init(a); defer flow_out.deinit();
            try blocksText(&direct_out.writer,&.{direct},color); try blocksText(&flow_out.writer,&.{anonymous},color);
            try std.testing.expectEqualStrings(direct_out.written(),flow_out.written());
            const plain = try NarrowTableTest.plain(a,direct_out.written()); defer a.free(plain);
            try std.testing.expectEqualStrings("2. [image: Map] Spacing words trail\n",plain);
            if (color) {
                const paint = TypedColorOutputTest.at(direct_out.written(),std.mem.indexOf(u8,direct_out.written(),"Spacing").?);
                try std.testing.expectEqual(@as(?[3]u8,.{18,52,86}),paint.foreground);
                try std.testing.expectEqual(@as(?[3]u8,.{255,238,204}),paint.background);
            }
        }
        const after = try std.json.Stringify.valueAlloc(a,&.{direct,anonymous},.{}); defer a.free(after);
        try std.testing.expectEqualStrings(before,after);
    } else return error.SkipZigTest;
}

test "typed table width suppresses losing legacy terminal request without dropping stored box fields" {
    const T = @import("blob_encoder").presentation_types;
    if (comptime @hasField(T.TableStyle, "width")) {
        const a = std.testing.allocator;
        for ([_]T.StyleWidth{ .{ .unit = .em, .value = 16 }, .{ .unit = .px, .value = 0 }, .{ .unit = .percent, .value = 150 } }) |width| {
            const table: model.Table = .{ .style = .{ .width = width, .padding = T.StyleEdges.all(.{ .unit = .em, .value = 0.16 }), .clear = .none },
                .geometry = .{ .width = .{ .unit = .px, .value = 80 }, .cell_padding = 1, .cell_spacing = 0, .border = 0 },
                .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "body" }} }} }} };
            const before = try std.json.Stringify.valueAlloc(a,table,.{}); defer a.free(before);
            var without_attr = table; without_attr.geometry.?.width = null;
            var legacy_only = table; legacy_only.style = null;
            var conflict_out: std.Io.Writer.Allocating = .init(a); defer conflict_out.deinit();
            var no_attr_out: std.Io.Writer.Allocating = .init(a); defer no_attr_out.deinit();
            var legacy_out: std.Io.Writer.Allocating = .init(a); defer legacy_out.deinit();
            try tableTextWidth(&conflict_out.writer,table,false,null,80);
            try tableTextWidth(&no_attr_out.writer,without_attr,false,null,80);
            try tableTextWidth(&legacy_out.writer,legacy_only,false,null,80);
            try std.testing.expectEqualStrings(no_attr_out.written(),conflict_out.written());
            try std.testing.expect(!std.mem.eql(u8,legacy_out.written(),conflict_out.written()));
            try std.testing.expectEqual(@as(usize,1),std.mem.count(u8,conflict_out.written(),"body"));
            const entry: model.Entry = .{ .title = "Table", .kind = .citations, .sections = &.{.{ .level = 3, .title = "Body", .blocks = &.{.{ .kind = .table, .table = table }} }} };
            var response: std.Io.Writer.Allocating = .init(a); defer response.deinit();
            try json(&response.writer,.{ .operation = .lookup, .query = "Table", .kind = .citations, .language = null, .record_count = 1, .total_matches = 1, .entries = &.{entry} });
            const parsed = try std.json.parseFromSlice(std.json.Value,a,response.written(),.{}); defer parsed.deinit();
            const exported = parsed.value.object.get("entries").?.array.items[0].object.get("sections").?.array.items[0].object.get("blocks").?.array.items[0].object.get("table").?.object;
            const style = exported.get("style").?.object;
            const exported_width = style.get("width").?.object;
            try std.testing.expectEqualStrings(@tagName(width.unit),exported_width.get("unit").?.string);
            const number = switch (exported_width.get("value").?) { .integer => |value| @as(f64,@floatFromInt(value)), .float => |value| value, else => return error.UnexpectedJsonNumber };
            try std.testing.expectEqual(@as(f64,width.value),number);
            try std.testing.expect(style.get("padding") != null);
            try std.testing.expectEqualStrings("none",style.get("clear").?.string);
            try std.testing.expectEqual(@as(i64,80),exported.get("geometry").?.object.get("width").?.object.get("value").?.integer);
            const after = try std.json.Stringify.valueAlloc(a,table,.{}); defer a.free(after);
            try std.testing.expectEqualStrings(before,after);
        }
    } else return error.SkipZigTest;
}

test "compact supplemental text retains the actual PL144 manager body" {
    var parsed = try std.json.parseFromSlice(Response, std.testing.allocator,
        @embedFile("testdata/pl144-manager-results.json"), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.entries.len);
    const entry = parsed.value.entries[0];
    try std.testing.expectEqualStrings("Portal:Jidysz/manager", entry.title);
    try std.testing.expect(entry.kind == .supplemental and entry.language == null);
    try std.testing.expectEqual(@as(usize, 0), entry.organization.lexemes.len);
    try std.testing.expectEqual(@as(usize, 2), entry.sections.len);
    var tables: usize = 0;
    var cells: usize = 0;
    for (entry.sections) |section| for (section.blocks) |block| {
        if (block.table) |table| {
            tables += 1;
            for (table.rows) |row| cells += row.cells.len;
        }
    };
    try std.testing.expectEqual(@as(usize, 2), tables);
    try std.testing.expectEqual(@as(usize, 86), cells);
    var actions: struct {
        count: usize = 0,
        fn spans(self: *@This(), items: []const model.Span) !bool {
            for (items) |span| {
                if (span.kind == .link or span.kind == .external_link) self.count += 1;
            }
            return false;
        }
    } = .{};
    _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 89), actions.count);
    var compact: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer compact.deinit();
    var complete: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer complete.deinit();
    for ([_]bool{ false, true }) |color| {
        compact.clearRetainingCapacity();
        complete.clearRetainingCapacity();
        try entryTextWithDetails(&compact.writer, entry, color, false);
        try entryTextWithDetails(&complete.writer, entry, color, true);
        // This retained document has no catalogue/reference metadata. Its whole
        // detailed body is consequently also the ordinary supplemental body.
        try std.testing.expectEqualStrings(complete.written(), compact.written());
        try std.testing.expect(compact.written().len > @embedFile("testdata/pl144-manager-header-only.txt").len);
        var position: usize = 0;
        for ([_][]const u8{ "struktura", "strona główna", "tłumaczenia interfejsu", "domyślny", "uselang", "Portal:Jidysz/pl/mainpage" }) |text| {
            const found = std.mem.indexOfPos(u8, compact.written(), position, text);
            try std.testing.expect(found != null);
            position = found.? + text.len;
        }
    }
}

test "compact supplemental body preserves preamble and support beside definitions" {
    const sections = [_]model.Section{.{ .level = 2, .title = "Authored heading", .blocks = &.{
        .{ .kind = .paragraph, .spans = &.{.{ .text = "PRIMARY_BODY" }} },
        .{ .kind = .definition, .depth = 1, .list_path = "#", .spans = &.{.{ .text = "DEFINITION_BODY" }} },
    } }};
    var entry: model.Entry = .{ .title = "Document", .kind = .supplemental,
        .preamble_spans = &.{.{ .text = "PRIMARY_PREFACE" }}, .sections = &sections };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |color| {
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, color, false);
        for ([_][]const u8{ "PRIMARY_PREFACE", "Authored heading", "PRIMARY_BODY", "DEFINITION_BODY" }) |text|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), text));
        entry.kind = .language;
        out.clearRetainingCapacity();
        try entryTextWithDetails(&out.writer, entry, color, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "PRIMARY_PREFACE") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "PRIMARY_BODY") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "DEFINITION_BODY"));
        entry.kind = .supplemental;
    }
}

test "container reader traverses nested actions tables references and details once without mutating records" {
    const a = std.testing.allocator;
    const entry: model.Entry = .{ .title = "Boxes", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{.{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "Outer", .target = "Outer target", .explanation = "Expanded outer" }} },
        .{ .kind = .container, .container = .{ .style = .{ .padding = @import("blob_encoder").presentation_types.StyleEdges.all(.{ .unit = .px, .value = 8 }), .width = .{ .length = .{ .unit = .percent, .value = 70 } } }, .blocks = &.{
            .{ .kind = .definition, .spans = &.{.{ .kind = .external_link, .text = "Inner", .target = "https://example.invalid/inner", .tooltip = "Inner advice" }} },
            .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{.{ .blocks = &.{.{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "Cell", .target = "Cell target" }} }} } }} }} }} } },
        } } },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "Following" }} },
    } } }} }}, .references = &.{.{ .number = 1, .group_number = 1, .blocks = &.{.{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "Reference", .target = "Reference target" }} }} } }} }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    const Links = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            const expected = [_][]const u8{ "Outer target", "https://example.invalid/inner", "Cell target", "Reference target" };
            for (values) |span| if (span.kind == .link or span.kind == .external_link) {
                try std.testing.expect(self.count < expected.len);
                try std.testing.expectEqualStrings(expected[self.count], span.target);
                self.count += 1;
            };
            return false;
        }
    };
    var links: Links = .{}; _ = try visitEntrySpanLists(entry, &links);
    try std.testing.expectEqual(@as(usize, 4), links.count);
    var details = try Abbreviations.init(a, entry); defer details.deinit();
    var advice = try Advisories.init(a, entry); defer advice.deinit();
    try std.testing.expectEqual(@as(usize, 1), details.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), advice.items.items.len);
    const definition = firstDefinition(entry.sections[0].blocks, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Inner", definition.spans[0].text);
    try std.testing.expect(contentHasTable(entry.sections[0].blocks, 0));
    var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
    try entryText(&plain.writer, entry, false);
    for ([_][]const u8{ "Outer", "Inner", "Cell", "Following", "Reference" }) |needle| try std.testing.expect(std.mem.indexOf(u8, plain.written(), needle) != null);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "container terminal normal boxes share float lifetime and narrow projection preserves complete text" {
    const a = std.testing.allocator;
    const blocks = [_]model.Block{
        .{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{.{ .kind = .container, .container = .{ .style = .{ .float_side = .left, .width = .{ .length = .{ .unit = .px, .value = 64 } } }, .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "FLOAT_A" }, .{ .kind = .line_break }, .{ .text = "FLOAT_B" }, .{ .kind = .line_break }, .{ .text = "FLOAT_C" }} },
        } } }} } },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "FOLLOWING prose outside ordinary container" }} },
        .{ .kind = .container, .container = .{ .style = .{ .clear = .both, .padding = @import("blob_encoder").presentation_types.StyleEdges.all(.{ .unit = .px, .value = 8 }), .width = .fit_content }, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "CLEAR_TAIL" }} }} } },
    };
    for ([_]usize{ 40, 10, 3 }) |columns| {
        var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
        var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
        var floats: FloatProjection = .{ .allocator = a, .frame = &text, .columns = columns }; defer floats.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &points, .table_columns = columns, .float_flow = &floats };
        try blocksTextProjected(&text.writer, &blocks, false, &projection);
        const frame = text.written();
        const following_start = std.mem.indexOf(u8, frame, "FOLLOWING prose outside ordinary container") orelse return error.TestUnexpectedResult;
        const tail_start = std.mem.indexOf(u8, frame, "CLEAR_TAIL") orelse return error.TestUnexpectedResult;
        try std.testing.expect(following_start < tail_start);
        if (columns >= 10) {
            try std.testing.expectEqual(@as(usize, 4), floats.events.items.len);
            const floated = floats.events.items[0];
            const following = floats.events.items[1];
            const clear = floats.events.items[2];
            const tail = floats.events.items[3];
            try std.testing.expectEqual(.float_grid, floated.kind);
            try std.testing.expectEqual(.left, floated.side orelse return error.TestUnexpectedResult);
            try std.testing.expectEqual(@as(usize, 0), floated.start);
            try std.testing.expect(floated.keep_trailing_rows and floated.projected_insets);
            for ([_][]const u8{ "FLOAT_A", "FLOAT_B", "FLOAT_C" }) |needle|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame[floated.start..floated.end], needle));
            // The ordinary enclosing box preserves the active float. Following
            // prose begins at its end offset without an intervening boundary.
            try std.testing.expectEqual(.text, following.kind);
            try std.testing.expectEqual(floated.end, following.start);
            try std.testing.expectEqual(following_start, following.start);
            try std.testing.expectEqualStrings("FOLLOWING prose outside ordinary container\n\n", frame[following.start..following.end]);
            try std.testing.expectEqual(.boundary, clear.kind);
            try std.testing.expectEqual(.both, clear.clear_side orelse return error.TestUnexpectedResult);
            try std.testing.expectEqual(following.end, clear.start);
            try std.testing.expectEqual(clear.start, clear.end);
            try std.testing.expectEqual(.text, tail.kind);
            try std.testing.expectEqual(clear.end + 1, tail.start); // one projected padding row
            try std.testing.expectEqual(tail_start, tail.start);
            try std.testing.expectEqualStrings("CLEAR_TAIL\n", frame[tail.start..tail.end]);
            try std.testing.expectEqual(@as(usize, 1), frame.len - tail.end); // bottom padding
            try std.testing.expect(floats.started);
        } else {
            // The eight-column float and the padded tail are each explicitly
            // refused before starting a float or emitting its clear boundary.
            // Their complete text remains ordinary flow between two markers.
            try std.testing.expectEqual(@as(usize, 2), floats.events.items.len);
            try std.testing.expect(!floats.started);
            for (floats.events.items) |event| {
                try std.testing.expectEqual(.projection_fallback, event.kind);
                try std.testing.expectEqual(event.start, event.end);
                try std.testing.expect(event.side == null and event.clear_side == null);
            }
            try std.testing.expectEqual(@as(usize, 0), floats.events.items[0].start);
            try std.testing.expectEqual(tail_start, floats.events.items[1].start);
            try std.testing.expectEqualStrings("FLOAT_A\nFLOAT_B\nFLOAT_C\nFOLLOWING prose outside ordinary container\n\nCLEAR_TAIL\n", frame);
        }
        const layout = try floatLayoutAlloc(a, text.written(), columns, points.items, floats.events.items, false); defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, if (columns >= 10) 0 else 2), layout.unsupported);
        if (columns >= 10) {
            try std.testing.expectEqual(layout.rowForOffset(0), layout.rowForOffset(following_start));
            const last_float = std.mem.indexOf(u8, frame, "FLOAT_C") orelse return error.TestUnexpectedResult;
            try std.testing.expect(layout.rowForOffset(tail_start) > layout.rowForOffset(last_float));
        }
        var visible: std.ArrayList(u8) = .empty; defer visible.deinit(a);
        for (layout.rows) |row| {
            try std.testing.expect(terminal.cellWidth(row.bytes) + row.left + row.right <= columns);
            for (row.bytes) |byte| if (byte != ' ' and byte != '\n') try visible.append(a, byte);
        }
        var expected_counts: [256]usize = @splat(0);
        var actual_counts: [256]usize = @splat(0);
        for ("FLOAT_AFLOAT_BFLOAT_CFOLLOWING prose outside ordinary containerCLEAR_TAIL") |byte| if (byte != ' ') { expected_counts[byte] += 1; };
        for (visible.items) |byte| actual_counts[byte] += 1;
        try std.testing.expectEqualSlices(usize, &expected_counts, &actual_counts);
        if (columns == 40) {
            try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
            var same_row = false;
            for (layout.rows) |row| if (std.mem.indexOf(u8, row.bytes, "FLOAT_A") != null and std.mem.indexOf(u8, row.bytes, "FOLLOWING") != null) { same_row = true; };
            try std.testing.expect(same_row);
        }
    }
}

test "container reader rejects duplicate payload and shared content depth overflow" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    const duplicate: model.Block = .{ .kind = .container, .spans = &.{.{ .text = "duplicate" }}, .container = .{ .style = .{}, .blocks = &.{} } };
    try std.testing.expectError(error.InvalidPresentation, blocksText(&out.writer, &.{duplicate}, false));
    const T = @import("blob_encoder").presentation_types;
    var nodes: [T.max_content_depth + 2]model.Block = undefined;
    nodes[nodes.len - 1] = .{ .kind = .paragraph, .spans = &.{.{ .text = "deep" }} };
    var i = nodes.len - 1;
    while (i != 0) { i -= 1; nodes[i] = .{ .kind = .container, .container = .{ .style = .{}, .blocks = nodes[i + 1 .. i + 2] } }; }
    try std.testing.expectError(error.InvalidPresentation, blocksText(&out.writer, nodes[0..1], false));
    const Visitor = struct { fn spans(_: *@This(), _: []const model.Span) !bool { return false; } };
    var visitor: Visitor = .{};
    try std.testing.expectError(error.InvalidPresentation, visitBlockSpanLists(nodes[0..1], &visitor, 0));
    try std.testing.expectError(error.InvalidPresentation, visitBlockSpanLists(&.{duplicate}, &visitor, 0));
    const child_margin: model.Block = .{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{.{ .kind = .paragraph, .style = .{ .margins = T.StyleEdges.all(.{ .unit = .px, .value = 8 }) }, .spans = &.{.{ .text = "collapsible child" }} }} } };
    // This is valid M data with terminal-unrepresented child spacing. Keep
    // malformed duplicate/depth errors separate from visible geometry refusal.
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expect(T.validContainerContext(child_margin));
    try std.testing.expect(T.validContainerHeader(child_margin.container.?));
    try std.testing.expect(!T.legacyContainerMarginsSupported(child_margin.container.?));
    try blocksText(&out.writer, &.{child_margin}, false);
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "collapsible child\n", out.written());
    try std.testing.expect(!try visitBlockSpanLists(&.{child_margin}, &visitor, 0));

    // The same child-owned spacing must preserve semantic actions/fonts and
    // complete data through both plain and bounded fallback, never row sums.
    var action_child = MTerminalTest.child;
    action_child.style = child_margin.container.?.blocks[0].style;
    const action_children = [_]model.Block{action_child};
    const action_blocks = [_]model.Block{.{ .kind = .container, .container = .{ .style = .{}, .blocks = &action_children } }};
    const sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &action_blocks }};
    const entry: model.Entry = .{ .title = "child spacing fallback", .kind = .supplemental, .sections = &sections };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    for ([_]bool{ false, true }) |color| {
        var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
        try blocksText(&plain.writer, &action_blocks, color);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), terminal_geometry_notice));
        for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), needle));
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 24 }; defer floats.events.deinit(a);
        var bounded: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 24, .float_flow = &floats };
        try blocksTextProjected(&frame.writer, &action_blocks, color, &bounded);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
        const layout = try floatLayoutAlloc(a, frame.written(), 24, lines.items, floats.events.items, color); defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
        for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
    }
    var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.internal);
    try std.testing.expectEqual(@as(usize, 1), actions.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec;
    const stored: T.Stored = .{ .entry = entry };
    const bytes = try codec.encodeAlloc(a, stored); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
    try std.testing.expectEqualDeep(stored, decoded);
    const reencoded = try codec.encodeAlloc(a, decoded); defer a.free(reencoded);
    try std.testing.expectEqualSlices(u8, bytes, reencoded);
    const oversized: model.Block = .{ .kind = .container, .container = .{ .style = .{ .padding = T.StyleEdges.all(.{ .unit = .em, .value = 5000000 }) }, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "bounded" }} }} } };
    var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
    var projection: PoemProjection = .{ .frame = &out, .allocator = a, .lines = &points, .table_columns = 80 };
    const before_oversized = out.written().len;
    try std.testing.expectError(error.UnsupportedTerminalGeometry, blocksTextProjected(&out.writer, &.{oversized}, false, &projection));
    try std.testing.expectEqual(before_oversized, out.written().len);
}

test "typed container responsive viewport and inherited lengths remain distinct terminal data" {
    const T = @import("blob_encoder").presentation_types;
    const style: T.ContainerStyle = .{
        .width = .{ .length = .{ .unit = .px, .value = 250 } },
        .max_width = .{ .length = .{ .unit = .px, .value = 300 } },
        .screen_max_width = .{ .max_width_px = 719, .width = .{ .length = .{ .unit = .percent, .value = 100 } }, .max_width = .none, .box_sizing = .border_box, .line_height = .{ .multiplier = 1.5 } },
    };
    const narrow = try containerResolvedStyle(style, 89);
    const wide = try containerResolvedStyle(style, 90);
    try std.testing.expect(narrow.width.?.length.unit == .percent and narrow.max_width.? == .none);
    try std.testing.expect(narrow.box_sizing.? == .border_box and narrow.line_height.?.multiplier == 1.5);
    try std.testing.expectEqual(@as(f32, 250), wide.width.?.length.value);
    try std.testing.expectEqual(@as(usize, 1), try containerLineRows(.{ .multiplier = 2 }, 0.5));
    try std.testing.expectEqual(@as(usize, 2), try containerLineRows(.{ .multiplier = 1.5 }, 1));
    try std.testing.expectEqual(@as(usize, 2), try containerLineRows(.{ .length = .{ .unit = .px, .value = 24 } }, 0.5));
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerLineRows(.{ .multiplier = 0.5 }, 1));
    try std.testing.expectEqual(@as(?[3]u8, .{ 1, 2, 3 }), try containerRgb(.{ .light_dark = .{ .light = "#010203", .dark = "#040506" } }, false));
    try std.testing.expectEqual(@as(?[3]u8, .{ 4, 5, 6 }), try containerRgb(.{ .light_dark = .{ .light = "#010203", .dark = "#040506" } }, true));
    try std.testing.expectError(error.UnsupportedTerminalTheme, containerRgb(.{ .light_dark = .{ .light = "#010203", .dark = "#040506" } }, null));
}

test "terminal typed flex boxes keep source actions paint and explicit narrow fallback" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const body = [_]model.Block{.{ .kind = .container, .container = .{ .style = .{
        .layout = .flex_row, .align_items = .center,
        .width = .{ .length = .{ .unit = .px, .value = 224 } },
        .padding = T.StyleEdges.all(.{ .unit = .px, .value = 4 }),
        .background = .{ .light_dark = .{ .light = "#eaeaea", .dark = "#123456" } },
        .border = .{ .solid = .{ .width = .{ .unit = .px, .value = 1 }, .color = .{ .rgb = "#010203" } } },
        .screen_max_width = .{ .max_width_px = 719, .width = .{ .length = .{ .unit = .percent, .value = 100 } }, .box_sizing = .border_box, .line_height = .{ .multiplier = 1.5 } },
    }, .blocks = &.{
        .{ .kind = .container, .container = .{ .style = .{ .flex_item = .none, .float_side = .right }, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "ALPHA", .target = "Exact first" }} }} } },
        .{ .kind = .container, .container = .{ .style = .{ .margins = .{ .top = .{ .unit = .em, .value = 0 }, .right = .{ .unit = .em, .value = 0 }, .bottom = .{ .unit = .em, .value = 0 }, .left = .{ .unit = .em, .value = 0.55 } } }, .blocks = &.{.{ .kind = .paragraph, .spans = &.{ .{ .kind = .external_link, .text = "BETA", .target = "https://example.invalid/second" }, .{ .kind = .line_break }, .{ .text = "GAMMA" } } }} } },
    } } }};
    const before = try std.json.Stringify.valueAlloc(a, body, .{}); defer a.free(before);
    for ([_]usize{ 90, 40, 8 }) |columns| for ([_]?bool{ true, false, null }) |dark| {
        var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
        var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &text, .columns = columns }; defer flow.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &points, .table_columns = columns, .float_flow = &flow, .viewport_columns = columns, .dark_theme = dark };
        try blocksTextProjected(&text.writer, &body, false, &projection);
        const layout = try floatLayoutAlloc(a, text.written(), columns, points.items, flow.events.items, false); defer layout.deinit(a);
        var counts: [256]usize = @splat(0);
        for (layout.rows) |row| {
            try std.testing.expect(terminal.cellWidth(row.bytes) <= columns);
            for (row.bytes) |c| if (std.ascii.isAlphabetic(c)) { counts[c] += 1; };
        }
        var expected: [256]usize = @splat(0);
        for ("ALPHABETAGAMMA") |c| expected[c] += 1;
        try std.testing.expectEqualSlices(usize, &expected, &counts);
        if (dark == null or columns == 8) try std.testing.expect(layout.unsupported > 0)
        else {
            try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
            var alpha: ?usize = null; var beta: ?usize = null; var gamma: ?usize = null;
            for (layout.rows, 0..) |row, index| {
                if (std.mem.indexOf(u8, row.bytes, "ALPHA") != null) alpha = index;
                if (std.mem.indexOf(u8, row.bytes, "BETA") != null) beta = index;
                if (std.mem.indexOf(u8, row.bytes, "GAMMA") != null) gamma = index;
            }
            try std.testing.expect(alpha != null and beta != null and gamma != null);
            try std.testing.expect(beta.? <= alpha.? and alpha.? <= gamma.?);
            if (columns == 90) try std.testing.expectEqual(@as(usize, 9), std.mem.indexOf(u8, layout.rows[beta.?].bytes, "BETA") orelse return error.TestUnexpectedResult);
        }
    };
    var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
    var flow: FloatProjection = .{ .allocator = a, .frame = &text, .columns = 40 }; defer flow.events.deinit(a);
    var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &points, .table_columns = 40, .float_flow = &flow, .viewport_columns = 40, .dark_theme = true };
    const painted_and_neutral = [_]model.Block{ body[0], .{ .kind = .paragraph, .spans = &.{.{ .text = "NEUTRAL_AFTER" }} } };
    try blocksTextProjected(&text.writer, &painted_and_neutral, true, &projection);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "48;2;18;52;86m") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "38;2;1;2;3m") != null);
    const neutral = std.mem.indexOf(u8, text.written(), "NEUTRAL_AFTER") orelse return error.TestUnexpectedResult;
    try std.testing.expect(TypedColorOutputTest.at(text.written(), neutral).background == null);
    const after = try std.json.Stringify.valueAlloc(a, body, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const Actions = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.kind == .link or span.kind == .external_link) {
                const expected = [_][]const u8{ "Exact first", "https://example.invalid/second" };
                try std.testing.expect(self.count < expected.len);
                try std.testing.expectEqualStrings(expected[self.count], span.target); self.count += 1;
            };
            return false;
        }
    };
    var actions: Actions = .{}; _ = try visitBlockSpanLists(&body, &actions, 0);
    try std.testing.expectEqual(@as(usize, 2), actions.count);
}

test "organization terminal projection resolves complete child paths and source ordered details" {
    const a = std.testing.allocator;
    const leaves = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .text = "INTRO" }} },
        .{ .kind = .definition, .spans = &.{.{ .text = "SENSE" }} },
        .{ .kind = .example, .spans = &.{.{ .text = "EXAMPLE" }} },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "NOTE" }} },
        .{ .kind = .quotation, .spans = &.{.{ .text = "QUOTE" }} },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "OTHER" }} },
    };
    const roots = [_]model.Block{.{ .kind = .container, .container = .{ .style = .{}, .blocks = &leaves } }};
    const entry: model.Entry = .{ .title = "paths", .kind = .language, .language = "English", .language_code = "en", .sections = &.{.{ .title = "Noun", .level = 3, .blocks = &roots }}, .organization = .{ .lexemes = &.{.{ .language = "English", .kind = "Noun", .section = 0,
        .introduction = &.{0}, .introduction_paths = &.{&.{0}}, .other_blocks = &.{0}, .other_block_paths = &.{&.{5}},
        .definitions = &.{.{ .block = 0, .block_path = &.{1}, .examples = &.{0}, .example_paths = &.{&.{2}}, .notes = &.{0}, .note_paths = &.{&.{3}}, .quotations = &.{0}, .quotation_paths = &.{&.{4}} }},
    }} } };
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    try entryTextWithDetails(&out.writer, entry, false, true);
    var previous: usize = 0;
    for ([_][]const u8{ "INTRO", "SENSE", "EXAMPLE", "NOTE", "QUOTE", "OTHER" }) |needle| {
        const at = std.mem.indexOf(u8, out.written(), needle) orelse return error.TestUnexpectedResult;
        try std.testing.expect(at >= previous); previous = at + needle.len;
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), needle));
    }
    try std.testing.expectError(error.InvalidPresentation, organizationBlock(&roots, 0, &.{99}));
    try std.testing.expectError(error.InvalidPresentation, organizationBlock(&roots, 0, &.{1, 0}));
    try std.testing.expectEqualStrings("SENSE", (try organizationBlock(&roots, 0, &.{1})).spans[0].text);
}

test "container own flow removes only reader paragraph gaps and preserves table figure internals" {
    const a = std.testing.allocator;
    const words = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .text = "ONE" }} },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "TWO" }} },
    };
    const owner: model.Block = .{ .kind = .container, .container = .{ .style = .{}, .blocks = &words } };
    var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
    try blocksText(&text.writer, &.{ owner, .{ .kind = .paragraph, .spans = &.{.{ .text = "OUT" }} } }, false);
    try std.testing.expectEqualStrings("ONE\nTWO\nOUT\n\n", text.written());
    const table: model.Block = .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{.{ .blocks = &words }} }} } };
    var figure = FigureOutputTest.block(.paragraph);
    figure.figure.?.caption = &.{};
    figure.figure.?.caption_blocks = &words;
    for ([_]model.Block{ table, figure }) |component| {
        var ordinary: std.Io.Writer.Allocating = .init(a); defer ordinary.deinit();
        var nested: std.Io.Writer.Allocating = .init(a); defer nested.deinit();
        try blocksText(&ordinary.writer, &.{component}, false);
        const box: model.Block = .{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{component} } };
        try blocksText(&nested.writer, &.{box}, false);
        try std.testing.expectEqualStrings(ordinary.written(), nested.written());
        try std.testing.expect(std.mem.indexOf(u8, nested.written(), "ONE") != null);
        try std.testing.expect(std.mem.indexOf(u8, nested.written(), "TWO") != null);
    }
}

test "terminal flex keeps contiguous item detail and nested list as one logical item" {
    const a = std.testing.allocator;
    const items = [_]model.Block{
        .{ .kind = .list_item, .list_path = "*", .depth = 1, .spans = &.{.{ .kind = .link, .text = "ITEM", .target = "List action" }} },
        .{ .kind = .list_detail, .list_path = "*:", .depth = 2, .spans = &.{.{ .text = "DETAIL" }} },
        .{ .kind = .list_item, .list_path = "**", .depth = 2, .spans = &.{.{ .text = "NESTED" }} },
        .{ .kind = .list_detail, .list_path = "**:", .depth = 3, .spans = &.{.{ .text = "MORE" }} },
        .{ .kind = .container, .container = .{ .style = .{ .flex_item = .none }, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "SIDE", .target = "Separate owner" }} }} } },
    };
    try std.testing.expectEqual(@as(?usize, 4), containerFlexGroupEnd(&items, 0));
    try std.testing.expectEqual(@as(?usize, 5), containerFlexGroupEnd(&items, 4));
    try std.testing.expect(containerFlexGroupEnd(items[1..], 0) == null);
    const box: model.Block = .{ .kind = .container, .container = .{ .style = .{ .layout = .flex_row, .align_items = .center }, .blocks = &items } };
    var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
    var flow: FloatProjection = .{ .allocator = a, .frame = &text, .columns = 40 }; defer flow.events.deinit(a);
    var projection: PoemProjection = .{ .frame = &text, .allocator = a, .lines = &points, .table_columns = 40, .float_flow = &flow, .viewport_columns = 40 };
    try blocksTextProjected(&text.writer, &.{box}, false, &projection);
    const layout = try floatLayoutAlloc(a, text.written(), 40, points.items, flow.events.items, false); defer layout.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
    var previous: ?usize = null;
    for ([_][]const u8{ "ITEM", "DETAIL", "NESTED", "MORE" }) |needle| {
        var found: ?usize = null;
        for (layout.rows, 0..) |row, index| if (std.mem.indexOf(u8, row.bytes, needle) != null) {
            try std.testing.expect(found == null); found = index;
        };
        try std.testing.expect(found != null);
        if (previous) |before| try std.testing.expect(found.? > before);
        previous = found;
    }
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text.written(), "• "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "SIDE"));
    try std.testing.expectEqualStrings("List action", items[0].spans[0].target);
    try std.testing.expectEqualStrings("Separate owner", items[4].container.?.blocks[0].spans[0].target);
}


const MTerminalTest = struct {
    const T = @import("blob_encoder").presentation_types;
    const child: model.Block = .{ .kind = .paragraph, .spans = &.{
        .{ .kind = .link, .target = "Target", .target_fragment = "kept", .text = "KEPT", .font_scale = 1.8, .font_scale_basis = .normal_body },
        .{ .kind = .external_link, .target = "https://example.test/full", .text = " TAIL" },
    } };
    fn box(style: T.ContainerStyle) model.Block {
        return .{ .kind = .container, .container = .{ .style = style, .blocks = &.{child} } };
    }
    const Targets = struct {
        internal: usize = 0, external: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| {
                if (std.mem.eql(u8, span.target, "Target")) {
                    try std.testing.expectEqualStrings("kept", span.target_fragment orelse return error.TestUnexpectedResult);
                    self.internal += 1;
                }
                if (std.mem.eql(u8, span.target, "https://example.test/full")) self.external += 1;
            }
            return false;
        }
    };
};

test "M terminal owner font height and scroll refusal preserve complete text actions JSON and codec" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const margin: T.ContainerMargins = .{ .top = .{ .length = .{ .unit = .px, .value = 0 } }, .right = .auto,
        .bottom = .{ .length = .{ .unit = .px, .value = 0 } }, .left = .auto };
    const styles = [_]T.ContainerStyle{
        .{ .owner_font_scale = 0 }, .{ .owner_font_scale = 0.9 }, .{ .owner_font_scale = 1 },
        .{ .height = .{ .unit = .px, .value = 0 } }, .{ .height = .{ .unit = .em, .value = 1.44 } },
        .{ .overflow = .auto }, .{ .screen_max_width = .{ .max_width_px = 653, .margins = margin } },
    };
    for (styles) |style| {
        const blocks = [_]model.Block{MTerminalTest.box(style)};
        const sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &blocks }};
        const entry: model.Entry = .{ .title = "M terminal capability control", .kind = .supplemental, .sections = &sections };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{ false, true }) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try entryText(&plain.writer, entry, color);
            try std.testing.expect(std.mem.indexOf(u8, plain.written(), terminal_geometry_notice) != null);
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), needle));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 24 }; defer floats.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 24, .float_flow = &floats };
            try blocksTextProjected(&frame.writer, &blocks, color, &projection);
            try std.testing.expect(std.mem.indexOf(u8, frame.written(), terminal_geometry_notice) != null);
            const layout = try floatLayoutAlloc(a, frame.written(), 24, lines.items, floats.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
        }
        var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec; const stored: T.Stored = .{ .entry = entry };
        const bytes = try codec.encodeAlloc(a, stored); defer a.free(bytes);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
        try std.testing.expectEqualDeep(stored, decoded);
    }
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    try std.testing.expectError(error.InvalidPresentation, blocksText(&out.writer, &.{MTerminalTest.box(.{ .owner_font_scale = std.math.nan(f32) })}, false));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "terminal ordered screen projection uses root viewport and preserves explicit float and clear resets" {
    const T = MTerminalTest.T;
    const style: T.ContainerStyle = .{ .float_side = .right, .clear = .right, .width = .{ .length = .{ .unit = .px, .value = 250 } },
        .screen_max_width = .{ .max_width_px = 719, .width = .auto, .following_rules = &.{.{ .max_width_px = 639, .float_side = .none, .clear = .both }} } };
    const wide = try containerResolvedStyle(style, 90); const middle = try containerResolvedStyle(style, 80); const narrow = try containerResolvedStyle(style, 79);
    try std.testing.expect(wide.float_side == .right and wide.clear == .right and wide.width.?.length.value == 250);
    try std.testing.expect(middle.float_side == .right and middle.clear == .right and middle.width.? == .auto);
    try std.testing.expect(narrow.float_side == null and narrow.clear == .both and narrow.width.? == .auto);
    const a = std.testing.allocator;
    var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit(); var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
    var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 20 }; defer floats.events.deinit(a);
    var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 20, .viewport_columns = 80, .float_flow = &floats };
    try blocksTextInContext(&frame.writer, &.{MTerminalTest.box(style)}, false, &projection, .{ .columns = 20, .container_viewport = 80 });
    var right_float: usize = 0; var right_clear: usize = 0;
    for (floats.events.items) |event| {
        if (event.kind == .float_grid and event.side == .right) right_float += 1;
        if (event.kind == .boundary and event.clear_side == .right) right_clear += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), right_float); try std.testing.expectEqual(@as(usize, 1), right_clear);
    try std.testing.expect(std.mem.indexOf(u8, frame.written(), terminal_geometry_notice) == null);
    var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit(); try blocksText(&plain.writer, &.{MTerminalTest.box(style)}, false);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), terminal_geometry_notice) != null);
}

test "terminal explicit visible overflow and absent M fields preserve existing text and active margins refuse" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    var old: std.Io.Writer.Allocating = .init(a); defer old.deinit(); var visible: std.Io.Writer.Allocating = .init(a); defer visible.deinit();
    try blocksText(&old.writer, &.{MTerminalTest.box(.{})}, false); try blocksText(&visible.writer, &.{MTerminalTest.box(.{ .overflow = .visible })}, false);
    try std.testing.expectEqualStrings(old.written(), visible.written()); try std.testing.expect(std.mem.indexOf(u8, visible.written(), terminal_geometry_notice) == null);
    const margins: T.ContainerMargins = .{ .top = .{ .length = .{ .unit = .px, .value = 0 } }, .right = .auto, .bottom = .{ .length = .{ .unit = .px, .value = 0 } }, .left = .auto };
    const style: T.ContainerStyle = .{ .screen_max_width = .{ .max_width_px = 653, .margins = margins } };
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(style, 81));
    try std.testing.expectEqualDeep(T.ContainerStyle{}, try containerResolvedStyle(style, 82));
}

test "M terminal cell minimum and static poster remain visible text capabilities without data mutation" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const poster: model.Span = .{ .kind = .link, .target = "File:Model.stl", .image = .{ .file = "Model.stl", .width_px = 4, .height_px = 3, .alt = "source model", .static_poster = .{ .policy = .three_d_stl_v1, .label = "3D model", .file_sha1 = "0000000000000000000000000000000000000000", .file_timestamp = "2026-10-01T00:00:00Z" } } };
    const entry: model.Entry = .{ .title = "M media and table", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{
        .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{.{ .colspan = 3, .style = .{ .min_width = .{ .unit = .em, .value = 27 } }, .spans = MTerminalTest.child.spans }} }} } },
        .{ .kind = .container, .container = .{ .blocks = &.{.{ .kind = .paragraph, .spans = &.{poster} }} } },
    } }} , .media = &.{.{ .file = "Model.stl", .kind = .image, .caption = "original model" }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit(); try entryText(&plain.writer, entry, false);
    for ([_][]const u8{ terminal_geometry_notice, "KEPT", "TAIL", "3D model", "poster layout unavailable" }) |needle| try std.testing.expect(std.mem.indexOf(u8, plain.written(), needle) != null);
    try std.testing.expect(try mediaRequiresPoster(entry, "Model.stl")); try std.testing.expect(!try mediaRequiresPoster(entry, "Other.stl"));
    var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets); try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec; const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const stored = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, stored);
}


test "terminal auto-width columns project populated and empty Werger-shaped boxes at bounded widths" {
    const a = std.testing.allocator;
    terminal.initLocale();
    const style: ContainerTypes.ContainerStyle = .{ .text_align = .left,
        .columns = .{ .gap = .{ .unit = .em, .value = 1 }, .width = .{ .unit = .em, .value = 26 } } };
    const items = [_]model.Block{
        .{ .kind = .list_item, .depth = 1, .list_path = "*", .text_align = .left, .spans = &.{
            .{ .text = "Afrîkansî: " }, .{ .kind = .link, .text = "werkwoord", .target = "werkwoord#Afrîkansî" },
        } },
        .{ .kind = .list_detail, .depth = 2, .list_path = "*:", .text_align = .left, .spans = &.{
            .{ .kind = .external_link, .text = "Almaniya bilind a navîn", .target = "https://example.test/translation" },
        } },
    };
    const list: model.Block = .{ .kind = .container, .container = .{ .style = style, .blocks = &items } };
    const empty: model.Block = .{ .kind = .container, .container = .{ .style = style, .blocks = &.{} } };
    const clear: model.Block = .{ .kind = .container, .container = .{ .style = .{ .clear = .both }, .blocks = &.{} } };
    const outer: model.Block = .{ .kind = .container, .container = .{
        .style = .{ .background = .transparent },
        .blocks = &.{.{ .kind = .container, .container = .{ .blocks = &.{ list, clear } } }},
    } };
    const entry: model.Entry = .{ .title = "lêker", .kind = .supplemental, .sections = &.{
        .{ .level = 4, .title = "Werger", .anchor = "Werger", .blocks = &.{outer} },
        .{ .level = 4, .title = "Werger", .anchor = "Werger_2", .blocks = &.{ empty, clear } },
    } };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{});
    defer a.free(before);
    var first: ?[]u8 = null;
    defer if (first) |text| a.free(text);
    // The 100-column screen has a 33-column split. Both screens reserve
    // four other columns, so the body is 63, 36, then 63 cells.
    for ([_]usize{ 63, 36, 63 }, 0..) |width, i| {
        var frame: std.Io.Writer.Allocating = .init(a);
        defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty;
        defer lines.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = width };
        defer flow.events.deinit(a);
        var disclosure: DisclosureState = .{};
        defer disclosure.deinit(a);
        var links: BodyLinkState = .{};
        defer links.deinit();
        var p: PoemProjection = .{ .allocator = a, .frame = &frame, .lines = &lines, .float_flow = &flow,
            .table_columns = width, .viewport_columns = width, .disclosures = &disclosure,
            .disclosure_allocator = a, .body_links = &links };
        disclosure.begin();
        links.begin(a);
        _ = try entryTextFoldedProjected(&frame, entry, false, .{ .details = true }, &.{}, 0, &p);
        disclosure.end();
        links.end();
        try std.testing.expectEqual(@as(usize, 2), links.items.items.len);
        try std.testing.expectEqualStrings("werkwoord#Afrîkansî", links.items.items[0].target);
        try std.testing.expectEqualStrings("https://example.test/translation", links.items.items[1].target);
        try std.testing.expectEqual(@as(usize, 0), links.items.items[0].id.path.section);
        try std.testing.expectEqual(@as(usize, 0), links.items.items[1].id.path.section);
        const layout = try floatLayoutAlloc(a, frame.written(), width, lines.items, flow.events.items, false);
        defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), layout.unsupported);
        try std.testing.expect(std.mem.indexOf(u8, layout.text, terminal_geometry_notice) == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, layout.text, "werkwoord"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, layout.text, "Almaniya bilind a navîn"));
        for (layout.rows) |row| try std.testing.expect(terminal.cellWidth(row.bytes) <= width);
        if (i == 0) first = try a.dupe(u8, layout.text);
        if (i == 2) try std.testing.expectEqualStrings(first.?, layout.text);
    }
    const after = try std.json.Stringify.valueAlloc(a, entry, .{});
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "terminal auto-width columns use resolved content width and refuse unproved geometry" {
    const a = std.testing.allocator;
    terminal.initLocale();
    const spec: ContainerTypes.ContainerColumns = .{ .gap = .{ .unit = .em, .value = 1 }, .width = .{ .unit = .em, .value = 26 } };
    try std.testing.expect(terminalOneColumn(spec, 105));
    try std.testing.expect(!terminalOneColumn(spec, 106));
    var fractional = spec;
    fractional.width = .{ .unit = .px, .value = 417 };
    fractional.gap = .{ .unit = .px, .value = 1 };
    try std.testing.expect(terminalOneColumn(fractional, 104));
    try std.testing.expect(!terminalOneColumn(fractional, 105));

    const cases = [_]enum { wide, constrained, inner_inset, fixed_count, inherited_float, capture, child_break, unbounded, too_wide, budget, fractional_inset, inherited_inset, clear_owner }{
        .wide, .constrained, .inner_inset, .fixed_count, .inherited_float, .capture, .child_break, .unbounded,
        .too_wide, .budget, .fractional_inset, .inherited_inset, .clear_owner,
    };
    for (cases) |case| {
        var child = MTerminalTest.child;
        child.spans = &.{ .{ .kind = .link, .text = "KEPT", .target = "Target" }, .{ .text = " TAIL" } };
        if (case == .child_break) child.column_break_inside = .avoid;
        var box: model.Block = .{ .kind = .container, .container = .{ .style = .{ .columns = spec }, .blocks = &.{child} } };
        if (case == .fixed_count) box.container.?.style.columns.?.count = 2;
        if (case == .constrained or case == .too_wide) box.container.?.style.width = .{ .length = .{ .unit = .px, .value = 800 } };
        if (case == .inner_inset or case == .fractional_inset)
            box.container.?.style.padding = ContainerTypes.StyleEdges.all(.{ .unit = .px, .value = if (case == .inner_inset) 16 else 1 });
        if (case == .clear_owner) box.container.?.style.clear = .both;
        const width: usize = switch (case) {
            .wide, .constrained => 110,
            .inner_inset => 108,
            .fractional_inset => 107,
            .inherited_inset => 105,
            else => 63,
        };
        var frame: std.Io.Writer.Allocating = .init(a);
        defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty;
        defer lines.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = width,
            .started = case == .inherited_float, .capturing = case == .capture };
        defer flow.events.deinit(a);
        var p: PoemProjection = .{ .allocator = a, .frame = &frame, .lines = &lines, .float_flow = &flow,
            .table_columns = width, .viewport_columns = if (case == .inherited_inset) 107 else width };
        if (case == .budget) p.remaining_container_cells = 0;
        try blocksTextProjected(&frame.writer, &.{box}, false, if (case == .unbounded) null else &p);
        const supported = case == .constrained or case == .inner_inset;
        try std.testing.expectEqual(@as(usize, @intFromBool(!supported)), std.mem.count(u8, frame.written(), terminal_geometry_notice));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), "KEPT"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), "TAIL"));
        if (supported) {
            try std.testing.expectEqual(@as(usize, 1), flow.events.items.len);
            try std.testing.expect(flow.events.items[0].kind == .grid);
        }
        if (case == .clear_owner) for (flow.events.items) |event|
            try std.testing.expect(event.kind != .boundary);
    }

    const first: model.Block = .{ .kind = .definition, .spans = &.{.{ .text = "first sense" }} };
    const next: model.Block = .{ .kind = .definition, .spans = &.{.{ .text = "following sense" }} };
    const styled: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .text = "styled child" }},
        .style = .{ .padding = ContainerTypes.StyleEdges.all(.{ .unit = .px, .value = 0 }) } };
    const body = [_]model.Block{ first, styled };
    for ([_]enum { rendered, budget, layout }{ .rendered, .budget, .layout }) |path| {
        const blocks = [_]model.Block{ .{ .kind = .container, .container = .{
            .style = .{ .columns = spec }, .blocks = body[0..if (path == .layout) 2 else 1],
        } }, next };
        var frame: std.Io.Writer.Allocating = .init(a);
        defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty;
        defer lines.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 63 };
        defer flow.events.deinit(a);
        var p: PoemProjection = .{ .allocator = a, .frame = &frame, .lines = &lines, .float_flow = &flow, .table_columns = 63 };
        if (path == .budget) p.remaining_container_cells = 0;
        try blocksTextProjected(&frame.writer, &blocks, false, &p);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), "1. first sense"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), "2. following sense"));
        try std.testing.expectEqual(@as(usize, @intFromBool(path != .rendered)),
            std.mem.count(u8, frame.written(), terminal_geometry_notice));
    }
}

test "terminal count columns visibly preserve complete ordered child text and actions" {
    const a = std.testing.allocator;
    const style: MTerminalTest.T.ContainerStyle = .{ .columns = .{ .count = 2, .gap = .{ .unit = .em, .value = 0.95 } } };
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(style, 80));
    var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
    const boxes = [_]model.Block{MTerminalTest.box(style)};
    try blocksText(&text.writer, &boxes, false);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), terminal_geometry_notice) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "KEPT"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "TAIL"));
    const sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &boxes }};
    var links: MTerminalTest.Targets = .{};
    _ = try visitEntrySpanLists(.{ .title = "column fallback", .kind = .supplemental, .sections = &sections }, &links);
    try std.testing.expectEqual(@as(usize, 1), links.internal); try std.testing.expectEqual(@as(usize, 1), links.external);
}


test "terminal relative paint phase visibly refuses geometry without losing text actions or typed JSON" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const style: T.ContainerStyle = .{ .positioning = .relative_auto, .height = .{ .unit = .px, .value = 0 } };
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(style, 80));
    const boxes = [_]model.Block{MTerminalTest.box(style)};
    const entry: model.Entry = .{ .title = "relative fallback", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &boxes }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    var text: std.Io.Writer.Allocating = .init(a); defer text.deinit(); try blocksText(&text.writer, &boxes, false);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), terminal_geometry_notice) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "KEPT"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "TAIL"));
    var links: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &links);
    try std.testing.expectEqual(@as(usize, 1), links.internal); try std.testing.expectEqual(@as(usize, 1), links.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(std.mem.indexOf(u8, after, "relative_auto") != null);
    const codec = @import("blob_encoder").presentation_codec; const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
}

test "terminal description body retains nested example translation and action with physical layout notice" {
    const zero: ContainerTypes.StyleLength = .{ .unit = .px, .value = 0 };
    var pad = ContainerTypes.StyleEdges.all(zero);
    pad.left = .{ .unit = .em, .value = 0.8 };
    const identity: ContainerTypes.ContainerStyle = .{ .positioning = .relative_auto, .owner_font_scale = 1,
        .margins = ContainerTypes.StyleEdges.all(zero), .padding = pad };
    const inset: ContainerTypes.StyleLength = .{ .unit = .em, .value = 0.2 };
    const before: ContainerTypes.DescriptionBefore = .{ .top = inset, .bottom = inset, .left = inset,
        .width = .{ .unit = .px, .value = 1 }, .fill = .{ .light_dark = .{ .light = "#cccccc", .dark = "#333333" } } };
    const first: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .text = "Original example" }} };
    const translated: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "Translation", .target = "Perut" }} };
    const inner: model.Block = .{ .kind = .indent, .list_path = ":", .depth = 1,
        .description_body = .{ .before = before, .box = .{ .style = identity, .blocks = &.{translated} } } };
    const outer: model.Block = .{ .kind = .example, .list_path = "#:", .depth = 2,
        .description_body = .{ .before = before, .box = .{ .style = identity, .blocks = &.{first,inner} } } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try blocksText(&out.writer, &.{outer}, false);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), terminal_geometry_notice));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Original example"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "Translation"));
    const target = try organizationBlock(&.{outer}, 0, &.{1,0});
    try std.testing.expectEqualStrings("Perut", target.spans[0].target);
}

test "terminal minimum height and physical Container edges visibly preserve complete text actions and M data" {
    const a = std.testing.allocator;
    const T = MTerminalTest.T;
    const styles = [_]T.ContainerStyle{
        .{ .min_height = .{ .unit = .px, .value = 0 } },
        .{ .min_height = .{ .unit = .em, .value = 1.44 } },
        .{ .border = .{ .edges = .{ .top = .{ .dotted = .{ .width = .{ .unit = .px, .value = 1 }, .color = .{ .rgb = "#aaaaaa" } } }, .right = .hidden, .bottom = .none, .left = .none } } },
    };
    for (styles) |style| {
        try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(style, 80));
        const blocks = [_]model.Block{MTerminalTest.box(style)};
        const sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &blocks }};
        const entry: model.Entry = .{ .title = "minimum edge fallback", .kind = .supplemental, .sections = &sections };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{ false, true }) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try entryText(&plain.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), terminal_geometry_notice));
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), needle));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 24 }; defer floats.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 24, .float_flow = &floats };
            try blocksTextProjected(&frame.writer, &blocks, color, &projection);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
            const layout = try floatLayoutAlloc(a, frame.written(), 24, lines.items, floats.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
        }
        var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const stored: T.Stored = .{ .entry = entry };
        const bytes = try codec.encodeAlloc(a, stored); defer a.free(bytes);
        try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(stored, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
    }
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    try std.testing.expectError(error.InvalidPresentation, blocksText(&out.writer, &.{MTerminalTest.box(.{ .min_height = .{ .unit = .px, .value = -1 } })}, false));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "terminal Table and Cell edge variants retain visible refusal full cell content actions and codec" {
    const a = std.testing.allocator;
    const T = MTerminalTest.T;
    const edges: T.StyleBorder = .{ .edges = .{
        .top = .{ .dotted = .{ .width = .{ .unit = .px, .value = 1 }, .color = "#aaaaaa" } },
        .right = .hidden, .bottom = .none, .left = .none,
    } };
    for ([_]bool{ false, true }) |on_cell| {
        const table: model.Table = .{ .style = if (on_cell) null else .{ .border = edges },
            .rows = &.{.{ .cells = &.{.{ .style = if (on_cell) .{ .border = edges } else null, .spans = MTerminalTest.child.spans }} }} };
        const entry: model.Entry = .{ .title = "table edge fallback", .kind = .supplemental,
            .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{.{ .kind = .table, .table = table }} }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{ false, true }) |color| {
            var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
            try entryText(&out.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), terminal_geometry_notice));
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), needle));
        }
        var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
    }
}

test "terminal signed and adjoining Container margins visibly retain all text actions and full M semantic data" {
    const a = std.testing.allocator;
    const T = MTerminalTest.T;
    var margins = T.StyleEdges.all(.{ .unit = .px, .value = 0 }); margins.bottom = .{ .unit = .em, .value = -0.5 };
    var child = MTerminalTest.child; child.style = .{ .margins = T.StyleEdges.all(.{ .unit = .px, .value = 20 }) };
    var descendant = MTerminalTest.box(.{}); descendant.container.?.blocks = &.{child};
    const boxes = [_]model.Block{
        MTerminalTest.box(.{ .margins = margins }),
        MTerminalTest.box(.{ .margins = T.StyleEdges.all(.{ .unit = .px, .value = 20 }) }),
        descendant,
    };
    for (boxes, 0..) |box, index| {
        errdefer std.debug.print("SIGNED_MARGIN_TERMINAL member={d}\n", .{index});
        const entry: model.Entry = .{ .title = "signed margin refusal", .kind = .supplemental,
            .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{box} }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{ false, true }) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try entryText(&plain.writer, entry, color);
            try std.testing.expect(std.mem.indexOf(u8, plain.written(), terminal_geometry_notice) != null);
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), needle));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 24 }; defer floats.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 24, .float_flow = &floats };
            try blocksTextProjected(&frame.writer, &.{box}, color, &projection);
            try std.testing.expect(std.mem.indexOf(u8, frame.written(), terminal_geometry_notice) != null);
            for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
            const layout = try floatLayoutAlloc(a, frame.written(), 24, lines.items, floats.events.items, color); defer layout.deinit(a);
            try std.testing.expect(layout.unsupported >= 1);
        }
        var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
        try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
    }
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(.{ .margins = margins }, 80));
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    margins.bottom.value = std.math.nan(f32);
    try std.testing.expectError(error.InvalidPresentation, blocksText(&out.writer, &.{MTerminalTest.box(.{ .margins = margins })}, false));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "terminal M inline image top refusal retains list body image label media actions and semantic codec" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const speaker: model.Span = .{ .kind = .link, .target = "File:Loudspeaker.svg", .image = .{ .file = "Loudspeaker.svg", .alt = "SPEAKER" }, .classes = "wikidict-media wikidict-media-file-4c6f7564737065616b65722e737667" };
    const audio: model.Span = .{ .kind = .link, .target = "File:Voice.ogg", .text = "VOICE", .classes = "wikidict-media wikidict-media-file-566f6963652e6f6767" };
    const table: model.Table = .{ .style = .{ .display = .inline_block, .vertical_align = .top }, .rows = &.{.{ .cells = &.{ .{ .spans = &.{speaker, MTerminalTest.child.spans[0]} }, .{ .spans = &.{audio, MTerminalTest.child.spans[1]} } } }} };
    const block: model.Block = .{ .kind = .list_item, .list_path = "*", .depth = 1, .table = table };
    const entry: model.Entry = .{ .title = "inline image top fallback", .kind = .supplemental, .media = &.{ .{ .file = "Loudspeaker.svg", .kind = .image, .caption = "speaker" }, .{ .file = "Voice.ogg", .kind = .audio, .caption = "voice" } }, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    for ([_]bool{false, true}) |color| {
        var out: std.Io.Writer.Allocating = .init(a); defer out.deinit(); try entryText(&out.writer, entry, color);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), terminal_geometry_notice));
        for ([_][]const u8{"SPEAKER", "VOICE", "KEPT", "TAIL"}) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), needle));
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer floats.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 80, .float_flow = &floats };
        try blocksTextProjected(&frame.writer, &.{block}, color, &projection);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
        const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, floats.events.items, color); defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
        for ([_][]const u8{"SPEAKER", "VOICE", "KEPT", "TAIL"}) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
    }
    const Owners = struct {
        speaker: usize = 0, audio: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| {
                if (std.mem.eql(u8, span.target, "File:Loudspeaker.svg")) self.speaker += 1;
                if (std.mem.eql(u8, span.target, "File:Voice.ogg")) self.audio += 1;
            }
            return false;
        }
    };
    var owners: Owners = .{}; _ = try visitEntrySpanLists(entry, &owners);
    try std.testing.expectEqual(@as(usize, 1), owners.speaker); try std.testing.expectEqual(@as(usize, 1), owners.audio);
    var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
    try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec;
    const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes); try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
}

test "staged table geometry refusal reports retain parent offsets complete body actions and alignment" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const table: model.Table = .{ .style = .{ .display = .inline_block, .vertical_align = .top }, .rows = &.{.{ .cells = &.{.{ .spans = MTerminalTest.child.spans }} }} };
    for ([_]bool{false, true}) |is_list| for ([_]?T.CellTextAlign{null, .left, .center, .right}) |alignment| for ([_]bool{false, true}) |captured| {
        const block: model.Block = .{ .kind = if (is_list) .list_item else .table, .list_path = if (is_list) "*" else "", .depth = if (is_list) 1 else 0, .text_align = alignment, .table = table };
        const entry: model.Entry = .{ .title = "staged report", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            errdefer std.debug.print("TERMINAL_REPORT list={} alignment={any} captured={} color={}\n", .{is_list, alignment, captured, color});
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            try frame.writer.writeAll("PREFIX\n");
            const start = frame.written().len;
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80, .started = captured }; defer floats.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 80, .float_flow = &floats };
            try blocksTextProjected(&frame.writer, &.{block}, color, &projection);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
            var reports: usize = 0;
            for (floats.events.items) |event| {
                if (event.kind == .projection_fallback) {
                    try std.testing.expect(!captured);
                    try std.testing.expectEqual(start, event.start);
                    try std.testing.expectEqual(start, event.end);
                    reports += 1;
                } else if (event.projection_fallbacks != 0) {
                    try std.testing.expect(captured);
                    try std.testing.expectEqual(.grid, event.kind);
                    try std.testing.expectEqual(start, event.start);
                    try std.testing.expectEqual(frame.written().len, event.end);
                    try std.testing.expectEqual(alignment, event.alignment);
                    reports += event.projection_fallbacks;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), reports);
            const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, floats.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            for ([_][]const u8{"PREFIX", "KEPT", "TAIL"}) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
        }
        var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes); try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
    };
}

fn terminalPreferredColumnsFixture(percent: f32, spans: []const model.Span) MTerminalTest.T.Cell {
    return .{ .spans = spans, .style = .{ .width = .{ .unit = .percent, .value = percent } } };
}

fn terminalPreferredColumnsTinyOvercommit(spacer_first: bool) !void {
    const T = MTerminalTest.T;
    const left = terminalPreferredColumnsFixture(50, &.{.{ .text = "L" }});
    const right = terminalPreferredColumnsFixture(50, &.{.{ .text = "R" }});
    const spacer = terminalPreferredColumnsFixture(0x1p-49, &.{});
    const cells: [3]T.Cell = if (spacer_first) .{ spacer, left, right } else .{ left, right, spacer };
    var preferred: [3]TerminalPreferredColumn = undefined;
    for (cells, &preferred) |cell, *column| column.* = .{ .has_text = cell.spans.len != 0 };
    // The rounded f64 sum is 100, but the represented f32 sum exceeds 100.
    // Without the exact-addition guard these allocations are 19/19/1 (or 1/19/19).
    try std.testing.expect(!terminalPreferredColumns(&cells, 39, false, &preferred));
    var plain_cells = cells;
    for (&plain_cells) |*cell| cell.style = null;
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try tableTextWidth(&plain.writer, .{ .rows = &.{.{ .cells = &plain_cells }} }, false, null, 51);
    try tableTextWidth(&out.writer, .{ .rows = &.{.{ .cells = &cells }} }, false, null, 51);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), terminal_geometry_notice));
    try std.testing.expect(std.mem.startsWith(u8, out.written(), terminal_geometry_notice));
    try std.testing.expectEqualStrings(plain.written(), out.written()[terminal_geometry_notice.len..]);

    // Exact genuine and equal-weight requests retain the same allocations.
    const genuine = [_]T.Cell{
        terminalPreferredColumnsFixture(48, left.spans),
        terminalPreferredColumnsFixture(1, &.{}),
        terminalPreferredColumnsFixture(48, right.spans),
    };
    for (genuine, &preferred) |cell, *column| column.* = .{ .has_text = cell.spans.len != 0 };
    try std.testing.expect(terminalPreferredColumns(&genuine, 23, true, &preferred));
    try std.testing.expectEqual([3]usize{ 11, 1, 11 }, [3]usize{ preferred[0].width, preferred[1].width, preferred[2].width });
    var equal: [2]TerminalPreferredColumn = @splat(.{ .has_text = true });
    for ([_]bool{ false, true }) |fill| {
        try std.testing.expect(terminalPreferredColumns(&.{ left, right }, 39, fill, &equal));
        try std.testing.expectEqual([2]usize{ if (fill) 20 else 19, 19 }, [2]usize{ equal[0].width, equal[1].width });
    }
}

test "terminalPreferredColumns tiny overcommit spacer last preserves exact positive allocations" {
    try terminalPreferredColumnsTinyOvercommit(false);
}

test "terminalPreferredColumns tiny overcommit spacer first preserves exact positive allocations" {
    try terminalPreferredColumnsTinyOvercommit(true);
}

test "terminalPreferredColumns apportions weighted slack and rejects overcommit" {
    var cells = [_]MTerminalTest.T.Cell{ terminalPreferredColumnsFixture(25, &.{}), terminalPreferredColumnsFixture(60, &.{}) };
    var preferred: [2]TerminalPreferredColumn = @splat(.{ .has_text = true });
    const cases = [_]struct { fill: bool, weights: [2]f32, widths: [2]usize }{
        .{ .fill = false, .weights = .{ 25, 60 }, .widths = .{ 9, 23 } },
        .{ .fill = true, .weights = .{ 25, 60 }, .widths = .{ 11, 28 } },
        .{ .fill = true, .weights = .{ 60, 25 }, .widths = .{ 28, 11 } },
        .{ .fill = true, .weights = .{ 50, 50 }, .widths = .{ 20, 19 } },
    };
    for (cases) |case| {
        for (&cells, case.weights) |*cell, weight| cell.style.?.width.?.value = weight;
        try std.testing.expect(terminalPreferredColumns(&cells, 39, case.fill, &preferred));
        try std.testing.expectEqual(case.widths, [2]usize{ preferred[0].width, preferred[1].width });
    }
    cells[0].style.?.width.?.value = 51;
    // Integer floors fit eight columns, but the authored total is 101%.
    try std.testing.expect(!terminalPreferredColumns(&cells, 8, true, &preferred));
}

test "terminalPreferredColumns keeps the 48 1 48 spacer across resize" {
    const cells = [_]MTerminalTest.T.Cell{
        terminalPreferredColumnsFixture(48, &.{.{ .text = "LEFT" }}),
        terminalPreferredColumnsFixture(1, &.{}),
        terminalPreferredColumnsFixture(48, &.{.{ .text = "RIGHT" }}),
    };
    var table: model.Table = .{
        .geometry = .{ .width = .{ .unit = .percent, .value = 100 }, .cell_padding = 8, .cell_spacing = 8, .border = 1 },
        .rows = &.{.{ .cells = &cells }},
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]usize{ 100, 40, 100, 31 }) |columns| {
        out.clearRetainingCapacity();
        // The borderless owner has already spent its viewport insets at 31.
        if (columns == 31) table.geometry = .{ .width = .{ .unit = .percent, .value = 100 }, .border = 0 };
        try tableTextWidth(&out.writer, table, false, null, columns);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.written(), terminal_geometry_notice));
        const line = std.mem.sliceTo(out.written(), '\n');
        try std.testing.expectEqual(columns, terminal.cellWidth(line));
        if (columns == 31) {
            try std.testing.expectEqualStrings("   LEFT            RIGHT       ", line);
        } else {
            const right_start: usize = if (columns == 40) 32 else 62;
            try std.testing.expectEqual(right_start, std.mem.indexOf(u8, line, "RIGHT").?);
            try std.testing.expect(std.mem.indexOf(u8, line, "│    │") != null);
        }
    }
}

test "terminalPreferredColumns wraps each narrowed cell even when the natural grid fits" {
    const cells = [_]MTerminalTest.T.Cell{
        terminalPreferredColumnsFixture(20, &.{.{ .text = "ABCDEFGHIJK" }}),
        terminalPreferredColumnsFixture(40, &.{.{ .text = "abcdefghijklmnopqrstu" }}),
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try tableTextWidth(&out.writer, .{ .rows = &.{.{ .cells = &cells }} }, false, null, 59);
    try std.testing.expectEqualStrings("  │ ABCDEFGHIJ │ abcdefghijklmnopqrst │\n  │ K          │ u                    │\n\n", out.written());
}

test "terminalPreferredColumns fills an authored 100 percent table with one 48 percent cell" {
    var cell = terminalPreferredColumnsFixture(48, &.{});
    cell.blocks = &.{MTerminalTest.child};
    const table: model.Table = .{ .geometry = .{ .width = .{ .unit = .percent, .value = 100 } }, .rows = &.{.{ .cells = &.{cell} }} };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]usize{ 100, 31, 100 }) |columns| {
        out.clearRetainingCapacity();
        try tableTextWidth(&out.writer, table, false, null, columns);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.written(), terminal_geometry_notice));
        const line = std.mem.sliceTo(out.written(), '\n');
        try std.testing.expectEqual(columns, terminal.cellWidth(line));
        try std.testing.expect(std.mem.indexOf(u8, line, "KEPT TAIL") != null);
    }
}

test "terminalPreferredColumns refuses narrow and unsupported typed grids with complete fallback" {
    const T = MTerminalTest.T;
    const left = terminalPreferredColumnsFixture(48, &.{.{ .text = "LEFT" }});
    const right = terminalPreferredColumnsFixture(48, &.{.{ .text = "RIGHT" }});
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try tableTextWidth(&out.writer, .{ .rows = &.{.{ .cells = &.{left} }} }, false, null, 9);
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "  │ LEF │\n  │ T   │\n\n", out.written());
    for (0..8) |n| {
        var cell = left;
        switch (n) {
            0, 1 => {},
            2 => cell.colspan = 2,
            3 => cell.rowspan = 2,
            4 => cell.style.?.width.?.unit = .px,
            5 => cell.style.?.width.?.value = 60,
            6 => cell.style.?.width.?.value = 1,
            7 => {
                cell.spans = &.{};
                cell.nested_table = .{ .rows = &.{.{ .cells = &.{.{ .spans = left.spans }} }} };
            },
            else => unreachable,
        }
        const rows: []const T.Row = if (n == 1) &.{ .{ .cells = &.{left} }, .{ .cells = &.{right} } } else &.{.{ .cells = &.{ cell, right } }};
        out.clearRetainingCapacity();
        try tableTextWidth(&out.writer, .{ .rows = rows }, false, null, if (n == 0) null else 40);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), terminal_geometry_notice));
        for ([_][]const u8{ terminal_geometry_notice, "LEFT", "RIGHT" }) |text| {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), text));
        }
    }
}

test "terminalPreferredColumns discards staged wrapping after cluster overflow" {
    const cluster = "\u{915}\u{93e}\u{93e}\u{93e}";
    const cells = [_]MTerminalTest.T.Cell{
        terminalPreferredColumnsFixture(25, &.{.{ .text = "FIRST" }}),
        terminalPreferredColumnsFixture(25, &.{.{ .text = cluster }}),
    };
    var plain_cells = cells;
    for (&plain_cells) |*cell| cell.style = null;
    const a = std.testing.allocator;
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try tableTextWidth(&plain.writer, .{ .rows = &.{.{ .cells = &plain_cells }} }, false, null, 18);
    try std.testing.expect(terminal.cellWidth(cluster) > 2);
    try tableTextWidth(&out.writer, .{ .rows = &.{.{ .cells = &cells }} }, false, null, 18);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), terminal_geometry_notice));
    try std.testing.expectEqualStrings(plain.written(), out.written()[terminal_geometry_notice.len..]);
}

test "terminal preferred cell width visibly preserves complete table body actions and M data" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    for ([_]bool{false, true}) |is_list| for ([_]f32{0, 48, 150}) |amount| {
        const table: model.Table = .{ .style = .{ .width = .{ .unit = .percent, .value = 100 } }, .rows = &.{.{ .cells = &.{.{ .style = .{ .width = .{ .unit = .percent, .value = amount } }, .spans = MTerminalTest.child.spans }} }} };
        const block: model.Block = .{ .kind = if (is_list) .list_item else .table, .list_path = if (is_list) "*" else "", .depth = if (is_list) 1 else 0, .table = table };
        const entry: model.Entry = .{ .title = "cell preference unavailable", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            errdefer std.debug.print("CELL_WIDTH_TERMINAL list={} width={d} color={}\n", .{is_list, amount, color});
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit(); try entryText(&plain.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), terminal_geometry_notice));
            for ([_][]const u8{"KEPT", "TAIL"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), text));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer flow.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 80, .float_flow = &flow };
            try blocksTextProjected(&frame.writer, &.{block}, color, &projection);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
            const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, flow.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            for ([_][]const u8{"KEPT", "TAIL"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), text));
        }
        var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes); try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
    };
}

test "terminal automatic scrollport visibly refuses local geometry and keeps complete body actions and owner data" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    for ([_]T.ContainerStyle{ .{ .overflow = .auto }, .{ .overflow = .auto, .max_width = .{ .length = .{ .unit = .px, .value = 500 } }, .owner_font_scale = 0.9 } }) |style| {
        const block = MTerminalTest.box(style);
        const entry: model.Entry = .{ .title = "local scrollport unavailable", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{ block, .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "AFTER", .target = "Following" }} } } }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit(); try entryText(&plain.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), terminal_geometry_notice));
            for ([_][]const u8{"KEPT", "TAIL", "AFTER"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), text));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 40 }; defer flow.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 40, .float_flow = &flow };
            try blocksTextProjected(&frame.writer, entry.sections[0].blocks, color, &projection);
            const layout = try floatLayoutAlloc(a, frame.written(), 40, lines.items, flow.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
            for ([_][]const u8{"KEPT", "TAIL", "AFTER"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), text));
        }
        var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
    }
}

test "terminal base auto margins retain visible geometry refusal complete body actions and M data" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const zero: T.ContainerMargin = .{ .length = .{ .unit = .px, .value = 0 } };
    const style: T.ContainerStyle = .{ .margin_values = .{ .top = zero, .right = .auto, .bottom = zero, .left = .auto }, .background = .{ .rgb = "#dcdcdc" } };
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(style, 80));
    const blocks = [_]model.Block{MTerminalTest.box(style)};
    const entry: model.Entry = .{ .title = "base auto fallback", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &blocks }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    var text: std.Io.Writer.Allocating = .init(a); defer text.deinit(); try blocksText(&text.writer, &blocks, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), terminal_geometry_notice));
    for ([_][]const u8{ "KEPT", "TAIL" }) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), needle));
    var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec; const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
}


test "Figure table caption terminal fallback retains complete recursive source body actions JSON codec and refusal reports" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    var figure = FigureOutputTest.block(.paragraph).figure.?;
    figure.table_caption_layout = .{ .collapse = .collapse, .wrapper = .{}, .table_border = T.FigureBorderEdges.all(.none), .caption_border = T.FigureBorderEdges.all(.none),
        .media = .{ .strut = .{ .font_scale = 1.25, .language = "de", .direction = .ltr }, .vertical_align = .middle,
            .max_width = .{ .percent = 100, .subtract = .{ .unit = .px, .value = 8 } }, .positioning = .relative_auto,
            .after = .{ .width = .{ .unit = .px, .value = 15 }, .height = .{ .unit = .px, .value = 11 }, .side = .right,
                .inset = .{ .unit = .px, .value = 6 }, .bottom = .{ .unit = .px, .value = -11 },
                .paint = .{ .graphic = .magnify_clip_ltr_v1 } },
            .focus_outline = .{ .width = .{ .unit = .px, .value = 2 }, .color = .{ .kind = .rgb, .value = "#3366cc" },
                .radius = .{ .unit = .px, .value = 2 }, .offset = .{ .unit = .px, .value = 0 } } } };
    // The legacy fixture owns a map; that independent action graph is excluded
    // from the initial new mode, while its legacy-only controls remain intact.
    var map_out: std.Io.Writer.Allocating = .init(a); defer map_out.deinit();
    try std.testing.expectError(error.InvalidPresentation, blocksText(&map_out.writer, &.{.{ .kind = .paragraph, .figure = figure }}, false));
    figure.content.image.span.image.?.map = null;
    figure.table_caption_layout.?.caption_link_paint = .{
        .normal = .{ .foreground = "#3366cc", .underline = false }, .hover = .{ .foreground = "#3056a9", .underline = true },
        .active = .{ .foreground = "#233566", .underline = true }, .visited = .{ .foreground = "#6a60b0", .underline = false },
        .visited_hover = .{ .foreground = "#534fa3", .underline = true }, .visited_active = .{ .foreground = "#353262", .underline = true },
        .underline_on_focus = true, .focus_outline = .{ .width = .{ .unit = .px, .value = 2 },
            .color = .{ .kind = .rgb, .value = "#3366cc" }, .radius = .{ .unit = .px, .value = 2 }, .offset = .{ .unit = .px, .value = 0 } } };
    figure.caption = &.{}; figure.caption_blocks = &.{MTerminalTest.child};
    const direct: model.Block = .{ .kind = .paragraph, .figure = figure };
    const listed: model.Block = .{ .kind = .list_item, .depth = 1, .list_path = "*", .text_align = .center, .figure = figure };
    const flowed: model.Block = .{ .kind = .paragraph, .flow = &.{.{ .kind = .figure, .figure = figure }} };
    var parent = FigureOutputTest.block(.paragraph).figure.?;
    parent.caption = &.{}; parent.caption_blocks = &.{direct};
    const nested: model.Block = .{ .kind = .paragraph, .figure = parent };
    for ([_]model.Block{direct, listed, flowed, nested}) |block| {
        const entry: model.Entry = .{ .title = "table caption", .kind = .supplemental,
            .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }},
            .media = &.{.{ .file = "Map.svg", .kind = .image, .caption = "Map" }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
            try entryText(&out.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), terminal_geometry_notice));
            for ([_][]const u8{"KEPT", "TAIL"}) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), needle));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            try frame.writer.writeAll("PREFIX\n");
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer floats.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 80, .float_flow = &floats };
            try blocksTextProjected(&frame.writer, &.{block}, color, &projection);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
            const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, floats.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            for ([_][]const u8{"PREFIX", "KEPT", "TAIL"}) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
        }
        var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
        try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, decoded);
        try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(arena.allocator(), decoded));
    }
    var legacy = figure; legacy.table_caption_layout = null;
    var old: std.Io.Writer.Allocating = .init(a); defer old.deinit();
    try blocksText(&old.writer, &.{.{ .kind = .paragraph, .figure = legacy }}, false);
    try std.testing.expect(std.mem.indexOf(u8, old.written(), terminal_geometry_notice) == null);
    for ([_][]const u8{"KEPT", "TAIL"}) |needle| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, old.written(), needle));
    var invalid = direct;
    invalid.figure.?.frame_border = .{ .kind = .solid, .width = .{ .unit = .px, .value = 0 }, .color = .{ .kind = .transparent } };
    old.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidPresentation, blocksText(&old.writer, &.{invalid}, false));
    invalid = direct; invalid.figure.?.table_caption_layout.?.caption_link_paint.?.normal.foreground = "#ABCDEF";
    old.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidPresentation, blocksText(&old.writer, &.{invalid}, false));
}


test "terminal CSS pixel typography visibly preserves full owners actions colors reports and M codec" {
    const a = std.testing.allocator; const T = @import("blob_encoder").presentation_types;
    const spans = [_]model.Span{
        .{ .kind = .link, .target = "Target", .target_fragment = "kept", .text = "KEPT", .bold = true, .font_scale = 12, .font_scale_basis = .css_px },
        .{ .kind = .external_link, .target = "https://example.test/full", .text = " TAIL", .font_scale = 0.5, .font_scale_basis = .css_px },
    };
    const leaf: model.Block = .{ .kind = .paragraph, .spans = &spans };
    try std.testing.expect(containerUniformScale(leaf) == null);
    for (0..6) |owner| {
        const table: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &spans }} }} };
        const block: model.Block = switch (owner) {
            0 => leaf,
            1 => .{ .kind = .list_item, .list_path = "*", .depth = 1, .spans = &spans },
            2 => .{ .kind = .table, .table = table },
            3 => .{ .kind = .container, .container = .{ .style = .{ .line_height = .{ .multiplier = 2 } }, .blocks = &.{leaf} } },
            4 => .{ .kind = .paragraph, .flow = &.{ .{ .kind = .@"inline", .spans = spans[0..1] }, .{ .kind = .@"inline", .spans = spans[1..] } } },
            5 => .{ .kind = .list_item, .list_path = "*", .depth = 1, .table = table },
            else => unreachable,
        };
        const entry: model.Entry = .{ .title = "pixel fonts", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            errdefer std.debug.print("CSS_PX_TERMINAL owner={d} color={}\n", .{owner, color});
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try entryText(&plain.writer, entry, color);
            try std.testing.expect(std.mem.count(u8, plain.written(), terminal_geometry_notice) != 0);
            for ([_][]const u8{"KEPT", "TAIL"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), text));
            // A half CSS pixel is not a certified small/body multiplier.
            try std.testing.expect(std.mem.indexOf(u8, plain.written(), "\x1b[2m") == null);
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 100 }; defer flow.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 100, .float_flow = &flow };
            try blocksTextProjected(&frame.writer, &.{block}, color, &projection);
            const layout = try floatLayoutAlloc(a, frame.written(), 100, lines.items, flow.events.items, color); defer layout.deinit(a);
            try std.testing.expect(layout.unsupported != 0);
            for ([_][]const u8{"KEPT", "TAIL"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), text));
        }
        var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
        try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, decoded);
        try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(arena.allocator(), decoded));
    }
    for ([_]T.FontScaleBasis{ .context, .normal_body }) |basis| {
        var old: std.Io.Writer.Allocating = .init(a); defer old.deinit();
        try spansText(&old.writer, &.{.{ .text = "LEGACY", .font_scale = 0.5, .font_scale_basis = basis }}, true);
        try std.testing.expect(std.mem.indexOf(u8, old.written(), terminal_geometry_notice) == null);
        try std.testing.expect(std.mem.indexOf(u8, old.written(), "\x1b[2m") != null);
    }
    var invalid: std.Io.Writer.Allocating = .init(a); defer invalid.deinit();
    try std.testing.expectError(error.InvalidPresentation, spansText(&invalid.writer, &.{.{ .text = "invalid", .font_scale_basis = .css_px }}, false));
    for ([_]?f32{ null, -1 }) |magnitude| {
        const bad: model.Span = .{ .text = "bad", .font_scale = magnitude, .font_scale_basis = .css_px };
        const mixed = [_]model.Span{ spans[0], bad };
        try std.testing.expectError(error.InvalidPresentation, spansText(&invalid.writer, &mixed, false));
        const later: model.Block = .{ .kind = .paragraph, .flow = &.{
            .{ .kind = .@"inline", .spans = spans[0..1] }, .{ .kind = .@"inline", .spans = &.{bad} },
        } };
        try std.testing.expectError(error.InvalidPresentation, blocksText(&invalid.writer, &.{later}, false));
    }
}

test "terminal cell owned line height keeps complete empty nonempty nested body actions JSON codec and reports" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    for ([_]T.CellLineHeightValue{ .normal, .{ .multiplier = 0 }, .{ .multiplier = 1.25 }, .{ .length = .{ .value = 0.7, .font_scale_basis = .normal_body } }, .{ .length = .{ .value = 12.5, .font_scale_basis = .css_px } } }) |height| {
        const table: model.Table = .{ .rows = &.{.{ .cells = &.{
            .{ .style = .{ .line_height = .{ .height = height } }, .spans = &.{} },
            .{ .style = .{ .line_height = .{ .strut = .{ .font_scale = 0, .font_scale_basis = .normal_body }, .height = height } }, .spans = MTerminalTest.child.spans },
            .{ .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .text, .text = "NESTED", .font_scale = 2, .font_scale_basis = .normal_body }} }} },
        } }} };
        const block: model.Block = .{ .kind = .table, .table = table };
        const entry: model.Entry = .{ .title = "cell text metrics", .kind = .supplemental, .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{false, true}) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try entryText(&plain.writer, entry, color);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), terminal_geometry_notice));
            for ([_][]const u8{"KEPT", "TAIL", "NESTED"}) |text| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), text));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit(); try frame.writer.writeAll("PREFIX\n");
            const start = frame.written().len;
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer flow.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 80, .float_flow = &flow };
            try blocksTextProjected(&frame.writer, &.{block}, color, &projection);
            var count: usize = 0;
            for (flow.events.items) |event| if (event.kind == .projection_fallback) {
                count += 1; try std.testing.expectEqual(start, event.start); try std.testing.expectEqual(start, event.end);
            };
            try std.testing.expectEqual(@as(usize, 1), count);
            const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, flow.events.items, color); defer layout.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
        }
        var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
        try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
        try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, decoded);
        const reencoded = try codec.encodeAlloc(a, decoded); defer a.free(reencoded); try std.testing.expectEqualSlices(u8, bytes, reencoded);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after); try std.testing.expectEqualStrings(before, after);
    }
    var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
    const bad: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .style = .{ .line_height = .{ .height = .{ .length = .{ .value = 1, .font_scale_basis = .context } } } }, .spans = &.{} }} }} };
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&out.writer, bad, false, null, 80));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}


test "terminal automatic table margins visibly retain complete body actions and reject invalid direct style" {
    const a = std.testing.allocator;
    const zero: @import("blob_encoder").presentation_types.ContainerMargin = .{ .length = .{ .unit = .px, .value = 0 } };
    var table: model.Table = .{ .style = .{ .margin_values = .{ .top = zero, .right = .auto, .bottom = zero, .left = .auto }, .containing_direction = .ltr },
        .caption = &.{.{ .text = "CAPTION_COMPLETE" }},
        .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .kind = .link, .target = "Kept#part", .text = "BODY_COMPLETE" }} }} }} };
    var rendered: std.Io.Writer.Allocating = .init(a); defer rendered.deinit();
    var unbound = table; unbound.style.?.containing_direction = null;
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&rendered.writer, unbound, false, null, 60));
    try std.testing.expectEqual(@as(usize, 0), rendered.written().len);
    try tableTextWidth(&rendered.writer, table, false, null, 60);
    for ([_][]const u8{ terminal_geometry_notice, "CAPTION_COMPLETE", "BODY_COMPLETE" }) |text|
        try std.testing.expect(std.mem.indexOf(u8, rendered.written(), text) != null);
    try std.testing.expectEqualStrings("Kept#part", table.rows[0].cells[0].spans[0].target);
    try std.testing.expect(table.rows[0].cells[0].spans[0].target_fragment == null);
    table.style.?.margins = @import("blob_encoder").presentation_types.StyleEdges.all(.{ .unit = .px, .value = 0 });
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&rendered.writer, table, false, null, 60));
}


test "terminal Table block viewport visibly refuses pixel layout while preserving complete body actions JSON and codec" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const edge: T.ContainerMargin = .{ .length = .{ .unit = .em, .value = 0.2 } };
    const policy: T.TableBlockViewport = .{ .max_viewport_width_px = 639,
        .box_style = .{ .width = .{ .unit = .percent, .value = 70 },
            .margin_values = .{ .top = edge, .right = .auto, .bottom = edge, .left = .auto }, .containing_direction = .ltr },
        .box_sizing = .content_box, .max_width = .{ .unit = .percent, .value = 100 },
        .grid_style = .{ .collapse = .collapse }, .grid_direction = .rtl, .language = "ru" };
    const table: model.Table = .{ .block_viewport = &policy, .caption = &.{.{ .text = "CAPTION" }},
        .rows = &.{.{ .cells = &.{.{ .spans = MTerminalTest.child.spans }} }} };
    const block: model.Block = .{ .kind = .table, .table = table };
    const entry: model.Entry = .{ .title = "compiled table viewport", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    for ([_]bool{false, true}) |color| {
        var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
        try entryText(&text.writer, entry, color);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), terminal_geometry_notice));
        for ([_][]const u8{ "CAPTION", "KEPT", "TAIL" }) |kept|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), kept));
    }
    var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec;
    const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, decoded);
    try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(arena.allocator(), decoded));
    var invalid = policy; invalid.grid_style.collapse = .separate;
    var bad = table; bad.block_viewport = &invalid;
    var refused: std.Io.Writer.Allocating = .init(a); defer refused.deinit();
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&refused.writer, bad, false, null, 80));
    var legacy = table; legacy.block_viewport = null;
    var old: std.Io.Writer.Allocating = .init(a); defer old.deinit();
    try tableTextWidth(&old.writer, legacy, false, null, 80);
    try std.testing.expect(std.mem.indexOf(u8, old.written(), terminal_geometry_notice) == null);
}


test "terminal explicit Cell middle refuses graphical alignment without dropping any cell action or body" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const table: model.Table = .{ .caption = &.{.{ .text = "CAPTION" }},
        .rows = &.{.{ .cells = &.{.{ .style = .{ .vertical_align = .middle }, .spans = MTerminalTest.child.spans }} }} };
    const entry: model.Entry = .{ .title = "cell middle", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{.{ .kind = .table, .table = table }} }} };
    const before_json = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before_json);
    for ([_]bool{ false, true }) |color| {
        var rendered: std.Io.Writer.Allocating = .init(a); defer rendered.deinit();
        try entryText(&rendered.writer, entry, color);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.written(), terminal_geometry_notice));
        for ([_][]const u8{ "CAPTION", "KEPT", "TAIL" }) |kept|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.written(), kept));
    }
    var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before_json, after);
    const codec = @import("blob_encoder").presentation_codec;
    const bytes = try codec.encodeAlloc(a, T.Stored{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, decoded);
    try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(arena.allocator(), decoded));
    for ([_]?T.CellVerticalAlign{ null, .top }) |alignment| {
        var cell: T.Cell = .{ .spans = MTerminalTest.child.spans };
        if (alignment) |value| cell.style = .{ .vertical_align = value };
        const prior: model.Table = .{ .caption = table.caption, .rows = &.{.{ .cells = &.{cell} }} };
        var rendered: std.Io.Writer.Allocating = .init(a); defer rendered.deinit();
        try tableTextWidth(&rendered.writer, prior, false, null, 80);
        try std.testing.expect(std.mem.indexOf(u8, rendered.written(), terminal_geometry_notice) == null);
    }
}

test "terminal ordinary link paint is an explicit normal projection retaining complete text" {
    const T = @import("blob_encoder").presentation_types;
    const plain: T.LinkState = .{ .foreground = "#3366cc", .underline = false };
    const visited: T.LinkState = .{ .foreground = "#6a60b0", .underline = true };
    const paint: T.LinkPaint = .{ .normal = plain, .hover = visited, .active = visited, .hover_active = visited, .visited = visited, .visited_hover = visited, .visited_active = visited, .visited_hover_active = visited, .underline_on_focus = true };
    const spans = [_]model.Span{ .{ .kind = .link, .text = "KEPT", .target = "Original", .target_fragment = "Part", .trail = "s", .link_paint = paint },
        .{ .kind = .external_link, .text = "TAIL", .target = "https://example.test/full", .link_paint = paint } };
    var plain_out: std.Io.Writer.Allocating = .init(std.testing.allocator); defer plain_out.deinit();
    try spansText(&plain_out.writer, &spans, false);
    try std.testing.expectEqualStrings("[link state paint unavailable; showing normal state]\nKEPTsTAIL", plain_out.written());
    var colored: std.Io.Writer.Allocating = .init(std.testing.allocator); defer colored.deinit();
    try spansText(&colored.writer, &spans, true);
    try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[38;2;51;102;204m") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[38;2;106;96;176m") == null);
    try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[4m") == null);
    var old: std.Io.Writer.Allocating = .init(std.testing.allocator); defer old.deinit();
    try spansText(&old.writer, &.{.{ .kind = .link, .text = "OLD", .target = "Original" }}, false);
    try std.testing.expectEqualStrings("OLD", old.written());
}

test "terminal ordinary link projection refuses malformed state owner rather than guessing" {
    const T = @import("blob_encoder").presentation_types;
    const state: T.LinkState = .{ .foreground = "#3366cc", .underline = false };
    const paint: T.LinkPaint = .{ .normal = state, .hover = state, .active = state, .hover_active = state, .visited = state, .visited_hover = state, .visited_active = state, .visited_hover_active = state, .underline_on_focus = false };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator); defer out.deinit();
    try std.testing.expectError(error.InvalidPresentation, spansText(&out.writer, &.{.{ .kind = .text, .text = "BAD", .link_paint = paint }}, false));
}

const AuthoredRuleTerminalTest = struct {
    fn block(height: f32) model.Block {
        const zero: ContainerTypes.StyleLength = .{ .unit = .px, .value = 0 };
        return .{ .kind = .rule, .rule_style = .{ .height = .{ .unit = .px, .value = height }, .fill = .{ .rgb = "#a2a9b1" },
            .margins = .{ .top = .{ .unit = .em, .value = 0.2 }, .right = zero, .bottom = .{ .unit = .em, .value = 0.2 }, .left = zero } } };
    }
};

test "authored Rule terminal refuses unsupported geometry and preserves legacy null separator" {
    const a = std.testing.allocator;
    for ([_]f32{ 0, 1 }) |height| {
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        const block = AuthoredRuleTerminalTest.block(height);
        try std.testing.expectError(error.UnsupportedTerminalGeometry, blocksText(&frame.writer, &.{block}, false));
        try std.testing.expectEqual(@as(usize, 0), frame.written().len);
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines };
        try std.testing.expectError(error.UnsupportedTerminalGeometry, blocksTextProjected(&frame.writer, &.{block}, false, &projection));
        try std.testing.expectEqual(@as(usize, 0), frame.written().len);
    }
    var invalid = AuthoredRuleTerminalTest.block(-1);
    var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
    try std.testing.expectError(error.InvalidPresentation, blocksText(&frame.writer, &.{invalid}, false));
    invalid = AuthoredRuleTerminalTest.block(1); invalid.kind = .paragraph;
    try std.testing.expectError(error.InvalidPresentation, blocksText(&frame.writer, &.{invalid}, false));
    invalid = AuthoredRuleTerminalTest.block(1); invalid.spans = &.{.{ .text = "unowned" }};
    try std.testing.expectError(error.InvalidPresentation, blocksText(&frame.writer, &.{invalid}, false));
    try std.testing.expectEqual(@as(usize, 0), frame.written().len);
    try blocksText(&frame.writer, &.{.{ .kind = .rule }}, false);
    try std.testing.expectEqualStrings("────────────────────────\n", frame.written());
}

test "authored Rule terminal reports unavailable geometry without losing ordered body actions JSON or codec" {
    const a = std.testing.allocator;
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "BEFORE", .target = "Target", .target_fragment = "kept" }} },
        AuthoredRuleTerminalTest.block(1),
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .external_link, .text = "AFTER", .target = "https://example.test/full" }} },
    };
    const entry: model.Entry = .{ .title = "rule projection", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "body", .blocks = &blocks }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    const codec = @import("blob_encoder").presentation_codec;
    const encoded = try codec.encodeAlloc(a, ContainerTypes.Stored{ .entry = entry }); defer a.free(encoded);
    try std.testing.expectEqualStrings("DPRN", encoded[0..4]);
    // Active, staged, and inherited report sinks all retain the same refusal.
    for (0..3) |route| {
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer flow.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines,
            .float_flow = if (route == 0) &flow else null, .geometry_report = if (route == 1) &flow else null };
        if (route < 2) {
            try blocksTextProjected(&frame.writer, &blocks, false, &projection);
        } else {
            // A staged caption/cell carries a borrowed sink without a projection.
            try blocksTextInContext(&frame.writer, &blocks, false, null, .{ .container_report = &flow });
        }
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), "────────────────────────") == null);
        const left = std.mem.indexOf(u8, frame.written(), "BEFORE") orelse return error.TestUnexpectedResult;
        const middle = std.mem.indexOf(u8, frame.written(), terminal_geometry_notice) orelse return error.TestUnexpectedResult;
        const right = std.mem.indexOf(u8, frame.written(), "AFTER") orelse return error.TestUnexpectedResult;
        try std.testing.expect(left < middle and middle < right);
        try std.testing.expectEqual(@as(usize, 1), flow.events.items.len);
        try std.testing.expectEqualDeep(FlowEvent{ .kind = .projection_fallback, .start = middle, .end = middle }, flow.events.items[0]);
        const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, flow.events.items, false); defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
        try std.testing.expect(std.mem.indexOf(u8, layout.text, "BEFORE") != null);
        try std.testing.expect(std.mem.indexOf(u8, layout.text, "AFTER") != null);
    }
    // Inherited formatting must not turn the empty separator into a text line.
    var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
    var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
    var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer flow.events.deinit(a);
    var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .float_flow = &flow };
    try blocksTextInContext(&frame.writer, &.{blocks[1]}, false, &projection,
        .{ .container_alignment = .center, .container_line_height = .{ .multiplier = 2 } });
    try std.testing.expectEqualStrings(terminal_geometry_notice, frame.written());
    var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
    try std.testing.expectEqual(@as(usize, 1), targets.internal);
    try std.testing.expectEqual(@as(usize, 1), targets.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const reencoded = try codec.encodeAlloc(a, ContainerTypes.Stored{ .entry = entry }); defer a.free(reencoded);
    try std.testing.expectEqualSlices(u8, encoded, reencoded);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    try std.testing.expectEqualDeep(ContainerTypes.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), encoded, entry.title, .supplemental, null));
}

test "authored Rule inside Container fallback retains borrowed report and following body" {
    const a = std.testing.allocator;
    const blocks = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "BEFORE", .target = "Target", .target_fragment = "kept" }} },
        AuthoredRuleTerminalTest.block(1),
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .external_link, .text = "AFTER", .target = "https://example.test/full" }} },
    };
    const box: model.Block = .{ .kind = .container, .container = .{ .style = .{}, .blocks = &blocks } };
    try std.testing.expect(!ContainerTypes.legacyContainerMarginsSupported(box.container.?));
    const entry: model.Entry = .{ .title = "nested rule", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "body", .blocks = &.{box} }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    for ([_]bool{ false, true }) |report_only| {
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer flow.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines,
            .float_flow = if (report_only) null else &flow, .geometry_report = if (report_only) &flow else null };
        try blocksTextProjected(&frame.writer, &.{box}, false, &projection);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, frame.written(), terminal_geometry_notice));
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), "────────────────────────") == null);
        const left = std.mem.indexOf(u8, frame.written(), "BEFORE") orelse return error.TestUnexpectedResult;
        const middle = std.mem.lastIndexOf(u8, frame.written(), terminal_geometry_notice) orelse return error.TestUnexpectedResult;
        const right = std.mem.indexOf(u8, frame.written(), "AFTER") orelse return error.TestUnexpectedResult;
        try std.testing.expect(left < middle and middle < right);
        try std.testing.expectEqual(@as(usize, 2), flow.events.items.len);
        for (flow.events.items) |event| try std.testing.expect(event.kind == .projection_fallback);
        const layout = try floatLayoutAlloc(a, frame.written(), 80, lines.items, flow.events.items, false); defer layout.deinit(a);
        try std.testing.expectEqual(@as(usize, 2), layout.unsupported);
        try std.testing.expect(std.mem.indexOf(u8, layout.text, "BEFORE") != null);
        try std.testing.expect(std.mem.indexOf(u8, layout.text, "AFTER") != null);
    }
    var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
    try std.testing.expectError(error.UnsupportedTerminalGeometry, blocksText(&plain.writer, &.{box}, false));
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "────────────────────────") == null);
    var targets: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
    try std.testing.expectEqual(@as(usize, 1), targets.internal);
    try std.testing.expectEqual(@as(usize, 1), targets.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec;
    const stored: ContainerTypes.Stored = .{ .entry = entry };
    const bytes = try codec.encodeAlloc(a, stored); defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    try std.testing.expectEqualDeep(stored, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
}

test "terminal authored inline projection keeps empty owner text actions annotation and O codec" {
    const T = @import("blob_encoder").presentation_types;
    const spans = [_]model.Span{
        .{ .superscript = true, .inline_style = .{ .line_height = .{ .font_relative = .{ .factor = 1, .font = .{ .superscript = true } } } } },
        .{ .kind = .link, .text = "Joyo", .target = "Original", .tooltip = "meaning", .explanation = "meaning",
            .inline_style = .{ .decoration = .{ .style = .dotted } } },
        .{ .text = "TAIL" },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator); defer out.deinit();
    try spansText(&out.writer, &spans, false);
    try std.testing.expectEqualStrings("[authored inline typography unavailable; preserving semantic text]\nJoyoTAIL", out.written());
    var old: std.Io.Writer.Allocating = .init(std.testing.allocator); defer old.deinit();
    try spansText(&old.writer, &.{.{ .text = "OLD" }}, false);
    try std.testing.expectEqualStrings("OLD", old.written());
    const stored: T.Stored = .{ .entry = .{ .title = "inline", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "body", .blocks = &.{.{ .kind = .paragraph, .spans = &spans }} }} } };
    const codec = @import("blob_encoder").presentation_codec;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const bytes = try codec.encodeAlloc(arena.allocator(), stored);
    try std.testing.expectEqualStrings(codec.inline_styles_magic, bytes[0..4]);
    try std.testing.expectEqualDeep(stored, try codec.decodeAlloc(arena.allocator(), bytes, "inline", .supplemental, null));
}

test "terminal refuses ordinary root geometry before output while preserving the semantic model" {
    const a = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(a); defer output.deinit();
    var entry: model.Entry = .{ .title = "body", .kind = .citations, .body_adjoining = .ordinary,
        .sections = &.{.{ .level = 2, .title = "", .blocks = &.{.{ .kind = .paragraph,
            .spans = &.{.{ .kind = .link, .text = "kept", .target = "Kept" }} }} }} };
    try std.testing.expectError(error.UnsupportedBodyAdjoining, entryText(&output.writer, entry, false));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expectError(error.UnsupportedBodyAdjoining, entryTextFolded(&output, entry, false, .{}, &.{}, 0));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expectEqualStrings("Kept", entry.sections[0].blocks[0].spans[0].target);
    entry.body_adjoining = null;
    try entryText(&output.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "kept") != null);
}


test "terminal explicit font families preserve complete semantic text actions and codec" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    const families = [_]T.ContainerFontFamily{
        .sans_serif,
        .{ .stack = .{ .names = &.{ "Authored Font", "Second Font" }, .fallback = .serif } },
        // An empty preference list is the valid generic fallback alone.
        .{ .stack = .{ .names = &.{}, .fallback = .serif } },
    };
    for (families) |family| {
        const display = [_]model.Span{.{ .text = "DISPLAY", .font_family = family }};
        const preamble = [_]model.Span{.{ .text = "PREAMBLE", .font_family = family }};
        const body = [_]model.Span{
            .{ .kind = .link, .text = "BODY", .trail = " TRAIL", .target = "Target", .target_fragment = "kept", .font_family = family },
            .{ .kind = .external_link, .text = " EXTERNAL", .target = "https://example.test/full", .font_family = family },
        };
        const caption = [_]model.Span{.{ .text = "CAPTION", .font_family = family }};
        const cell = [_]model.Span{.{ .text = "CELL", .font_family = family }};
        const reference = [_]model.Span{.{ .text = "REFERENCE", .font_family = family }};
        const entry: model.Entry = .{
            .title = "entry", .kind = .citations, .display_title = &display, .preamble_spans = &preamble,
            .sections = &.{.{ .level = 2, .title = "Body heading", .blocks = &.{
                .{ .kind = .paragraph, .spans = &body },
                .{ .kind = .table, .table = .{ .caption = &caption, .rows = &.{.{ .cells = &.{.{ .spans = &cell }} }} } },
            } }},
            .references = &.{.{ .number = 1, .group_number = 1, .spans = &reference }},
        };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
        for ([_]bool{ false, true }) |color| {
            for ([_]bool{ false, true }) |folded| {
                var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
                if (folded) {
                    const selected = try entryTextFolded(&out, entry, color, .{ .details = true }, &.{}, 0);
                    try std.testing.expect(selected >= terminal_font_family_notice.len);
                    try std.testing.expect(std.mem.startsWith(u8, out.written()[selected..], if (color) "\x1b[1m> Body heading" else "> Body heading"));
                } else try entryText(&out.writer, entry, color);
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), terminal_font_family_notice));
                for ([_][]const u8{ "DISPLAY", "PREAMBLE", "BODY", "TRAIL", "EXTERNAL", "CAPTION", "CELL", "REFERENCE" }) |text|
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), text));
                // Authored family names are metadata, never terminal font commands.
                try std.testing.expect(std.mem.indexOf(u8, out.written(), "Authored Font") == null);
            }
        }
        var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.internal);
        try std.testing.expectEqual(@as(usize, 1), actions.external);
        const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        const stored: T.Stored = .{ .entry = entry };
        const encoded = try codec.encodeAlloc(a, stored); defer a.free(encoded);
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        try std.testing.expectEqualDeep(stored, try codec.decodeAlloc(arena.allocator(), encoded, entry.title, entry.kind, null));
    }
    // Existing plain output remains byte-identical and receives no notice.
    var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
    try entryText(&plain.writer, .{ .title = "old", .kind = .citations }, false);
    try std.testing.expectEqualStrings("old  / citations\n", plain.written());
    // An empty individual name is invalid; an empty list above is valid.
    const invalid: T.Stored = .{ .entry = .{ .title = "bad", .kind = .citations,
        .display_title = &.{.{ .text = "kept", .font_family = .{ .stack = .{ .names = &.{""}, .fallback = .serif } } }} } };
    if (codec.encodeAlloc(a, invalid)) |unexpected| {
        a.free(unexpected);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InvalidPresentation, err);
}

test "terminal rejects new heading style before partial output without mutating data" {
    const a = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(a); defer output.deinit();
    var entry: model.Entry = .{ .title = "heading", .kind = .citations };
    const T = @import("blob_encoder").presentation_types;
    const zero: T.StyleLength = .{ .unit = .px, .value = 0 };
    const edges: T.StyleEdges = .{ .top = zero, .right = zero, .bottom = zero, .left = zero };
    entry.sections = &.{.{ .level = 2, .title = "Heading", .heading_style = .{
        .box = .{ .margins = edges, .padding = edges, .border = .none, .owner_font_scale = 1,
            .line_height = .normal, .clear = .none, .font_family = .sans_serif },
        .font = .{ .font_scale = 1, .font_scale_basis = .normal_body, .language = "th" }, .direction = .ltr,
    }, .blocks = &.{.{ .kind = .heading, .level = 2, .spans = &.{.{ .kind = .link, .text = "Heading", .target = "Kept" }} }} }};
    try std.testing.expectError(error.UnsupportedSectionHeadingStyle, entryText(&output.writer, entry, false));
    try std.testing.expectError(error.UnsupportedSectionHeadingStyle, entryTextFolded(&output, entry, false, .{}, &.{}, 0));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    entry.sections = &.{.{ .level = 2, .title = "body", .blocks = &.{.{ .kind = .paragraph,
        .spans = &.{.{ .kind = .link, .text = "kept", .target = "Kept" }} }} }};
    try entryText(&output.writer, entry, false);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "kept") != null);
}

test "terminal paired responsive Table refuses geometry while preserving body actions JSON and codec" {
    const a = std.testing.allocator; const T = MTerminalTest.T;
    const policy: T.TableBlockViewport = .{ .max_viewport_width_px = 639,
        .box_style = .{ .margins = T.StyleEdges.all(.{ .unit = .em, .value = 0 }), .clear = .right },
        .box_sizing = .border_box, .max_width = .{ .unit = .percent, .value = 100 },
        .grid_style = .{ .collapse = .collapse }, .grid_direction = .ltr, .language = "de", .focus_paint = .{ .mode = .ua_auto } };
    const table: model.Table = .{ .block_viewport = &policy,
        .float_viewport = .{ .max_viewport_width_px = 639, .containing_direction = .rtl, .grid_direction = .ltr, .language = "de" },
        .style = .{ .float_side = .right, .margins = T.StyleEdges.all(.{ .unit = .em, .value = 0.4 }) },
        .rows = &.{.{ .cells = &.{.{ .spans = MTerminalTest.child.spans }} }} };
    const block: model.Block = .{ .kind = .table, .table = table };
    const entry: model.Entry = .{ .title = "compiled table viewport", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{block} }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    for ([_]bool{false, true}) |color| {
        var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
        try entryText(&text.writer, entry, color);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), terminal_geometry_notice));
        for ([_][]const u8{ "KEPT", "TAIL" }) |kept|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), kept));
    }
    var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.internal); try std.testing.expectEqual(@as(usize, 1), actions.external);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec;
    const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings(codec.body_adjoining_magic, bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, decoded);
    try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(arena.allocator(), decoded));
    var invalid = policy; invalid.grid_style.collapse = .separate;
    var bad = table; bad.block_viewport = &invalid;
    var refused: std.Io.Writer.Allocating = .init(a); defer refused.deinit();
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&refused.writer, bad, false, null, 80));
    try std.testing.expectEqual(@as(usize, 0), refused.written().len);
    try tableTextWidth(&refused.writer, table, false, null, 80);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, refused.written(), terminal_geometry_notice));
    for ([_][]const u8{ "KEPT", "TAIL" }) |kept|
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, refused.written(), kept));
    const direct_after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(direct_after);
    try std.testing.expectEqualStrings(before, direct_after);
}


test "Q Table corners survive shared JSON and text output without losing action body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    const px = T.StyleLength{ .unit = .px, .value = 8 };
    const table: model.Table = .{ .geometry = .{ .cell_spacing = 2, .cell_padding = 1 },
        .style = .{ .collapse = .separate, .border = .none,
            .corner_radii = .{ .top_left = px, .top_right = px, .bottom_right = px,
                .bottom_left = .{ .unit = .px, .value = 0 } } },
        .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .kind = .link, .text = "KEPT_Q_BODY", .target = "Exact target" }} }} }} };
    const source: T.Stored = .{ .entry = .{ .title = "Q output", .kind = .citations,
        .sections = &.{.{ .level = 0, .title = "", .blocks = &.{.{ .kind = .table, .table = table }} }} } };
    const bytes = try codec.encodeBuildAlloc(a, source.entry.display_title, source.entry.sections,
        source.entry.organization, source.entry.references, source.entry.media);
    try std.testing.expectEqualStrings("DPRQ", bytes[0..4]);
    var ordinary = try model.fromRecord(a, .{ .citations = .{ .title = source.entry.title, .payload = bytes } }); defer ordinary.deinit();
    const stored: T.Stored = .{ .entry = ordinary.entry };
    try std.testing.expectEqualDeep(source, stored);
    var json_out: std.Io.Writer.Allocating = .init(a); defer json_out.deinit();
    try json(&json_out.writer, .{ .operation = .lookup, .query = "Q output", .kind = .citations,
        .language = null, .record_count = 1, .total_matches = 1, .entries = &.{stored.entry} });
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json_out.written(), .{}); defer parsed.deinit();
    const emitted = parsed.value.object.get("entries").?.array.items[0];
    const entry_json = try std.json.Stringify.valueAlloc(a, emitted, .{});
    const entry = try std.json.parseFromSlice(model.Entry, a, entry_json, .{}); defer entry.deinit();
    try std.testing.expectEqualDeep(stored.entry, entry.value);
    try std.testing.expect(std.mem.indexOf(u8, json_out.written(), "corner_radii") != null);
    var text_out: std.Io.Writer.Allocating = .init(a); defer text_out.deinit();
    try tableText(&text_out.writer, entry.value.sections[0].blocks[0].table.?, false, null);
    try std.testing.expect(std.mem.indexOf(u8, text_out.written(), "KEPT_Q_BODY") != null);
    try std.testing.expectEqualStrings("Exact target", entry.value.sections[0].blocks[0].table.?.rows[0].cells[0].spans[0].target);
}

test "R intrinsic Table terminal refusal preserves complete cells actions and immutable JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const T = @import("blob_encoder").presentation_types; const codec = @import("blob_encoder").presentation_codec;
    const zero = T.StyleEdges.all(.{ .unit = .px, .value = 0 });
    const policy: T.TableBlockViewport = .{ .max_viewport_width_px = 639,
        .box_style = .{ .border = .none, .margins = zero }, .box_sizing = .border_box,
        .max_width = .{ .unit = .percent, .value = 100 }, .grid_style = .{ .collapse = .collapse },
        .grid_direction = .ltr, .language = "ku", .focus_paint = .{ .mode = .ua_auto },
        .intrinsic_containing_direction = .rtl };
    const table: T.Table = .{ .geometry = .{ .border = 1, .cell_padding = 4, .cell_spacing = 0 },
        .style = .{ .border = .none, .collapse = .collapse, .margins = zero }, .block_viewport = &policy,
        .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .kind = .link, .text = "R_BODY", .target = "Exact target" }} },
            .{ .spans = &.{.{ .text = "R_TAIL" }} }} }} };
    const source: T.Stored = .{ .entry = .{ .title = "R output", .kind = .citations,
        .sections = &.{.{ .level = 0, .title = "", .blocks = &.{.{ .kind = .table, .table = table }} }} } };
    const bytes = try codec.encodeAlloc(a, source); try std.testing.expectEqualStrings("DPRR", bytes[0..4]);
    var ordinary = try model.fromRecord(a, .{ .citations = .{ .title = source.entry.title, .payload = bytes } }); defer ordinary.deinit();
    try std.testing.expectEqualDeep(source.entry, ordinary.entry);
    const before = try std.json.Stringify.valueAlloc(a, ordinary.entry, .{});
    var text_out: std.Io.Writer.Allocating = .init(a); defer text_out.deinit();
    try tableTextWidth(&text_out.writer, ordinary.entry.sections[0].blocks[0].table.?, false, null, 80);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text_out.written(), terminal_geometry_notice));
    for ([_][]const u8{ "R_BODY", "R_TAIL" }) |body|
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text_out.written(), body));
    try std.testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, ordinary.entry, .{}));
    var bad = table; var invalid = policy; invalid.intrinsic_containing_direction = null; bad.block_viewport = &invalid;
    var refused: std.Io.Writer.Allocating = .init(a); defer refused.deinit();
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&refused.writer, bad, false, null, 80));
    try std.testing.expectEqual(@as(usize, 0), refused.written().len);
}

test "R Rule clear terminal refusal preserves explicit sides margins and adjacent actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const Targets = struct {
        internal: usize = 0,
        external: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| switch (span.kind) {
                .link => {
                    try std.testing.expectEqualStrings("BEFORE", span.text);
                    try std.testing.expectEqualStrings("Before", span.target);
                    try std.testing.expectEqualStrings("kept", span.target_fragment orelse return error.TestUnexpectedResult);
                    self.internal += 1;
                },
                .external_link => {
                    try std.testing.expectEqualStrings("AFTER", span.text);
                    try std.testing.expectEqualStrings("https://example.test/after", span.target);
                    try std.testing.expect(span.target_fragment == null);
                    self.external += 1;
                },
                else => return error.TestUnexpectedResult,
            };
            return false;
        }
    };
    inline for (comptime std.meta.tags(ContainerTypes.FigureClear)) |clear| {
        var rule = AuthoredRuleTerminalTest.block(1); rule.rule_style.?.clear = clear;
        const blocks = [_]model.Block{
            .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "BEFORE", .target = "Before", .target_fragment = "kept" }} },
            rule,
            .{ .kind = .paragraph, .spans = &.{.{ .kind = .external_link, .text = "AFTER", .target = "https://example.test/after" }} },
        };
        const entry: model.Entry = .{ .title = "clear", .kind = .supplemental,
            .sections = &.{.{ .level = 0, .title = "", .blocks = &blocks }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{});
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        try std.testing.expectError(error.UnsupportedTerminalGeometry, blocksText(&frame.writer, &.{rule}, false));
        try std.testing.expectEqual(@as(usize, 0), frame.written().len);
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 80 }; defer flow.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .float_flow = &flow };
        try blocksTextProjected(&frame.writer, &blocks, false, &projection);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), "BEFORE").? < std.mem.indexOf(u8, frame.written(), terminal_geometry_notice).?);
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), terminal_geometry_notice).? < std.mem.indexOf(u8, frame.written(), "AFTER").?);
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), "────────────────────────") == null);
        try std.testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, entry, .{}));
        var targets: Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 1), targets.internal); try std.testing.expectEqual(@as(usize, 1), targets.external);
        const codec = @import("blob_encoder").presentation_codec;
        const bytes = try codec.encodeAlloc(a, ContainerTypes.Stored{ .entry = entry });
        try std.testing.expectEqualStrings("DPRR", bytes[0..4]);
        try std.testing.expectEqualDeep(entry, (try codec.decodeAlloc(a, bytes, "clear", .supplemental, null)).entry);
    }
}


test "R image action paint terminal states its focus limit without tinting the bitmap placeholder or losing actions" {
    const T = @import("blob_encoder").presentation_types;
    const normal: T.LinkState = .{ .foreground = "#123456", .underline = true };
    const other: T.LinkState = .{ .foreground = "#654321", .underline = false };
    const paint: T.LinkPaint = .{ .normal = normal, .hover = other, .active = other, .hover_active = normal,
        .visited = other, .visited_hover = normal, .visited_active = other, .visited_hover_active = normal,
        .underline_on_focus = true };
    for ([_]bool{ false, true }) |outlined| {
        var policy = paint;
        if (outlined) policy.focus_outline = .{ .width = .{ .unit = .px, .value = 2 },
            .color = .{ .kind = .rgb, .value = "#3366cc" }, .radius = .{ .unit = .px, .value = 0 },
            .offset = .{ .unit = .px, .value = 1 } };
        const source_spans = [_]model.Span{
            .{ .kind = .text, .text = "BEFORE" },
            .{ .kind = .link, .target = "File:Arrow.png", .image = .{ .file = "Arrow.png", .width_px = 30 },
                .foreground = normal.foreground, .underline = normal.underline, .link_paint = policy },
            .{ .kind = .external_link, .text = "AFTER", .target = "https://example.test/after" },
        };
        var plain: std.Io.Writer.Allocating = .init(std.testing.allocator); defer plain.deinit();
        try spansText(&plain.writer, &source_spans, false);
        try std.testing.expectEqualStrings("Image focus styling is not shown in this text view.\nBEFORE[image]AFTER", plain.written());
        var colored: std.Io.Writer.Allocating = .init(std.testing.allocator); defer colored.deinit();
        try spansText(&colored.writer, &source_spans, true);
        try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[38;2;18;52;86m") == null);
        try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[4m") == null);
        const Actions = struct {
            image: usize = 0, external: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                for (values) |value| {
                    if (value.image != null) {
                        try std.testing.expectEqualStrings("File:Arrow.png", value.target);
                        self.image += 1;
                    } else if (value.kind == .external_link) {
                        try std.testing.expectEqualStrings("https://example.test/after", value.target);
                        self.external += 1;
                    }
                }
                return false;
            }
        };
        var actions: Actions = .{};
        _ = try visitEntrySpanLists(.{ .title = "image", .kind = .supplemental, .preamble_spans = &source_spans }, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.image);
        try std.testing.expectEqual(@as(usize, 1), actions.external);
        var legacy = source_spans; legacy[1].link_paint = null;
        var old: std.Io.Writer.Allocating = .init(std.testing.allocator); defer old.deinit();
        try spansText(&old.writer, &legacy, false);
        try std.testing.expectEqualStrings("BEFORE[image]AFTER", old.written());
    }
}


const RubyTerminalTest = struct {
    fn owner(a: std.mem.Allocator, base: []const model.Span, reading: []const model.Span,
        before: []const model.Span, after: []const model.Span) !model.Span
    {
        const ruby = try a.create(RubyTypes.Ruby(model.Span));
        const segments = try a.alloc(RubyTypes.RubySegment(model.Span), 1);
        const bases = try a.alloc(RubyTypes.RubyBase(model.Span), 1);
        const annotations = try a.alloc(RubyTypes.RubyAnnotation(model.Span), 1);
        bases[0] = .{ .owner = .{ .font = .{} }, .spans = base };
        annotations[0] = .{ .owner = .{ .font = .{} }, .base_start = 0, .base_count = 1, .level = 0, .spans = reading,
            .fallback_before = before, .fallback_after = after, .explicit_fallback = before.len != 0 or after.len != 0 };
        segments[0] = .{ .bases = bases, .annotations = annotations };
        ruby.* = .{ .segments = segments };
        return .{ .text = "", .ruby = ruby };
    }
};

test "typed Ruby terminal fallback retains rich bases readings explicit rp and semantic actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const owner = try RubyTerminalTest.owner(a,
        &.{.{ .kind = .link, .text = "漢", .target = "Base", .target_fragment = "part", .bold = true }},
        &.{.{ .kind = .external_link, .text = "かん", .target = "https://example.test/reading", .italic = true }}, &.{}, &.{});
    const values = [_]model.Span{ .{ .text = "before " }, owner, .{ .text = " after" } };
    var text: std.Io.Writer.Allocating = .init(a);
    try spansText(&text.writer, &values, false);
    try std.testing.expectEqualStrings("before 漢（かん） after", text.written());
    var styled: std.Io.Writer.Allocating = .init(a);
    try spansText(&styled.writer, &values, true);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[1m") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled.written(), "\x1b[3m") != null);
    const Targets = struct {
        base: usize = 0,
        reading: usize = 0,
        fn spans(self: *@This(), items: []const model.Span) !bool {
            for (items) |span| {
                if (std.mem.eql(u8, span.target, "Base")) {
                    try std.testing.expectEqualStrings("part", span.target_fragment.?);
                    try std.testing.expect(span.bold); self.base += 1;
                }
                if (std.mem.eql(u8, span.target, "https://example.test/reading")) {
                    try std.testing.expect(span.italic); self.reading += 1;
                }
            }
            return false;
        }
    };
    var targets: Targets = .{};
    _ = try visitEntrySpanLists(.{ .title = "Ruby", .kind = .supplemental, .preamble_spans = &values }, &targets);
    try std.testing.expectEqual(@as(usize, 1), targets.base);
    try std.testing.expectEqual(@as(usize, 1), targets.reading);
    const explicit = try RubyTerminalTest.owner(a, &.{.{ .text = "字" }}, &.{.{ .text = "じ" }},
        &.{.{ .kind = .link, .text = "(", .target = "Opening", .underline = true }}, &.{.{ .text = ")" }});
    var rp: std.Io.Writer.Allocating = .init(a);
    try spansText(&rp.writer, &.{explicit}, false);
    try std.testing.expectEqualStrings("字(じ)", rp.written());
}

test "typed Ruby terminal empty readings nested owners and headings never disappear or duplicate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const empty = try RubyTerminalTest.owner(a, &.{.{ .text = "字" }}, &.{}, &.{}, &.{});
    var text: std.Io.Writer.Allocating = .init(a);
    try spansText(&text.writer, &.{empty}, false);
    try std.testing.expectEqualStrings("字", text.written());
    const inner = try RubyTerminalTest.owner(a, &.{.{ .text = "語" }}, &.{.{ .text = "ご" }}, &.{}, &.{});
    const outer = try RubyTerminalTest.owner(a, &.{inner}, &.{.{ .text = "term" }}, &.{}, &.{});
    var nested: std.Io.Writer.Allocating = .init(a);
    try spansText(&nested.writer, &.{outer}, false);
    try std.testing.expectEqualStrings("語（ご）（term）", nested.written());
    const same = try RubyTerminalTest.owner(a, &.{.{ .text = "字" }}, &.{.{ .text = "字" }}, &.{}, &.{});
    var plain: std.Io.Writer.Allocating = .init(a);
    try spansPlainText(&plain.writer, &.{same});
    try std.testing.expectEqualStrings("字（字）", plain.written());
    const heading_values = [_]model.Span{ .{ .text = "\xc2\xa0 " }, same, .{ .text = " \xc2\xa0" } };
    const blocks = [_]model.Block{.{ .kind = .heading, .level = 2, .spans = &heading_values }};
    const section: model.Section = .{ .title = "字（字）", .level = 2, .blocks = &blocks };
    try std.testing.expect(sectionHeadingCompanion(section) != null);
    var heading: std.Io.Writer.Allocating = .init(a);
    try sectionTextProjected(&heading.writer, section, false, null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, heading.written(), "字（字）"));
}

test "typed Ruby owner layout notices survive empty reading while flat terminal bytes remain unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var owner = try RubyTerminalTest.owner(a, &.{.{ .text = "base" }}, &.{}, &.{}, &.{});
    owner.inline_style = .{ .line_height = .{ .font_relative = .{ .factor = 1.2, .font = .{} } } };
    var text: std.Io.Writer.Allocating = .init(a);
    try spansText(&text.writer, &.{owner}, false);
    try std.testing.expectEqualStrings("[authored inline typography unavailable; preserving semantic text]\nbase", text.written());
    const flat = [_]model.Span{ .{ .text = "old " }, .{ .kind = .link, .text = "link", .target = "Kept", .trail = "s" } };
    var old: std.Io.Writer.Allocating = .init(a);
    try spansText(&old.writer, &flat, false);
    try std.testing.expectEqualStrings("old links", old.written());
    var noalloc = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var view = try RubyFallbackView.init(noalloc.allocator(), &flat); defer view.deinit();
    try std.testing.expect(!view.owned and view.values.ptr == flat[0..].ptr);
}

test "typed Ruby temporary terminal leaf view preserves input through every allocation failure" {
    const ruby: RubyTypes.Ruby(model.Span) = .{ .segments = &.{.{ .bases = &.{.{ .owner = .{ .font = .{} }, .spans = &.{.{ .text = "base" }} }},
        .annotations = &.{.{ .owner = .{ .font = .{} }, .base_start = 0, .base_count = 1, .level = 0, .spans = &.{.{ .text = "reading" }} }} }} };
    const values = [_]model.Span{.{ .text = "", .ruby = &ruby }};
    const Run = struct {
        fn call(a: std.mem.Allocator, original: []const model.Span) !void {
            var view = try RubyFallbackView.init(a, original); defer view.deinit();
            try std.testing.expectEqual(@as(usize, 4), view.values.len);
            try std.testing.expectEqualStrings("base", view.values[0].text);
            try std.testing.expect(original[0].ruby != null and original[0].text.len == 0);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.call, .{values[0..]});
}

test "native deep table text and action walks preserve deepest leaf at explicit capacity boundaries" {
    const T = @import("blob_encoder").presentation_types;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Visitor = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.kind == .link) {
                try std.testing.expectEqualStrings("DEEP", span.text);
                try std.testing.expectEqualStrings("DeepTarget", span.target);
                try std.testing.expectEqualStrings("leaf", span.target_fragment orelse return error.TestUnexpectedResult);
                self.count += 1;
            };
            return false;
        }
    };
    for ([_]usize{ 16, 17, 20, 32, 33 }) |depth| {
        for ([_]bool{ false, true }) |ordered| {
            var table: T.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{
                .{ .kind = .link, .text = "DEEP", .target = "DeepTarget", .target_fragment = "leaf" },
            } }} }} };
            for (1..depth) |_| {
                const cells = try a.alloc(T.Cell, 1);
                if (ordered) {
                    const blocks = try a.alloc(T.Block, 1);
                    blocks[0] = .{ .kind = .table, .table = table };
                    cells[0] = .{ .blocks = blocks };
                } else cells[0] = .{ .nested_table = table };
                const rows = try a.alloc(T.Row, 1);
                rows[0] = .{ .cells = cells };
                table = .{ .rows = rows };
            }
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var visitor: Visitor = .{};
            var captions = try VisibleMediaCaptions.init(a, &.{.{ .file = "depth-control.ogg", .kind = .audio, .caption = "" }}, true);
            if (depth == 33) {
                try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&out.writer, table, false, null, 100));
                try std.testing.expectError(error.InvalidPresentation, visitTableSpanLists(table, &visitor));
                try std.testing.expectError(error.InvalidPresentation, captions.observeBlocks(&.{.{ .kind = .table, .table = table }}));
                continue;
            }
            var stage: []const u8 = "wide text";
            errdefer std.debug.print("deep table depth={d} ordered={} stage={s} rendered={s}\n", .{ depth, ordered, stage, out.written() });
            var table_calls: usize = 0;
            try tableTextWidthInContext(&out.writer, table, false, null, 300, 0, null, .{ .table_calls = &table_calls });
            try std.testing.expect(table_calls <= 4 * depth * depth);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "DEEP"));
            stage = "wrapped text";
            out.clearRetainingCapacity();
            table_calls = 0;
            try tableTextWidthInContext(&out.writer, table, false, null, 100, 0, null, .{ .table_calls = &table_calls });
            try std.testing.expect(table_calls <= 4 * depth * depth);
            // This fixture's only D/E/P glyphs are its one leaf. A narrow
            // projection may wrap that word, but cannot lose or duplicate it.
            var visible_leaf: std.ArrayList(u8) = .empty;
            defer visible_leaf.deinit(a);
            for (out.written()) |byte| if (byte == 'D' or byte == 'E' or byte == 'P') try visible_leaf.append(a, byte);
            try std.testing.expectEqualStrings("DEEP", visible_leaf.items);
            var lines = std.mem.splitScalar(u8, out.written(), '\n');
            while (lines.next()) |line| try std.testing.expect(terminal.cellWidth(line) <= 100);
            stage = "action visitor";
            _ = try visitTableSpanLists(table, &visitor);
            try std.testing.expectEqual(@as(usize, 1), visitor.count);
            stage = "media visitor";
            try captions.observeBlocks(&.{.{ .kind = .table, .table = table }});
            try std.testing.expect(!captions.seen[0]);
        }
    }
}

test "shared stacked tables preserve captions cell coordinates spans and ordered boundaries" {
    const T = @import("blob_encoder").presentation_types;
    const leaf: T.Table = .{ .caption = &.{.{ .text = "child-caption" }}, .rows = &.{.{ .cells = &.{
        .{ .spans = &.{.{ .kind = .link, .text = "leaf-body", .target = "Leaf" }} },
    } }} };
    const table: T.Table = .{ .caption = &.{.{ .text = "root-caption" }}, .rows = &.{
        .{ .cells = &.{ .{ .colspan = 2, .rowspan = 2, .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "before-child" }} },
            .{ .kind = .table, .table = leaf },
            .{ .kind = .paragraph, .spans = &.{.{ .text = "after-child" }} },
        } }, .{ .spans = &.{.{ .text = "first-third" }} } } },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "second-third" }} }} },
    } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var calls: usize = 0;
    try tableTextWidthInContext(&out.writer, table, false, null, 100, 0, null,
        .{ .stacked_tables = true, .table_calls = &calls });
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "root-caption"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "child-caption"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "table depth 1, Row 1, column 1 (span 2 x 2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "table depth 1, Row 2, column 3") != null);
    const before = std.mem.indexOf(u8, out.written(), "before-child").?;
    const child = std.mem.indexOf(u8, out.written(), "table depth 2\n").?;
    const body = std.mem.indexOf(u8, out.written(), "leaf-body").?;
    const end = std.mem.indexOf(u8, out.written(), "end table depth 2").?;
    const after = std.mem.indexOf(u8, out.written(), "after-child").?;
    try std.testing.expect(before < child and child < body and body < end and end < after);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "│") == null);
    const Actions = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.kind == .link) {
                try std.testing.expectEqualStrings("Leaf", span.target);
                self.count += 1;
            };
            return false;
        }
    };
    var actions: Actions = .{};
    _ = try visitTableSpanLists(table, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.count);
    out.clearRetainingCapacity();
    try tableTextWidthInContext(&out.writer, table, true, null, 100, 0,
        .{ .foreground = .{ 204, 51, 17 }, .background = .{ 18, 52, 86 }, .caption_paint = true },
        .{ .stacked_tables = true });
    for ([_][]const u8{ "root-caption", "child-caption" }) |caption| {
        const paint = TypedColorOutputTest.at(out.written(), std.mem.indexOf(u8, out.written(), caption).?);
        try std.testing.expectEqual(@as(?[3]u8, .{ 204, 51, 17 }), paint.foreground);
        try std.testing.expectEqual(@as(?[3]u8, .{ 18, 52, 86 }), paint.background);
    }
}


const InlinePaddingTerminalTest = struct {
    fn owner(a: std.mem.Allocator, children: []const model.Span) !model.Span {
        const group = try a.create(RubyTypes.InlinePaddingGroup(model.Span));
        group.* = .{ .left = .{ .unit = .em, .value = 0.25 }, .right = .{ .unit = .px, .value = 3 }, .spans = children };
        return .{ .text = "", .font_scale = 1.35, .inline_padding_group = group };
    }
    const Actions = struct {
        count: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| if (span.kind == .link or span.kind == .external_link) { self.count += 1; };
            return false;
        }
    };
};

test "U padding plain text and terminal projection preserve split children without inserted spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const owner = try InlinePaddingTerminalTest.owner(a, &.{.{ .text = "read", .font_scale = 1.35 }, .{ .text = "ing", .font_scale = 1.35 }});
    const values = [_]model.Span{ .{ .text = "before" }, owner, .{ .text = "after" } };
    var plain: std.Io.Writer.Allocating = .init(a);
    try spansPlainText(&plain.writer, &values);
    try std.testing.expectEqualStrings("beforereadingafter", plain.written());
    var tty: std.Io.Writer.Allocating = .init(a);
    try spansText(&tty.writer, &values, false);
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "beforereadingafter", tty.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tty.written(), terminal_geometry_notice));
    try std.testing.expectEqual(@as(f32, 0.25), owner.inline_padding_group.?.left.value);
    try std.testing.expectEqual(@as(f32, 3), owner.inline_padding_group.?.right.value);
    try std.testing.expect(try spansPresent(&.{owner}));
    const heading: model.Section = .{ .title = "reading", .level = 2, .blocks = &.{.{ .kind = .heading, .level = 2, .spans = &.{owner} }} };
    try std.testing.expect(sectionHeadingCompanion(heading) != null);
}

test "U padding stored action owners stay distinct from effective semantic leaf actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const child_action = try InlinePaddingTerminalTest.owner(a, &.{.{ .kind = .link, .text = "read", .target = "Reading", .target_fragment = "part" }, .{ .text = "ing" }});
    var owner_action = try InlinePaddingTerminalTest.owner(a, &.{.{ .text = "fan" }, .{ .text = "qie" }});
    owner_action.kind = .link; owner_action.target = "Fanqie"; owner_action.target_fragment = "section";
    const values = [_]model.Span{ child_action, owner_action };
    var raw: InlinePaddingTerminalTest.Actions = .{};
    _ = try visitEntrySpanLists(.{ .title = "actions", .kind = .supplemental, .preamble_spans = &values }, &raw);
    try std.testing.expectEqual(@as(usize, 2), raw.count);
    var view = try RubyFallbackView.init(a, &values); defer view.deinit();
    try std.testing.expectEqual(@as(usize, 4), view.values.len);
    try std.testing.expectEqualStrings("Reading", view.values[0].target);
    try std.testing.expectEqualStrings("part", view.values[0].target_fragment.?);
    try std.testing.expectEqualStrings("", view.values[1].target);
    for (view.values[2..]) |leaf| {
        try std.testing.expectEqualStrings("Fanqie", leaf.target);
        try std.testing.expectEqualStrings("section", leaf.target_fragment.?);
        try std.testing.expect(leaf.inline_padding_group == null);
    }
    try std.testing.expectEqualStrings("", owner_action.inline_padding_group.?.spans[0].target);
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &values);
    try std.testing.expectEqualStrings("readingfanqie", plain.written());
}

test "U padding Ruby readings deep cells and structured references visit each stored action once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const group = try InlinePaddingTerminalTest.owner(a, &.{.{ .kind = .link, .text = "reading", .target = "Reading" }});
    const ruby = try RubyTerminalTest.owner(a, &.{.{ .text = "base" }}, &.{group}, &.{}, &.{});
    var table: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{ruby} }} }} };
    for (1..32) |_| {
        const blocks = try a.alloc(model.Block, 1); blocks[0] = .{ .kind = .table, .table = table };
        const cells = try a.alloc(RubyTypes.Cell, 1); cells[0] = .{ .blocks = blocks };
        const rows = try a.alloc(RubyTypes.Row, 1); rows[0] = .{ .cells = cells }; table = .{ .rows = rows };
    }
    const entry: model.Entry = .{ .title = "nested", .kind = .supplemental, .display_title = &.{group},
        .preamble_spans = &.{group}, .sections = &.{.{ .level = 0, .title = "", .blocks = &.{.{ .kind = .table, .table = table }} }},
        .references = &.{.{ .number = 1, .group_number = 1, .name = "note", .blocks = &.{.{ .kind = .paragraph, .spans = &.{ruby} }} }} };
    try std.testing.expectEqual(RubyTypes.ReferenceKind.note, entry.references[0].kind);
    try std.testing.expectEqual(@as(?u32, 1), entry.references[0].group_number);
    var actions: InlinePaddingTerminalTest.Actions = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 4), actions.count);
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &.{ruby});
    try std.testing.expectEqualStrings("base（reading）", plain.written());
    const encoded = try @import("blob_encoder").presentation_codec.encodeAlloc(a, .{ .entry = entry });
    try std.testing.expectEqualStrings("DPRU", encoded[0..4]);
    const decoded = try @import("blob_encoder").presentation_codec.decodeAlloc(a, encoded, entry.title, entry.kind, null);
    try std.testing.expectEqualDeep(entry, decoded.entry);
    var machine: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(entry, .{}, &machine.writer);
    try std.testing.expect(std.mem.indexOf(u8, machine.written(), "inline_padding_group") != null);
}

test "U padding structural walk refuses invalid owners and preserves shared content and item limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var owner = try InlinePaddingTerminalTest.owner(a, &.{.{ .text = "a" }, .{ .text = "b" }});
    var visitor: InlinePaddingTerminalTest.Actions = .{};
    var remaining: usize = 2;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    remaining = 3;
    _ = try visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary);
    try std.testing.expectEqual(@as(usize, 0), remaining);
    owner.text = "invalid"; remaining = 10;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    owner.text = "";
    for (1..17) |depth| {
        if (depth == 16) {
            remaining = 100;
            _ = try visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary);
        }
        const children = try a.alloc(model.Span, 1); children[0] = owner;
        owner = try InlinePaddingTerminalTest.owner(a, children);
    }
    remaining = 100;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
}

test "U padding temporary semantic view preserves stored ownership through allocation failures" {
    const group: RubyTypes.InlinePaddingGroup(model.Span) = .{ .left = .{ .unit = .em, .value = 0.25 },
        .right = .{ .unit = .em, .value = 0.25 }, .spans = &.{.{ .text = "split" }, .{ .text = "reading" }} };
    const values = [_]model.Span{.{ .kind = .link, .text = "", .target = "Reading", .inline_padding_group = &group }};
    const Run = struct {
        fn call(a: std.mem.Allocator, original: []const model.Span) !void {
            var view = try RubyFallbackView.init(a, original); defer view.deinit();
            try std.testing.expectEqual(@as(usize, 2), view.values.len);
            for (view.values) |leaf| try std.testing.expectEqualStrings("Reading", leaf.target);
            try std.testing.expect(original[0].inline_padding_group != null);
            try std.testing.expectEqualStrings("", original[0].inline_padding_group.?.spans[0].target);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.call, .{values[0..]});
}

const InlineActionTerminalTest = struct {
    fn owner(a: std.mem.Allocator, children: []const model.Span) !model.Span {
        const group = try a.create(RubyTypes.InlineActionGroup(model.Span));
        group.* = .{ .spans = children };
        return .{ .kind = .link, .text = "", .target = "d", .target_fragment = "part", .inline_action_group = group };
    }
};

test "V action groups preserve copied text distinct stored owners and effective leaf metrics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const first = try InlineActionTerminalTest.owner(a, &.{.{ .text = "d", .italic = true, .font_scale = 1.25 }, .{ .text = "a", .font_scale = 0.8, .superscript = true }});
    const second = try InlineActionTerminalTest.owner(a, &.{.{ .text = "d" }, .{ .text = "a" }});
    var external = try InlineActionTerminalTest.owner(a, &.{.{ .text = "web" }, .{ .text = "site" }});
    external.kind = .external_link; external.target = "https://example.test/path#part"; external.target_fragment = null;
    const values = [_]model.Span{ first, second, external };
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &values);
    try std.testing.expectEqualStrings("dadawebsite", plain.written());
    var actions: InlinePaddingTerminalTest.Actions = .{};
    _ = try visitEntrySpanLists(.{ .title = "owners", .kind = .supplemental, .preamble_spans = &values }, &actions);
    try std.testing.expectEqual(@as(usize, 3), actions.count);
    var view = try RubyFallbackView.init(a, &values); defer view.deinit();
    try std.testing.expectEqual(@as(usize, 6), view.values.len);
    for (view.values[0..4]) |leaf| {
        try std.testing.expectEqualStrings("d", leaf.target);
        try std.testing.expectEqualStrings("part", leaf.target_fragment.?);
        try std.testing.expect(leaf.inline_action_group == null);
    }
    for (view.values[4..]) |leaf| {
        try std.testing.expectEqual(@as(@TypeOf(leaf.kind), .external_link), leaf.kind);
        try std.testing.expectEqualStrings("https://example.test/path#part", leaf.target);
        try std.testing.expect(leaf.target_fragment == null);
    }
    try std.testing.expect(view.values[0].italic and view.values[1].superscript);
    try std.testing.expectEqual(@as(?f32, 1.25), view.values[0].font_scale);
    try std.testing.expectEqual(@as(?f32, 0.8), view.values[1].font_scale);
    try std.testing.expectEqualStrings("", first.inline_action_group.?.spans[0].target);
    var tty: std.Io.Writer.Allocating = .init(a); try spansText(&tty.writer, &.{ second, second }, false);
    try std.testing.expectEqualStrings(terminal_action_group_notice ++ "dada", tty.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tty.written(), terminal_action_group_notice));
    const heading: model.Section = .{ .title = "da", .level = 2, .blocks = &.{.{ .kind = .heading, .level = 2, .spans = &.{second} }} };
    try std.testing.expect(sectionHeadingCompanion(heading) != null);
}

test "V grouped advisory and abbreviation labels retain complete child text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var owner = try InlineActionTerminalTest.owner(a, &.{.{ .text = "read" }, .{ .text = "ing" }});
    owner.tooltip = "advice"; owner.explanation = "expansion";
    const entry: model.Entry = .{ .title = "details", .kind = .supplemental, .preamble_spans = &.{owner} };
    try std.testing.expect(entryHasAdvisories(entry) and entryHasAbbreviations(entry));
    var advisories = try Advisories.init(a, entry); defer advisories.deinit();
    var abbreviations = try Abbreviations.init(a, entry); defer abbreviations.deinit();
    try std.testing.expectEqual(@as(usize, 1), advisories.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), abbreviations.items.items.len);
    try std.testing.expectEqualStrings("reading", advisories.items.items[0].label);
    try std.testing.expectEqualStrings("advice", advisories.items.items[0].tooltip);
    try std.testing.expectEqualStrings("reading", abbreviations.items.items[0].label);
    try std.testing.expectEqualStrings("expansion", abbreviations.items.items[0].explanation);
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &.{owner});
    try std.testing.expectEqualStrings("reading", plain.written());
}

test "V action groups inside Ruby U deep cells and references roundtrip with one owner per occurrence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const owner = try InlineActionTerminalTest.owner(a, &.{.{ .text = "read" }, .{ .text = "ing" }});
    const padding = try InlinePaddingTerminalTest.owner(a, &.{owner});
    const ruby = try RubyTerminalTest.owner(a, &.{.{ .text = "base" }}, &.{padding}, &.{}, &.{});
    var table: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{ruby} }} }} };
    for (1..32) |_| {
        const blocks = try a.alloc(model.Block, 1); blocks[0] = .{ .kind = .table, .table = table };
        const cells = try a.alloc(RubyTypes.Cell, 1); cells[0] = .{ .blocks = blocks };
        const rows = try a.alloc(RubyTypes.Row, 1); rows[0] = .{ .cells = cells }; table = .{ .rows = rows };
    }
    const entry: model.Entry = .{ .title = "nested V", .kind = .supplemental, .display_title = &.{owner}, .preamble_spans = &.{owner},
        .sections = &.{.{ .level = 0, .title = "", .blocks = &.{.{ .kind = .table, .table = table }} }},
        .references = &.{.{ .number = 1, .group_number = 1, .name = "note", .blocks = &.{.{ .kind = .paragraph, .spans = &.{ruby} }} }} };
    var actions: InlinePaddingTerminalTest.Actions = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 4), actions.count);
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &.{ruby});
    try std.testing.expectEqualStrings("base（reading）", plain.written());
    const encoded = try @import("blob_encoder").presentation_codec.encodeAlloc(a, .{ .entry = entry });
    try std.testing.expectEqualStrings("DPRV", encoded[0..4]);
    const decoded = try @import("blob_encoder").presentation_codec.decodeAlloc(a, encoded, entry.title, entry.kind, null);
    try std.testing.expectEqualDeep(entry, decoded.entry);
    var machine: std.Io.Writer.Allocating = .init(a); try std.json.Stringify.value(entry, .{}, &machine.writer);
    try std.testing.expect(std.mem.indexOf(u8, machine.written(), "inline_action_group") != null);
    // The inverse topology retains the action owner above Ruby and genuine U.
    const inner_padding = try InlinePaddingTerminalTest.owner(a, &.{.{ .text = "reading" }});
    const inner_ruby = try RubyTerminalTest.owner(a, &.{.{ .text = "base" }}, &.{inner_padding}, &.{}, &.{});
    const outer_action = try InlineActionTerminalTest.owner(a, &.{inner_ruby});
    actions = .{}; _ = try visitEntrySpanLists(.{ .title = "outer", .kind = .supplemental, .preamble_spans = &.{outer_action} }, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.count);
    var view = try RubyFallbackView.init(a, &.{outer_action}); defer view.deinit();
    try std.testing.expectEqual(@as(usize, 4), view.values.len);
    try std.testing.expectEqualStrings("d", view.values[0].target);
    try std.testing.expectEqualStrings("d", view.values[2].target);
    try std.testing.expectEqualStrings("", view.values[1].target);
    try std.testing.expectEqualStrings("", view.values[3].target);
}

test "V structural action visitor rejects competing children cycles conflicts and shared limit excess" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var owner = try InlineActionTerminalTest.owner(a, &.{.{ .text = "a" }, .{ .text = "b" }});
    var visitor: InlinePaddingTerminalTest.Actions = .{}; var remaining: usize = 2;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    remaining = 3; _ = try visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary);
    try std.testing.expectEqual(@as(usize, 0), remaining);
    owner.text = "invalid"; remaining = 100;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    owner = try InlineActionTerminalTest.owner(a, &.{.{ .kind = .link, .text = "a", .target = "d", .target_fragment = "part" }});
    remaining = 100; try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    owner = try InlineActionTerminalTest.owner(a, &.{.{ .text = "a" }});
    const padding = try InlinePaddingTerminalTest.owner(a, &.{.{ .text = "b" }});
    owner.inline_padding_group = padding.inline_padding_group; remaining = 100;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    owner.inline_padding_group = null;
    remaining = 100; _ = try visitRubySpanLists(&.{owner}, &visitor, RubyTypes.max_content_depth - 1, 0, &remaining, .ordinary);
    remaining = 100; try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, RubyTypes.max_content_depth, 0, &remaining, .ordinary));
    const cycle = try a.create(RubyTypes.InlineActionGroup(model.Span));
    const cycle_children = try a.alloc(model.Span, 1);
    owner.inline_action_group = cycle; cycle_children[0] = owner; cycle.* = .{ .spans = cycle_children };
    remaining = 100; try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
}

test "V temporary action leaf projection preserves stored ownership through allocation failures" {
    const group: RubyTypes.InlineActionGroup(model.Span) = .{ .spans = &.{.{ .text = "split" }, .{ .text = "label" }} };
    const values = [_]model.Span{.{ .kind = .link, .text = "", .target = "Target", .target_fragment = "part", .inline_action_group = &group }};
    const Run = struct {
        fn call(a: std.mem.Allocator, original: []const model.Span) !void {
            var view = try RubyFallbackView.init(a, original); defer view.deinit();
            try std.testing.expectEqual(@as(usize, 2), view.values.len);
            for (view.values) |leaf| { try std.testing.expectEqualStrings("Target", leaf.target); try std.testing.expectEqualStrings("part", leaf.target_fragment.?); }
            try std.testing.expect(original[0].inline_action_group != null);
            try std.testing.expectEqualStrings("", original[0].inline_action_group.?.spans[0].target);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.call, .{values[0..]});
}


const InlineBoxOutputTest = struct {
    fn owner(children: []const model.Span, group: *RubyTypes.InlineBoxGroup(model.Span)) model.Span {
        group.* = .{ .padding = RubyTypes.StyleEdges.all(.{ .unit = .px, .value = 1 }),
            .border = .{ .top = .{ .solid = .{ .width = .{ .unit = .px, .value = 1 }, .color = .current_color } },
                .right = .none, .bottom = .none, .left = .none },
            .overlays = &.{.{ .insets = .{ .top = .{ .unit = .px, .value = 0 },
                .right = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .percent, .value = 67 } },
                .border = .{ .top = .none, .right = .{ .solid = .{ .width = .{ .unit = .px, .value = 1 },
                    .color = .current_color } }, .bottom = .none, .left = .none } }}, .spans = children };
        return .{ .text = "", .language = "ja", .inline_box_group = group };
    }
};

test "inline box terminal projection preserves Japanese body actions and reports unavailable geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    const owner = InlineBoxOutputTest.owner(&.{ .{ .text = "ず", .language = "ja" },
        .{ .kind = .link, .text = "れ", .target = "ずれ", .target_fragment = "Japanese", .language = "ja" } }, &group);
    const values = [_]model.Span{ .{ .text = "before" }, owner, .{ .text = "after" } };
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &values);
    try std.testing.expectEqualStrings("beforeずれafter", plain.written());
    var tty: std.Io.Writer.Allocating = .init(a); try spansText(&tty.writer, &values, false);
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "beforeずれafter", tty.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tty.written(), terminal_geometry_notice));
    var view = try RubyFallbackView.init(a, &values); defer view.deinit();
    try std.testing.expectEqual(@as(usize, 4), view.values.len);
    try std.testing.expectEqualStrings("ずれ", view.values[2].target);
    try std.testing.expectEqualStrings("Japanese", view.values[2].target_fragment.?);
    for (view.values) |leaf| try std.testing.expect(!RubyTypes.spanHasInlineBoxGroup(leaf));
    try std.testing.expect(owner.inline_box_group == &group);
    try std.testing.expectEqualStrings("", group.spans[0].target);
    try std.testing.expectEqual(@as(usize, 1), group.overlays.len);
    try std.testing.expectEqual(@as(f32, 67), group.overlays[0].insets.bottom.?.value);
    try std.testing.expectEqual(@as(@TypeOf(group.overlays[0].insets.bottom.?.unit), .percent), group.overlays[0].insets.bottom.?.unit);
    try std.testing.expect(group.overlays[0].insets.left == null);
    try std.testing.expect(try spansPresent(&.{owner}));
    const heading: model.Section = .{ .title = "ずれ", .level = 2,
        .blocks = &.{.{ .kind = .heading, .level = 2, .spans = &.{owner} }} };
    try std.testing.expect(sectionHeadingCompanion(heading) != null);
    const entry: model.Entry = .{ .title = "box", .kind = .supplemental, .preamble_spans = &.{owner},
        .references = &.{.{ .number = 1, .group_number = 1, .name = "note", .blocks = &.{.{ .kind = .paragraph, .spans = &.{owner} }} }} };
    var actions: InlinePaddingTerminalTest.Actions = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 2), actions.count);
    const encoded = try @import("blob_encoder").presentation_codec.encodeAlloc(a, .{ .entry = entry });
    const decoded = try @import("blob_encoder").presentation_codec.decodeAlloc(a, encoded, entry.title, entry.kind, null);
    try std.testing.expectEqualDeep(entry, decoded.entry);
    try std.testing.expectEqualSlices(u8, encoded, try @import("blob_encoder").presentation_codec.encodeAlloc(a, decoded));
}

test "inline box terminal metadata uses complete children without mutating action ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    var owner = InlineBoxOutputTest.owner(&.{ .{ .text = "ず" }, .{ .text = "れ" } }, &group);
    owner.kind = .link; owner.target = "ずれ"; owner.tooltip = "pitch"; owner.explanation = "meaning";
    const entry: model.Entry = .{ .title = "metadata", .kind = .supplemental, .preamble_spans = &.{owner} };
    try std.testing.expect(entryHasAdvisories(entry) and entryHasAbbreviations(entry));
    var advisories = try Advisories.init(a, entry); defer advisories.deinit();
    var abbreviations = try Abbreviations.init(a, entry); defer abbreviations.deinit();
    try std.testing.expectEqual(@as(usize, 1), advisories.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), abbreviations.items.items.len);
    try std.testing.expectEqualStrings("ずれ", advisories.items.items[0].label);
    try std.testing.expectEqualStrings("ずれ", abbreviations.items.items[0].label);
    try std.testing.expectEqualStrings("pitch", advisories.items.items[0].tooltip);
    try std.testing.expectEqualStrings("meaning", abbreviations.items.items[0].explanation);
    var view = try RubyFallbackView.init(a, &.{owner}); defer view.deinit();
    for (view.values) |leaf| try std.testing.expectEqualStrings("ずれ", leaf.target);
    try std.testing.expectEqualStrings("", group.spans[0].target);
    try std.testing.expectEqualStrings("", group.spans[1].target);
}

test "inline box structural walk shares budget and rejects invalid owners and depth excess" {
    var group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    var owner = InlineBoxOutputTest.owner(&.{ .{ .text = "a" }, .{ .text = "b" } }, &group);
    var visitor: InlinePaddingTerminalTest.Actions = .{};
    var remaining: usize = 3;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    remaining = 4;
    _ = try visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary);
    try std.testing.expectEqual(@as(usize, 0), remaining);
    owner.text = "invalid"; remaining = 100;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .ordinary));
    owner.text = ""; remaining = 100;
    _ = try visitRubySpanLists(&.{owner}, &visitor, RubyTypes.max_content_depth - 1, 0, &remaining, .ordinary);
    remaining = 100;
    try std.testing.expectError(error.InvalidPresentation,
        visitRubySpanLists(&.{owner}, &visitor, RubyTypes.max_content_depth, 0, &remaining, .ordinary));
    remaining = 100;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &visitor, 0, 0, &remaining, .gap));
}


test "absolute color swatch shows authored RGB without adding copy text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zero: RubyTypes.ContainerMargin = .{ .length = .{ .unit = .px, .value = 0 } };
    const value: RubyTypes.ClippedAbsoluteInline = .{
        .static_parent_direction = .ltr, .width = .{ .unit = .px, .value = 68 }, .height = .{ .unit = .px, .value = 17 },
        .margin = .{ .top = zero, .right = zero, .bottom = zero, .left = zero }, .children = &.{},
        .swatch = .{ .fill = "#c60800", .border_color = "#000000", .border_width = .{ .unit = .px, .value = 1 } },
    };
    const values = [_]model.Span{ .{ .text = "red " }, .{ .clipped_absolute = &value }, .{ .text = "." } };
    var plain: std.Io.Writer.Allocating = .init(a);
    try spansPlainText(&plain.writer, &values);
    try std.testing.expectEqualStrings("red .", plain.written());
    var human: std.Io.Writer.Allocating = .init(a);
    try spansText(&human.writer, &values, false);
    try std.testing.expectEqualStrings("red #c60800.", human.written());
    var painted: std.Io.Writer.Allocating = .init(a);
    try spansText(&painted.writer, &values, true);
    try std.testing.expect(std.mem.indexOf(u8, painted.written(), "\x1b[48;2;198;8;0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, painted.written(), "#c60800") != null);
}

test "clipped absolute terminal body omits paint while semantic text actions and codec remain complete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const margin: RubyTypes.ContainerMargin = .{ .length = .{ .unit = .px, .value = -1 } };
    const group: RubyTypes.ClippedAbsoluteInline = .{ .static_parent_direction = .ltr, .width = .{ .unit = .px, .value = 1 },
        .height = .{ .unit = .px, .value = 1 }, .margin = .{ .top = margin, .right = margin, .bottom = margin, .left = margin },
        .children = &.{ .{ .text = "Tooltip ", .language = "hu" }, .{ .kind = .link, .text = "hidden action", .target = "Target", .target_fragment = "part" } } };
    const owner: model.Span = .{ .clipped_absolute = &group, .tooltip = "advice", .explanation = "expansion" };
    const spans = [_]model.Span{ .{ .text = "before" }, owner, .{ .text = "after" } };
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &spans);
    var tty: std.Io.Writer.Allocating = .init(a); try spansText(&tty.writer, &spans, false);
    try std.testing.expectEqualStrings("beforeafter", plain.written());
    try std.testing.expectEqualStrings("beforeafter", tty.written());
    try std.testing.expect(!try spansPresent(&.{owner}));
    var semantic: std.Io.Writer.Allocating = .init(a); try spansSemanticPlainText(&semantic.writer, &spans);
    try std.testing.expectEqualStrings("beforeTooltip hidden actionafter", semantic.written());
    const entry: model.Entry = .{ .title = "clipped", .kind = .supplemental, .preamble_spans = &spans };
    try std.testing.expect(entryHasAdvisories(entry) and entryHasAbbreviations(entry));
    var advisories = try Advisories.init(a, entry); defer advisories.deinit();
    var abbreviations = try Abbreviations.init(a, entry); defer abbreviations.deinit();
    try std.testing.expectEqual(@as(usize, 1), advisories.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), abbreviations.items.items.len);
    try std.testing.expectEqualStrings("Tooltip hidden action", advisories.items.items[0].label);
    try std.testing.expectEqualStrings("Tooltip hidden action", abbreviations.items.items[0].label);
    try std.testing.expectEqualStrings("advice", advisories.items.items[0].tooltip);
    try std.testing.expectEqualStrings("expansion", abbreviations.items.items[0].explanation);
    var actions: InlinePaddingTerminalTest.Actions = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 1), actions.count);
    const codec = @import("blob_encoder").presentation_codec;
    const encoded = try codec.encodeAlloc(a, .{ .entry = entry });
    const decoded = try codec.decodeAlloc(a, encoded, entry.title, entry.kind, null);
    try std.testing.expectEqualDeep(entry, decoded.entry);
    try std.testing.expectEqual(RubyTypes.ContainerStaticDirection.ltr, decoded.entry.preamble_spans[1].clipped_absolute.?.static_parent_direction);
    try std.testing.expectEqualSlices(u8, encoded, try codec.encodeAlloc(a, decoded));
    try std.testing.expectEqualStrings("Target", group.children[1].target);
    try std.testing.expectEqualStrings("part", group.children[1].target_fragment.?);
}


test "terminal positioned Container and nowrap projection preserve every label image and action with explicit geometry refusal" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const labels = [_][]const u8{ "thumb", "index", "middle", "ring", "little" };
    const left = [_]f32{ 20, 40, 55, 50, 35 };
    const top = [_]f32{ 30, 85, 117, 155, 185 };
    var label_spans: [5]model.Span = undefined;
    var paragraphs: [5]model.Block = undefined;
    var children: [6]model.Block = undefined;
    children[0] = .{ .kind = .paragraph, .spans = &.{.{ .image = .{ .file = "hand.jpeg", .width_px = 240, .alt = "HAND IMAGE" } }} };
    for (&label_spans, &paragraphs, children[1..], 0..) |*span, *paragraph, *child, index| {
        span.* = .{ .kind = if (index == 3) .text else .link, .text = labels[index],
            .target = if (index == 3) "" else labels[index], .target_fragment = if (index == 3) null else "ja", .bold = index == 3 };
        paragraph.* = .{ .kind = .paragraph, .spans = label_spans[index..][0..1] };
        child.* = .{ .kind = .container, .container = .{ .style = .{
            .absolute_position = .{ .left = .{ .unit = .px, .value = left[index] }, .top = .{ .unit = .px, .value = top[index] } },
            .width = .{ .length = .{ .unit = .px, .value = if (index == 0) 120 else 160 } }, .height = .{ .unit = .px, .value = 20 },
            .line_height = .{ .length = .{ .unit = .px, .value = 20 } }, .text_align = if (index == 0) .center else .right,
            .owner_font = .{ .font_scale = 18, .font_scale_basis = .css_px, .font_normalized = true, .language = "ja" } },
            .blocks = paragraphs[index..][0..1] } };
    }
    const blocks = [_]model.Block{.{ .kind = .container, .container = .{
        .style = .{ .positioning = .relative_auto, .text_wrap = .nowrap }, .blocks = &children } }};
    const entry: model.Entry = .{ .title = "positioned", .kind = .citations,
        .media = &.{.{ .file = "hand.jpeg", .kind = .image, .caption = "" }},
        .sections = &.{.{ .level = 2, .title = "Body", .blocks = &blocks }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    for ([_]bool{ false, true }) |color| {
        var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
        try blocksText(&plain.writer, &blocks, color);
        try std.testing.expect(std.mem.indexOf(u8, plain.written(), terminal_geometry_notice) != null);
        for (labels) |label| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), label));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), "HAND IMAGE"));
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 24 }; defer floats.events.deinit(a);
        var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 24, .float_flow = &floats };
        try blocksTextProjected(&frame.writer, &blocks, color, &projection);
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), terminal_geometry_notice) != null);
        for (labels) |label| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), label));
        const layout = try floatLayoutAlloc(a, frame.written(), 24, lines.items, floats.events.items, color); defer layout.deinit(a);
        try std.testing.expect(layout.unsupported > 0);
    }
    const Actions = struct {
        count: usize = 0, images: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| {
                if (span.image) |image| {
                    try std.testing.expectEqualStrings("hand.jpeg", image.file);
                    try std.testing.expectEqual(@as(u32, 240), image.width_px.?);
                    try std.testing.expect(span.target.len == 0); self.images += 1;
                }
                if (span.kind == .link) {
                    try std.testing.expectEqualStrings(span.text, span.target);
                    try std.testing.expectEqualStrings("ja", span.target_fragment.?); self.count += 1;
                }
            }
            return false;
        }
    };
    var actions: Actions = .{}; _ = try visitEntrySpanLists(entry, &actions);
    try std.testing.expectEqual(@as(usize, 4), actions.count);
    try std.testing.expectEqual(@as(usize, 1), actions.images);
    var machine: std.Io.Writer.Allocating = .init(a); defer machine.deinit();
    try json(&machine.writer, .{ .operation = .lookup, .query = entry.title, .kind = .citations,
        .language = null, .record_count = 1, .total_matches = 1, .entries = &.{entry} });
    for ([_][]const u8{ "absolute_position", "text_wrap", "nowrap", "hand.jpeg" }) |field|
        try std.testing.expect(std.mem.indexOf(u8, machine.written(), field) != null);
    const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const codec = @import("blob_encoder").presentation_codec;
    var missing_media = entry;
    missing_media.media = &.{};
    try std.testing.expectError(error.InvalidPresentation, codec.encodeAlloc(a, .{ .entry = missing_media }));
    const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings("DPRZ", bytes[0..4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .citations, null));
    // A bare wrap declaration has no height/positioning to trigger legacy refusal.
    for ([_]T.ContainerStyle{ .{ .text_wrap = .normal }, .{ .text_wrap = .nowrap } }) |style| {
        try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(style, 80));
        try std.testing.expect(containerUnboundedGeometryUnavailable(style));
    }
}

test "static inline Container reader JSON and narrow terminal preserve one complete linked body with geometry notice" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    const body = [_]model.Span{
        .{ .text = "BEG " },
        .{ .kind = .link, .text = "語彙", .target = "Kept", .target_fragment = "anchor", .trail = " " },
        .{ .kind = .external_link, .text = "WEB", .target = "https://example.test/static", .trail = " " },
        .{ .text = "END", .bold = true },
    };
    const Body = struct {
        writer: *std.Io.Writer, internal: usize = 0, external: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| {
                try self.writer.writeAll(span.text);
                try self.writer.writeAll(span.trail);
                if (span.kind == .link) {
                    self.internal += 1;
                    try std.testing.expectEqualStrings("Kept", span.target);
                    try std.testing.expectEqualStrings("anchor", span.target_fragment.?);
                }
                if (span.kind == .external_link) {
                    self.external += 1;
                    try std.testing.expectEqualStrings("https://example.test/static", span.target);
                }
            }
            return false;
        }
    };
    for ([_]T.ContainerStaticDirection{ .inherit, .ltr, .rtl }) |direction| {
        const child: model.Block = .{ .kind = .container, .container = .{ .style = .{
            .absolute_static = .{ .direction = direction }, .width = .fit_content,
            .owner_font = .{ .font_scale = 18, .font_scale_basis = .css_px, .font_normalized = true },
            .line_height = .{ .length = .{ .unit = .px, .value = 20 } }, .text_wrap = .nowrap,
        }, .blocks = &.{.{ .kind = .paragraph, .spans = &body }} } };
        const blocks = [_]model.Block{.{ .kind = .container, .container = .{ .style = .{
            .positioning = .relative_auto, .text_align = .center,
            .owner_font = .{ .font_scale = 1.25, .font_scale_basis = .normal_body, .font_normalized = true },
            .line_height = .{ .length = .{ .unit = .px, .value = 22 } },
        }, .blocks = &.{child} } }};
        const original: model.Entry = .{ .title = "static-inline", .kind = .citations,
            .sections = &.{.{ .level = 2, .title = "Body", .blocks = &blocks }} };
        const bytes = try codec.encodeAlloc(a, .{ .entry = original }); defer a.free(bytes);
        try std.testing.expectEqualStrings("DPRZ", bytes[0..4]);
        var doc = try model.fromRecord(a, .{ .citations = .{ .title = original.title, .payload = bytes } }); defer doc.deinit();
        try std.testing.expectEqualDeep(original, doc.entry);
        const actual_blocks = doc.entry.sections[0].blocks;
        const actual_child = actual_blocks[0].container.?.blocks[0].container.?;
        try std.testing.expectEqual(direction, actual_child.style.absolute_static.?.direction);
        try std.testing.expect(actual_child.style.width.? == .fit_content and actual_child.style.height == null);
        try std.testing.expect(actual_child.style.absolute_position == null and actual_child.style.positioning == null);
        var logical: std.Io.Writer.Allocating = .init(a); defer logical.deinit();
        var visitor: Body = .{ .writer = &logical.writer };
        _ = try visitEntrySpanLists(doc.entry, &visitor);
        try std.testing.expectEqualStrings("BEG 語彙 WEB END", logical.written());
        try std.testing.expectEqual(@as(usize, 1), visitor.internal);
        try std.testing.expectEqual(@as(usize, 1), visitor.external);
        var machine: std.Io.Writer.Allocating = .init(a); defer machine.deinit();
        try json(&machine.writer, .{ .operation = .lookup, .query = original.title, .kind = .citations,
            .language = null, .record_count = 1, .total_matches = 1, .entries = &.{doc.entry} });
        var parsed = try std.json.parseFromSlice(std.json.Value, a, machine.written(), .{}); defer parsed.deinit();
        const exported = parsed.value.object.get("entries").?.array.items[0].object.get("sections").?.array.items[0]
            .object.get("blocks").?.array.items[0].object.get("container").?.object.get("blocks").?.array.items[0]
            .object.get("container").?.object.get("style").?.object.get("absolute_static").?;
        try std.testing.expectEqualStrings(@tagName(direction), exported.object.get("direction").?.string);
        for ([_]bool{ false, true }) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try blocksText(&plain.writer, actual_blocks, color);
            try std.testing.expect(std.mem.indexOf(u8, plain.written(), terminal_geometry_notice) != null);
            for ([_][]const u8{ "BEG", "語彙", "WEB", "END" }) |word|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), word));
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 8 }; defer floats.events.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 8, .float_flow = &floats };
            try blocksTextProjected(&frame.writer, actual_blocks, color, &projection);
            try std.testing.expect(std.mem.indexOf(u8, frame.written(), terminal_geometry_notice) != null);
            const layout = try floatLayoutAlloc(a, frame.written(), 8, lines.items, floats.events.items, color); defer layout.deinit(a);
            try std.testing.expect(layout.unsupported > 0);
            const rendered = try NarrowTableTest.plain(a, layout.text); defer a.free(rendered);
            for ([_][]const u8{ "BEG", "語彙", "WEB", "END" }) |word|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, word));
        }
        const after = try codec.encodeAlloc(a, .{ .entry = doc.entry }); defer a.free(after);
        try std.testing.expectEqualSlices(u8, bytes, after);
    }
}


test "table minimum terminal notice retains legacy preferred widths complete body actions and reader JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    const body_spans = [_]model.Span{
        .{ .kind = .link, .text = "BODY", .target = "Kept", .target_fragment = "Section" },
        .{ .text = " " },
        .{ .kind = .external_link, .text = "TAIL", .target = "https://example.test/tail" },
    };
    const legacy_table: model.Table = .{ .caption = &.{.{ .text = "CAP" }},
        .geometry = .{ .width = .{ .unit = .px, .value = 160 }, .cell_padding = 0, .cell_spacing = 0, .border = 0 },
        .rows = &.{.{ .cells = &.{.{ .spans = &body_spans }} }} };
    var blocks = [_]model.Block{.{ .kind = .table, .table = legacy_table }};
    const entry: model.Entry = .{ .title = "minimum", .kind = .citations,
        .sections = &.{.{ .level = 2, .title = "Body", .blocks = &blocks }} };
    const legacy_bytes = try codec.encodeAlloc(a, .{ .entry = entry });
    var legacy_text: std.Io.Writer.Allocating = .init(a); try tableTextWidth(&legacy_text.writer, legacy_table, false, null, 80);
    const minima = [_]T.StyleWidth{
        .{ .unit = .px, .value = 0 }, .{ .unit = .percent, .value = 70 },
        .{ .unit = .percent, .value = 150 }, .{ .unit = .em, .value = 2.5 },
    };
    for (minima) |minimum| {
        blocks[0].table.?.style = .{ .min_width = minimum };
        const table = blocks[0].table.?;
        try std.testing.expect(!tableStyleOwnsWidth(table));
        var plain: std.Io.Writer.Allocating = .init(a); try tableTextWidth(&plain.writer, table, false, null, 80);
        try std.testing.expect(std.mem.startsWith(u8, plain.written(), terminal_geometry_notice));
        try std.testing.expectEqualStrings(legacy_text.written(), plain.written()[terminal_geometry_notice.len..]);
        var summary: std.Io.Writer.Allocating = .init(a); try entryText(&summary.writer, entry, false);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, summary.written(), terminal_geometry_notice));
        for ([_][]const u8{ "CAP", "BODY", "TAIL" }) |needle|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, summary.written(), needle));
        for ([_]bool{ false, true }) |color| {
            var frame: std.Io.Writer.Allocating = .init(a);
            var lines: std.ArrayList(terminal.PoemLine) = .empty;
            var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 12 };
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 12, .float_flow = &flow };
            try blocksTextProjected(&frame.writer, &blocks, color, &projection);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
            const layout = try floatLayoutAlloc(a, frame.written(), 12, lines.items, flow.events.items, color);
            try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
            for ([_][]const u8{ "CAP", "BODY", "TAIL" }) |needle|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try NarrowTableTest.plain(a, layout.text), needle));
        }
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry });
        try std.testing.expectEqualStrings("DPRZ", bytes[0..4]);
        var decoded = try model.fromRecord(a, .{ .citations = .{ .title = entry.title, .payload = bytes } }); defer decoded.deinit();
        try std.testing.expectEqualDeep(entry, decoded.entry);
        try std.testing.expectEqualDeep(@as([]const model.Span, &body_spans), decoded.entry.sections[0].blocks[0].table.?.rows[0].cells[0].spans);
        try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(a, .{ .entry = decoded.entry }));
        var machine: std.Io.Writer.Allocating = .init(a);
        try json(&machine.writer, .{ .operation = .lookup, .query = entry.title, .kind = .citations,
            .language = null, .record_count = 1, .total_matches = 1, .entries = &.{decoded.entry} });
        var parsed = try std.json.parseFromSlice(std.json.Value, a, machine.written(), .{}); defer parsed.deinit();
        const exported_table = parsed.value.object.get("entries").?.array.items[0].object.get("sections").?.array.items[0]
            .object.get("blocks").?.array.items[0].object.get("table").?.object;
        const exported = exported_table.get("style").?.object.get("min_width").?.object;
        try std.testing.expectEqualStrings(@tagName(minimum.unit), exported.get("unit").?.string);
        const number: f32 = switch (exported.get("value").?) { .float => |value| @floatCast(value), .integer => |value| @floatFromInt(value), else => return error.TestUnexpectedResult };
        try std.testing.expectEqual(minimum.value, number);
        try std.testing.expectEqual(@as(i64, 160), exported_table.get("geometry").?.object.get("width").?.object.get("value").?.integer);
        // Adding the independent minimum cannot change existing width ownership.
        var preferred = table; preferred.style.?.width = .{ .unit = .px, .value = 80 };
        var preferred_without_minimum = preferred; preferred_without_minimum.style.?.min_width = null;
        try std.testing.expect(tableStyleOwnsWidth(preferred));
        var both: std.Io.Writer.Allocating = .init(a); try tableTextWidth(&both.writer, preferred, false, null, 80);
        var preferred_text: std.Io.Writer.Allocating = .init(a); try tableTextWidth(&preferred_text.writer, preferred_without_minimum, false, null, 80);
        try std.testing.expectEqualStrings(preferred_text.written(), both.written()[terminal_geometry_notice.len..]);
        try std.testing.expect(!std.mem.eql(u8, legacy_text.written(), preferred_text.written()));
    }
    blocks[0].table = legacy_table;
    try std.testing.expectEqualSlices(u8, legacy_bytes, try codec.encodeAlloc(a, .{ .entry = entry }));
    var restored: std.Io.Writer.Allocating = .init(a); try tableTextWidth(&restored.writer, blocks[0].table.?, false, null, 80);
    try std.testing.expectEqualStrings(legacy_text.written(), restored.written());
    for ([_]f32{ -1, std.math.nan(f32), std.math.inf(f32) }) |invalid_value| {
        var invalid = legacy_table; invalid.style = .{ .min_width = .{ .unit = .percent, .value = invalid_value } };
        var refused: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&refused.writer, invalid, false, null, 80));
        try std.testing.expectEqual(@as(usize, 0), refused.written().len);
    }
}


test "image occurrence terminal reports geometry while reader JSON actions and legacy bytes remain complete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    const zero: T.StyleLength = .{ .unit = .px, .value = 0 };
    const layouts = [_]T.InlineImageOccurrenceLayout{
        .{ .x = .{ .unit = .px, .value = -10 }, .y = .{ .unit = .px, .value = -10 }, .padding_left = zero, .padding_right = zero },
        .{ .x = zero, .y = .{ .unit = .px, .value = -1 }, .padding_left = zero, .padding_right = .{ .unit = .em, .value = 0.4 } },
        .{ .x = zero, .y = zero, .padding_left = zero, .padding_right = zero },
    };
    var image_spans = [_]model.Span{
        .{ .text = "HEAD " },
        .{ .kind = .link, .target = "word", .target_fragment = "Image", .image = .{
            .file = "Writing star.svg", .width_px = 62, .alt = "STAR", .vertical_align = .middle } },
        .{ .kind = .external_link, .target = "https://example.test/tail", .text = " TAIL" },
    };
    const blocks = [_]model.Block{.{ .kind = .paragraph, .spans = &image_spans }};
    const entry: model.Entry = .{ .title = "image occurrence", .kind = .citations,
        .sections = &.{.{ .level = 2, .title = "Body", .blocks = &blocks }},
        .media = &.{.{ .file = "Writing star.svg", .kind = .image, .caption = "" }} };
    const legacy_bytes = try codec.encodeAlloc(a, .{ .entry = entry });
    try std.testing.expectEqualStrings("DPRQ", legacy_bytes[0..4]);
    var legacy_text: std.Io.Writer.Allocating = .init(a); try spansText(&legacy_text.writer, &image_spans, false);
    try std.testing.expectEqualStrings("HEAD [image: STAR] TAIL", legacy_text.written());
    const Actions = struct {
        images: usize = 0, external: usize = 0,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            for (values) |span| {
                if (span.image) |image| {
                    try std.testing.expectEqualStrings("Writing star.svg", image.file);
                    try std.testing.expectEqualStrings("STAR", image.alt.?);
                    try std.testing.expectEqualStrings("", span.text);
                    try std.testing.expectEqualStrings("word", span.target);
                    try std.testing.expectEqualStrings("Image", span.target_fragment.?);
                    self.images += 1;
                } else if (span.kind == .external_link) {
                    try std.testing.expectEqualStrings("https://example.test/tail", span.target);
                    self.external += 1;
                }
            }
            return false;
        }
    };
    for (layouts) |occurrence| {
        image_spans[1].image.?.occurrence_layout = occurrence;
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry });
        try std.testing.expectEqualStrings("DPRY", bytes[0..4]);
        var decoded = try model.fromRecord(a, .{ .citations = .{ .title = entry.title, .payload = bytes } }); defer decoded.deinit();
        try std.testing.expectEqualDeep(entry, decoded.entry);
        try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(a, .{ .entry = decoded.entry }));
        var actions: Actions = .{}; _ = try visitEntrySpanLists(decoded.entry, &actions);
        try std.testing.expectEqual(@as(usize, 1), actions.images);
        try std.testing.expectEqual(@as(usize, 1), actions.external);
        var machine: std.Io.Writer.Allocating = .init(a);
        try json(&machine.writer, .{ .operation = .lookup, .query = entry.title, .kind = .citations,
            .language = null, .record_count = 1, .total_matches = 1, .entries = &.{decoded.entry} });
        var parsed = try std.json.parseFromSlice(std.json.Value, a, machine.written(), .{}); defer parsed.deinit();
        const exported = parsed.value.object.get("entries").?.array.items[0].object.get("sections").?.array.items[0]
            .object.get("blocks").?.array.items[0].object.get("spans").?.array.items[1].object.get("image").?.object.get("occurrence_layout").?;
        inline for (.{ "x", "y", "padding_left", "padding_right" }) |name| {
            const expected = @field(occurrence, name);
            const actual = exported.object.get(name).?.object;
            try std.testing.expectEqualStrings(@tagName(expected.unit), actual.get("unit").?.string);
            const value: f32 = switch (actual.get("value").?) { .float => |v| @floatCast(v), .integer => |v| @floatFromInt(v), else => return error.TestUnexpectedResult };
            try std.testing.expectEqual(expected.value, value);
        }
        const decoded_spans = decoded.entry.sections[0].blocks[0].spans;
        for ([_]bool{ false, true }) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); try spansText(&plain.writer, decoded_spans, color);
            try std.testing.expectEqualStrings(terminal_geometry_notice ++ "HEAD [image: STAR] TAIL", try NarrowTableTest.plain(a, plain.written()));
            for ([_]bool{ false, true }) |report_only| {
                var frame: std.Io.Writer.Allocating = .init(a);
                var lines: std.ArrayList(terminal.PoemLine) = .empty;
                var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 8 };
                var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 8,
                    .float_flow = if (report_only) null else &flow, .geometry_report = if (report_only) &flow else null };
                try blocksTextProjected(&frame.writer, decoded.entry.sections[0].blocks, color, &projection);
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
                const projected = try floatLayoutAlloc(a, frame.written(), 8, lines.items, flow.events.items, color);
                try std.testing.expectEqual(@as(usize, 1), projected.unsupported);
                // Eight-column wrapping may split STAR between rows. Preserve
                // every visible non-spacing byte in order, including the notice;
                // the pre-wrap assertion above independently retains exact spaces.
                var joined_visible: std.ArrayList(u8) = .empty;
                for (projected.rows) |row| {
                    try std.testing.expect(terminal.cellWidth(row.bytes) <= 8);
                    const visible_row = try NarrowTableTest.plain(a, row.bytes);
                    for (visible_row) |byte| {
                        if (byte != ' ' and byte != '\n') try joined_visible.append(a, byte);
                    }
                }
                const visible = joined_visible.items;
                try std.testing.expectEqualStrings("[layoutunavailable;showingcompletetext]HEAD[image:STAR]TAIL", visible);
                for ([_][]const u8{ "HEAD", "STAR", "TAIL" }) |needle|
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, visible, needle));
            }
        }
        // A table cell uses a borrowed report sink during staged measurement.
        // It must retain the occurrence as well as disclose its unavailable box.
        const table: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = decoded_spans }} }} };
        var cells: std.Io.Writer.Allocating = .init(a);
        try blocksText(&cells.writer, &.{.{ .kind = .table, .table = table }}, false);
        try std.testing.expect(std.mem.indexOf(u8, cells.written(), "layout unavailable") != null);
        for ([_][]const u8{ "HEAD", "STAR", "TAIL" }) |needle|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cells.written(), needle));
        try std.testing.expectEqualDeep(occurrence, image_spans[1].image.?.occurrence_layout.?);
    }
    image_spans[1].image.?.occurrence_layout = null;
    try std.testing.expectEqualSlices(u8, legacy_bytes, try codec.encodeAlloc(a, .{ .entry = entry }));
    var legacy_after: std.Io.Writer.Allocating = .init(a); try spansText(&legacy_after.writer, &image_spans, false);
    try std.testing.expectEqualStrings(legacy_text.written(), legacy_after.written());
    image_spans[1].image.?.occurrence_layout = layouts[0];
    image_spans[1].image.?.occurrence_layout.?.padding_left.value = -1;
    var invalid: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.InvalidPresentation, spansText(&invalid.writer, &image_spans, false));
    try std.testing.expectEqual(@as(usize, 0), invalid.written().len);
}

test "CSS-only R intrinsic table keeps absent legacy hints and full terminal body actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    const zero = T.StyleEdges.all(.{ .unit = .px, .value = 0 });
    const policy: T.TableBlockViewport = .{ .max_viewport_width_px = 639,
        .box_style = .{ .border = .none, .margins = zero }, .box_sizing = .border_box,
        .max_width = .{ .unit = .percent, .value = 100 }, .grid_style = .{ .collapse = .collapse },
        .grid_direction = .ltr, .language = "ru", .focus_paint = .{ .mode = .ua_auto },
        .intrinsic_containing_direction = .ltr };
    const table: T.Table = .{ .geometry = null,
        .style = .{ .border = .none, .collapse = .collapse, .margins = zero }, .block_viewport = &policy,
        .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .kind = .link, .text = "CSS_R_BODY", .target = "Exact target" }} },
            .{ .spans = &.{.{ .text = "CSS_R_TAIL" }} }} }} };
    const source: T.Stored = .{ .entry = .{ .title = "CSS R output", .kind = .citations,
        .sections = &.{.{ .level = 0, .title = "", .blocks = &.{.{ .kind = .table, .table = table }} }} } };
    const bytes = try codec.encodeAlloc(a, source);
    try std.testing.expectEqualStrings("DPRR", bytes[0..4]);
    var ordinary = try model.fromRecord(a, .{ .citations = .{ .title = source.entry.title, .payload = bytes } }); defer ordinary.deinit();
    try std.testing.expectEqualDeep(source.entry, ordinary.entry);
    try std.testing.expect(ordinary.entry.sections[0].blocks[0].table.?.geometry == null);
    const before = try std.json.Stringify.valueAlloc(a, ordinary.entry, .{});
    var text_out: std.Io.Writer.Allocating = .init(a); defer text_out.deinit();
    try tableTextWidth(&text_out.writer, ordinary.entry.sections[0].blocks[0].table.?, false, null, 80);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text_out.written(), terminal_geometry_notice));
    for ([_][]const u8{ "CSS_R_BODY", "CSS_R_TAIL" }) |body|
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text_out.written(), body));
    try std.testing.expectEqualStrings("Exact target", ordinary.entry.sections[0].blocks[0].table.?.rows[0].cells[0].spans[0].target);
    try std.testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, ordinary.entry, .{}));
    try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(a, .{ .entry = ordinary.entry }));
    // Partial legacy hints remain malformed; CSS-only means no hint record.
    var malformed = table; malformed.geometry = .{ .border = 1 };
    var refused: std.Io.Writer.Allocating = .init(a); defer refused.deinit();
    try std.testing.expectError(error.InvalidPresentation, tableTextWidth(&refused.writer, malformed, false, null, 80));
    try std.testing.expectEqual(@as(usize, 0), refused.written().len);
}

test "inline overlay terminal and metadata preserve source insertion order and complete codec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const F = struct {
        fn text(value: []const u8) model.Span {
            return .{ .text = value, .language = "ja", .font_scale = 1, .font_scale_basis = .normal_body };
        }
        const Collect = struct {
            a: std.mem.Allocator, text: std.ArrayList(u8) = .empty,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                for (values) |span| try self.text.appendSlice(self.a, span.text);
                return false;
            }
        };
    };
    const font: RubyTypes.InlineFontSnapshot = .{ .font_scale = 1, .font_scale_basis = .normal_body,
        .font_normalized = true, .language = "ja" };
    const first: RubyTypes.InlineBoxOverlayContent(model.Span) = .{ .before_child = 1,
        .owner_font = font, .text_align = .right, .spans = &.{F.text("\u{200b}")} };
    const second: RubyTypes.InlineBoxOverlayContent(model.Span) = .{ .before_child = 1,
        .owner_font = font, .text_align = .left, .spans = &.{F.text("X")} };
    var group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    const owner = InlineBoxOutputTest.owner(&.{F.text("a"), F.text("b"), F.text("c")}, &group);
    var overlays = [_]RubyTypes.InlineBoxOverlayFor(model.Span){group.overlays[0], group.overlays[0]};
    overlays[0].content = &first; overlays[1].content = &second; group.overlays = &overlays;
    var plain: std.Io.Writer.Allocating = .init(a); try spansPlainText(&plain.writer, &.{owner});
    var semantic: std.Io.Writer.Allocating = .init(a); try spansSemanticPlainText(&semantic.writer, &.{owner});
    var tty: std.Io.Writer.Allocating = .init(a); try spansText(&tty.writer, &.{owner}, false);
    try std.testing.expectEqualStrings("a\u{200b}Xbc", plain.written());
    try std.testing.expectEqualSlices(u8, plain.written(), semantic.written());
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "a\u{200b}Xbc", tty.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tty.written(), terminal_geometry_notice));
    var collected: F.Collect = .{ .a = a }; var remaining: usize = 8;
    try std.testing.expect(!try visitRubySpanLists(&.{owner}, &collected, 0, 0, &remaining, .ordinary));
    try std.testing.expectEqualSlices(u8, plain.written(), collected.text.items);
    try std.testing.expectEqual(@as(usize, 0), remaining);
    remaining = 7;
    try std.testing.expectError(error.InvalidPresentation, visitRubySpanLists(&.{owner}, &collected, 0, 0, &remaining, .ordinary));
    remaining = 100;
    try std.testing.expectError(error.InvalidPresentation,
        visitRubySpanLists(&.{owner}, &collected, RubyTypes.max_content_depth - 1, 0, &remaining, .ordinary));
    const entry: model.Entry = .{ .title = "overlay", .kind = .supplemental, .preamble_spans = &.{owner} };
    const Codec = @import("blob_encoder").presentation_codec;
    const encoded = try Codec.encodeAlloc(a, .{ .entry = entry });
    const decoded = try Codec.decodeAlloc(a, encoded, entry.title, entry.kind, null);
    try std.testing.expectEqualDeep(entry, decoded.entry);
    try std.testing.expectEqualSlices(u8, encoded, try Codec.encodeAlloc(a, decoded));
    try std.testing.expectEqualStrings("\u{200b}", group.overlays[0].content.?.spans[0].text);
}

test "terminal hidden wrapper and conditional rows visibly retain complete caption body actions and codec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const T = @import("blob_encoder").presentation_types;
    const codec = @import("blob_encoder").presentation_codec;
    for (0..3) |mode| {
        const table: T.Table = .{ .rows_hidden_max_width_px = if (mode != 1) 639 else null,
            .caption = &.{.{ .kind = .link, .target = "Caption", .text = "KEPTCAPTION" }},
            .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .kind = .external_link, .target = "https://example.test/row", .text = "KEPTROW" }} }} }} };
        const table_block: T.Block = .{ .kind = .table, .table = table };
        const block: T.Block = if (mode == 0) table_block else .{ .kind = .container, .container = .{
            .style = .{ .overflow = .hidden, .width = .fit_content,
                .screen_max_width = .{ .max_width_px = 639, .width = .auto, .max_width = .{ .length = .{ .unit = .percent, .value = 100 } } } },
            .blocks = &.{table_block} } };
        const entry: model.Entry = .{ .title = "conditional data", .kind = .supplemental,
            .sections = &.{.{ .level = 2, .title = "Body", .blocks = &.{ block,
                .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .target = "After", .text = "KEPTAFTER" }} } } }} };
        const before = try std.json.Stringify.valueAlloc(a, entry, .{});
        const expected_notices: usize = if (mode == 2) 2 else 1;
        for ([_]bool{ false, true }) |color| {
            var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
            try entryText(&plain.writer, entry, color);
            try std.testing.expectEqual(expected_notices, std.mem.count(u8, plain.written(), terminal_geometry_notice));
            for ([_][]const u8{ "KEPTCAPTION", "KEPTROW", "KEPTAFTER" }) |text|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain.written(), text));
            // Neither an unbounded stream nor a narrow/wide terminal allocation
            // becomes the source root CSS viewport or silently hides stored rows.
            for ([_]usize{ 40, 100 }) |columns| {
                var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
                var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
                var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines,
                    .table_columns = columns, .viewport_columns = columns };
                try blocksTextProjected(&frame.writer, entry.sections[0].blocks, color, &projection);
                try std.testing.expectEqual(expected_notices, std.mem.count(u8, frame.written(), terminal_geometry_notice));
                for ([_][]const u8{ "KEPTCAPTION", "KEPTROW", "KEPTAFTER" }) |text|
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), text));
            }
        }
        const Targets = struct {
            internal: usize = 0, external: usize = 0, caption: usize = 0, after: usize = 0,
            fn spans(self: *@This(), values: []const model.Span) !bool {
                for (values) |span| {
                    if (span.kind == .link) {
                        self.internal += 1;
                        if (std.mem.eql(u8, span.target, "Caption")) {
                            try std.testing.expectEqualStrings("KEPTCAPTION", span.text); self.caption += 1;
                        } else {
                            try std.testing.expectEqualStrings("After", span.target);
                            try std.testing.expectEqualStrings("KEPTAFTER", span.text); self.after += 1;
                        }
                    } else if (span.kind == .external_link) {
                        try std.testing.expectEqualStrings("https://example.test/row", span.target);
                        try std.testing.expectEqualStrings("KEPTROW", span.text); self.external += 1;
                    }
                }
                return false;
            }
        };
        var targets: Targets = .{}; _ = try visitEntrySpanLists(entry, &targets);
        try std.testing.expectEqual(@as(usize, 2), targets.internal);
        try std.testing.expectEqual(@as(usize, 1), targets.external);
        try std.testing.expectEqual(@as(usize, 1), targets.caption);
        try std.testing.expectEqual(@as(usize, 1), targets.after);
        try std.testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, entry, .{}));
        const stored: T.Stored = .{ .entry = entry };
        const bytes = try codec.encodeAlloc(a, stored);
        try std.testing.expectEqualStrings(codec.container_fonts_magic, bytes[0..4]);
        try std.testing.expectEqualDeep(stored, try codec.decodeAlloc(a, bytes, entry.title, .supplemental, null));
        if (mode != 1) try std.testing.expect(try T.resolveTableRowsHidden(table, 639));
    }
    try std.testing.expectError(error.UnsupportedTerminalGeometry, containerResolvedStyle(.{ .overflow = .hidden }, 80));
    try std.testing.expect(containerUnboundedGeometryUnavailable(.{ .overflow = .hidden }));
    var sink: std.Io.Writer.Allocating = .init(a); defer sink.deinit();
    const malformed: T.Table = .{ .rows_hidden_max_width_px = 0, .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "malformed" }} }} }} };
    try std.testing.expectError(error.InvalidPresentation, tableText(&sink.writer, malformed, false, null));
}

const InlineBoxRadiusPercent50OutputTest = struct {
    const title = "Vowel sign appearing in front of the initial consonant.";
    const thin = "\u{2009}";

    fn owner(children: []const model.Span, group: *RubyTypes.InlineBoxGroup(model.Span)) model.Span {
        group.* = .{ .padding = RubyTypes.StyleEdges.all(.{ .unit = .px, .value = 0 }),
            .border = RubyTypes.InlineBoxBorderEdges.all(.{ .dotted = .{
                .width = .{ .unit = .px, .value = 1 }, .color = .{ .rgb = "#808080" } } }),
            .spans = children, .radius = .{ .unit = .percent, .value = 50 } };
        // SMALL is a controlled semantic flag, not an inferred numeric font size.
        return .{ .small = true, .tooltip = title, .inline_style = .{ .cursor = .help },
            .inline_box_group = group };
    }

    const Observe = struct {
        allocator: std.mem.Allocator,
        actions: std.ArrayList(model.Span) = .empty,
        circles: std.ArrayList(model.Span) = .empty,
        fn spans(self: *@This(), values: []const model.Span) !bool {
            // The structural visitor calls each stored array before its children;
            // it is an ownership observer, not an ordered text projection.
            for (values) |span| {
                if (span.kind == .link or span.kind == .external_link)
                    try self.actions.append(self.allocator, span);
                if (span.inline_box_group != null) try self.circles.append(self.allocator, span);
            }
            return false;
        }
    };
};

test "percentage radius Output retains two authored e advisories thin spaces small flags and all actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = InlineBoxRadiusPercent50OutputTest;
    const codec = @import("blob_encoder").presentation_codec;
    const child: model.Span = .{ .text = "e", .small = true };
    var first_group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    var second_group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    const first = F.owner(&.{child}, &first_group);
    const second = F.owner(&.{child}, &second_group);
    try std.testing.expect(RubyTypes.validInlineBoxGroupOwner(first));
    try std.testing.expect(RubyTypes.validInlineBoxGroupOwner(second));
    const internal: model.Span = .{ .kind = .link, .text = "entry", .target = "Vowel",
        .target_fragment = "Description", .trail = "s", .language = "en" };
    const external: model.Span = .{ .kind = .external_link, .text = "source",
        .target = "https://example.test/vowels", .trail = ".", .language = "en" };
    const values = [_]model.Span{ .{ .text = "Before" ++ F.thin }, first,
        .{ .text = F.thin ++ "between" ++ F.thin }, second,
        .{ .text = F.thin ++ "after " }, internal, .{ .text = " " }, external };
    const expected_text = "Before" ++ F.thin ++ "e" ++ F.thin ++ "between" ++ F.thin ++
        "e" ++ F.thin ++ "after entrys source.";
    const stored: RubyTypes.Stored = .{ .entry = .{ .title = "percentage tooltip circles", .kind = .supplemental,
        .sections = &.{.{ .title = "Tooltip circles", .level = 2,
            .blocks = &.{.{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &values }} }} } }} }} } };
    const before_json = try std.json.Stringify.valueAlloc(a, stored, .{});

    var plain: std.Io.Writer.Allocating = .init(a);
    try spansPlainText(&plain.writer, &values);
    try std.testing.expectEqualStrings(expected_text, plain.written());
    for ([_]bool{ false, true }) |color| {
        var tty: std.Io.Writer.Allocating = .init(a);
        try spansText(&tty.writer, &values, color);
        const unpainted = try NarrowTableTest.plain(a, tty.written());
        try std.testing.expectEqualStrings(terminal_geometry_notice ++
            "[authored inline typography unavailable; preserving semantic text]\n" ++ expected_text, unpainted);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, unpainted, terminal_geometry_notice));
        try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, unpainted, F.thin));
    }
    var fallback = try RubyFallbackView.init(a, &values);
    defer fallback.deinit();
    try std.testing.expectEqual(@as(usize, values.len), fallback.values.len);
    for ([_]usize{ 1, 3 }) |at| {
        try std.testing.expectEqualStrings("e", fallback.values[at].text);
        try std.testing.expect(fallback.values[at].small);
        try std.testing.expect(fallback.values[at].inline_box_group == null);
    }
    try std.testing.expectEqualDeep(internal, fallback.values[5]);
    try std.testing.expectEqualDeep(external, fallback.values[7]);

    const encoded = try codec.encodeAlloc(a, stored);
    const decoded = try codec.decodeAlloc(a, encoded, stored.entry.title, stored.entry.kind, null);
    try std.testing.expectEqualDeep(stored, decoded);
    try std.testing.expectEqualSlices(u8, encoded, try codec.encodeAlloc(a, decoded));
    var observed: F.Observe = .{ .allocator = a };
    try std.testing.expect(!try visitEntrySpanLists(decoded.entry, &observed));
    try std.testing.expectEqual(@as(usize, 2), observed.actions.items.len);
    try std.testing.expectEqualDeep(internal, observed.actions.items[0]);
    try std.testing.expectEqualDeep(external, observed.actions.items[1]);
    try std.testing.expectEqual(@as(usize, 2), observed.circles.items.len);
    for (observed.circles.items) |circle| {
        try std.testing.expect(circle.kind == .text and circle.text.len == 0 and circle.target.len == 0);
        try std.testing.expectEqualStrings(F.title, circle.tooltip.?);
        try std.testing.expect(circle.inline_style.?.cursor.? == .help and circle.small);
        try std.testing.expect(circle.font_scale == null and circle.inline_style.?.line_height == null);
        const group = circle.inline_box_group.?;
        try std.testing.expectEqual(RubyTypes.StyleWidth{ .unit = .percent, .value = 50 }, group.radius.?);
        try std.testing.expectEqualDeep(first_group.border, group.border);
        try std.testing.expect(group.overlays.len == 0 and group.atomic_layout == null);
        try std.testing.expectEqual(@as(usize, 1), group.spans.len);
        try std.testing.expectEqualDeep(child, group.spans[0]);
    }
    try std.testing.expect(entryHasAdvisories(decoded.entry));
    var advice = try Advisories.init(a, decoded.entry);
    defer advice.deinit();
    // Identical label/title pairs are deduplicated only in Text details;
    // both original inline occurrences remain in the model and body above.
    try std.testing.expectEqual(@as(usize, 1), advice.items.items.len);
    try std.testing.expectEqualStrings("e", advice.items.items[0].label);
    try std.testing.expectEqualStrings(F.title, advice.items.items[0].tooltip);
    var details: std.Io.Writer.Allocating = .init(a);
    try advice.write(&details.writer);
    try std.testing.expectEqualStrings("\nText details\ne: " ++ F.title ++ "\n", details.written());

    var machine: std.Io.Writer.Allocating = .init(a);
    try json(&machine.writer, .{ .operation = .lookup, .query = stored.entry.title, .kind = .citations,
        .language = null, .record_count = 1, .total_matches = 1, .entries = &.{decoded.entry} });
    const parsed = try std.json.parseFromSlice(std.json.Value, a, machine.written(), .{});
    defer parsed.deinit();
    const emitted = parsed.value.object.get("entries").?.array.items[0];
    const entry_json = try std.json.Stringify.valueAlloc(a, emitted, .{});
    const exported = try std.json.parseFromSlice(model.Entry, a, entry_json, .{});
    defer exported.deinit();
    const exported_stored: RubyTypes.Stored = .{ .schema = stored.schema, .entry = exported.value };
    try std.testing.expectEqualDeep(stored, exported_stored);
    try std.testing.expectEqualSlices(u8, encoded, try codec.encodeAlloc(a, exported_stored));
    const exported_values = exported.value.sections[0].blocks[0].table.?.rows[0].cells[0].spans;
    var exported_text: std.Io.Writer.Allocating = .init(a);
    try spansPlainText(&exported_text.writer, exported_values);
    try std.testing.expectEqualStrings(expected_text, exported_text.written());
    try std.testing.expectEqualStrings(before_json, try std.json.Stringify.valueAlloc(a, stored, .{}));
    try std.testing.expect(first.inline_box_group == &first_group and second.inline_box_group == &second_group);
}

test "percentage radius Output refuses malformed circle geometry and charges only its stored owner and child" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = InlineBoxRadiusPercent50OutputTest;
    const codec = @import("blob_encoder").presentation_codec;
    var group: RubyTypes.InlineBoxGroup(model.Span) = undefined;
    const owner = F.owner(&.{.{ .text = "e", .small = true }}, &group);
    var short: F.Observe = .{ .allocator = a };
    var remaining: usize = 1;
    try std.testing.expectError(error.InvalidPresentation,
        visitRubySpanLists(&.{owner}, &short, 0, 0, &remaining, .ordinary));
    var exact: F.Observe = .{ .allocator = a };
    remaining = 2;
    try std.testing.expect(!try visitRubySpanLists(&.{owner}, &exact, 0, 0, &remaining, .ordinary));
    try std.testing.expectEqual(@as(usize, 0), remaining);
    try std.testing.expectEqual(@as(usize, 1), exact.circles.items.len);
    try std.testing.expectEqual(@as(usize, 0), exact.actions.items.len);

    const saved_group = group;
    for (0..4) |mode| {
        group = saved_group;
        switch (mode) {
            0 => group.radius = .{ .unit = .em, .value = 0.5 },
            1 => group.radius = .{ .unit = .percent, .value = -1 },
            2 => group.border.right = .{ .solid = group.border.top.dotted },
            3 => group.border.bottom = .{ .dotted = .{ .width = .{ .unit = .px, .value = 2 },
                .color = .{ .rgb = "#808080" } } },
            else => unreachable,
        }
        try std.testing.expect(!RubyTypes.validInlineBoxGroupOwner(owner));
        var sink: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectError(error.InvalidPresentation, spansText(&sink.writer, &.{owner}, false));
        try std.testing.expectEqual(@as(usize, 0), sink.written().len);
        try std.testing.expectError(error.InvalidPresentation,
            codec.encodeAlloc(a, .{ .entry = .{ .title = "invalid circle", .kind = .supplemental,
                .preamble_spans = &.{owner} } }));
    }
    group = saved_group;
    try std.testing.expect(RubyTypes.validInlineBoxGroupOwner(owner));
}

test "resolved Table and Cell borders visibly retain terminal body actions codec and projected refusal" {
    const a = std.testing.allocator;
    const T = MTerminalTest.T;
    const codec = @import("blob_encoder").presentation_codec;
    const resolved = [_]T.StyleBorder{
        .{ .resolved_edges = .{
            .top = .{ .outset = .{ .width = .{ .unit = .px, .value = 1 }, .paint = .{ .rgb = "#dddddd" } } },
            .right = .{ .inset = .{ .width = .{ .unit = .em, .value = 0.25 }, .paint = .owner_current_color } },
            .bottom = .{ .dotted = .{ .width = .{ .unit = .px, .value = 2 }, .paint = .{ .rgb = "#112233" } } },
            .left = .{ .solid = .{ .width = .{ .unit = .px, .value = 3 }, .paint = .owner_current_color } },
        } },
        .{ .resolved_edges = .{ .top = .none, .right = .none, .bottom = .none, .left = .none } },
        .{ .resolved_edges = .{ .top = .hidden, .right = .none, .bottom = .hidden, .left = .none } },
    };
    const old_edges: T.StyleBorder = .{ .edges = .{ .top = .none, .right = .none, .bottom = .none, .left = .none } };
    for (resolved, 0..) |border, border_index| {
        // Same-scope storage keeps every Table/Row/Cell slice live through all
        // render, visitor and codec calls, including mutable owner variants.
        for ([_]u8{ 0, 1, 2 }) |owner| {
            errdefer std.debug.print("RESOLVED_BORDER_TERMINAL border={d} owner={d}\n", .{ border_index, owner });
            const cells = [_]T.Cell{.{ .style = if (owner != 0) .{ .border = border } else null, .spans = MTerminalTest.child.spans }};
            const rows = [_]T.Row{.{ .cells = &cells }};
            const table: model.Table = .{ .style = if (owner != 1) .{ .border = border } else null, .rows = &rows };
            const blocks = [_]model.Block{.{ .kind = .table, .table = table }};
            const sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &blocks }};
            const entry: model.Entry = .{ .title = "resolved border terminal", .kind = .supplemental, .sections = &sections };
            const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);

            var old_cells = cells;
            if (owner != 0) old_cells[0].style = .{ .border = old_edges };
            const old_rows = [_]T.Row{.{ .cells = &old_cells }};
            const old_table: model.Table = .{ .style = if (owner != 1) .{ .border = old_edges } else null, .rows = &old_rows };
            const old_blocks = [_]model.Block{.{ .kind = .table, .table = old_table }};
            const old_sections = [_]model.Section{.{ .level = 2, .title = "Body", .blocks = &old_blocks }};
            var old_entry = entry; old_entry.sections = &old_sections;
            for ([_]bool{ false, true }) |color| {
                var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
                var old_text: std.Io.Writer.Allocating = .init(a); defer old_text.deinit();
                try entryText(&text.writer, entry, color);
                try entryText(&old_text.writer, old_entry, color);
                try std.testing.expectEqualStrings(old_text.written(), text.written());
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), terminal_geometry_notice));
                for ([_][]const u8{ "KEPT", "TAIL" }) |needle|
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), needle));
                for ([_]usize{ 24, 80 }) |columns| {
                    var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
                    var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
                    var floats: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = columns }; defer floats.events.deinit(a);
                    var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = columns, .float_flow = &floats };
                    try blocksTextProjected(&frame.writer, &blocks, color, &projection);
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), terminal_geometry_notice));
                    const layout = try floatLayoutAlloc(a, frame.written(), columns, lines.items, floats.events.items, color); defer layout.deinit(a);
                    try std.testing.expectEqual(@as(usize, 1), layout.unsupported);
                    for ([_][]const u8{ "KEPT", "TAIL" }) |needle|
                        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), needle));
                }
            }
            var actions: MTerminalTest.Targets = .{}; _ = try visitEntrySpanLists(entry, &actions);
            try std.testing.expectEqual(@as(usize, 1), actions.internal);
            try std.testing.expectEqual(@as(usize, 1), actions.external);
            const bytes = try codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(bytes);
            var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
            try std.testing.expectEqualDeep(T.Stored{ .entry = entry }, try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null));
            const after = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(after);
            try std.testing.expectEqualStrings(before, after);
        }
    }
    // Existing nonphysical border variants keep their previous text behavior.
    for ([_]?T.StyleBorder{ null, .none, .{ .solid = .{ .width = .{ .unit = .px, .value = 1 }, .color = "#dddddd" } } }) |border| {
        const cells = [_]T.Cell{.{ .style = if (border) |value| .{ .border = value } else null, .spans = MTerminalTest.child.spans }};
        const rows = [_]T.Row{.{ .cells = &cells }};
        const table: model.Table = .{ .style = if (border) |value| .{ .border = value } else null, .rows = &rows };
        const blocks = [_]model.Block{.{ .kind = .table, .table = table }};
        var text: std.Io.Writer.Allocating = .init(a); defer text.deinit();
        try blocksText(&text.writer, &blocks, false);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), terminal_geometry_notice) == null);
        for ([_][]const u8{ "KEPT", "TAIL" }) |needle|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), needle));
    }
}

test "stacked Old English appendix retains column names only from a simple header row" {
    const T = @import("blob_encoder").presentation_types;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "№", "Englisc", "Þéodisc", "Niðerlendisc", "Lang3", "Lang4", "Lang5", "Lang6", "Lang7", "Eald Noren" };
    var head: [names.len]T.Cell = undefined;
    var spans: [names.len]T.Span = undefined;
    for (names, 0..) |name, i| {
        spans[i] = .{ .text = name };
        if (i == 1 or i == 2 or i == 3 or i == 9) spans[i] = .{ .kind = .link, .text = name, .target = name };
        head[i] = .{ .header = i != 0, .spans = spans[i..][0..1] };
    }
    var body: [names.len]T.Cell = @splat(.{});
    body[0].spans = &.{.{ .text = "207" }};
    body[1].spans = &.{.{ .kind = .link, .text = "nama", .target = "nama" }};
    const table: T.Table = .{ .rows = &.{ .{ .cells = &head }, .{ .cells = &body } } };
    var out: std.Io.Writer.Allocating = .init(a);
    try tableTextWidth(&out.writer, table, false, null, 41);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Row 2, column 2 (Englisc)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Row 2, column 1\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "nama"));
    spans[1].text = "E\x1bn";
    try std.testing.expectEqualStrings("E\\u{1b}n", (try stackedColumnLabels(a, table, 41))[1]);
    body[0].rowspan = 2;
    try std.testing.expectEqual(@as(usize, 0), (try stackedColumnLabels(a, table, 41)).len);
    body[0].rowspan = 1;
    body[0].header = true;
    try std.testing.expectEqual(@as(usize, 0), (try stackedColumnLabels(a, table, 41)).len);
    body[0].header = false;
    body[0].nested_table = .{};
    try std.testing.expectEqual(@as(usize, 0), (try stackedColumnLabels(a, table, 41)).len);
}

test "float capture owns each nested geometry notice without advancing the source cursor" {
    const a = std.testing.allocator;
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 90 };
    defer flow.events.deinit(a);
    try frame.writer.writeAll("before\n");
    try appendProjectionFallback(&flow);
    const start = frame.written().len;
    flow.capturing = true;
    try frame.writer.writeAll("notice\n");
    for (0..3) |_| try appendProjectionFallback(&flow);
    try frame.writer.writeAll("[image] 薬指\n");
    try flow.record(.{ .kind = .table, .table = .{ .style = .{ .float_side = .left } } }, start);
    try std.testing.expectEqual(@as(usize, 2), flow.events.items.len);
    const owner = flow.events.items[1];
    try std.testing.expect(owner.kind == .float_grid and owner.start == start and owner.end == frame.written().len);
    try std.testing.expectEqual(@as(usize, 3), owner.projection_fallbacks);
    const layout = try floatLayoutAlloc(a, frame.written(), 90, &.{}, flow.events.items, false);
    defer layout.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), layout.unsupported);
    for ([_][]const u8{ "before", "notice", "[image] 薬指" }) |text| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, layout.text, text));
    }
    const overlapping = [_]FlowEvent{ .{ .kind = .text, .start = 0, .end = start + 1 }, owner };
    try std.testing.expectError(error.InvalidTerminalFlow, floatLayoutAlloc(a, frame.written(), 90, &.{}, &overlapping, false));
}

const RubyAnnotationMarginTerminalTest = struct {
    fn withMargins(a: std.mem.Allocator, original: model.Span, margins: ?RubyTypes.RubyAnnotationMargins) !model.Span {
        const ruby = try a.create(RubyTypes.Ruby(model.Span));
        ruby.* = original.ruby.?.*;
        const segments = try a.dupe(RubyTypes.RubySegment(model.Span), ruby.segments);
        const annotations = try a.dupe(RubyTypes.RubyAnnotation(model.Span), segments[0].annotations);
        annotations[0].margins = margins;
        segments[0].annotations = annotations;
        ruby.segments = segments;
        var result = original;
        result.ruby = ruby;
        return result;
    }
};

test "Ruby annotation margins preserve terminal base reading rp and action bytes with one geometry notice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = try RubyTerminalTest.owner(a,
        &.{.{ .kind = .link, .text = "字", .target = "Base", .target_fragment = "part", .bold = true }},
        &.{.{ .kind = .external_link, .text = "じ", .target = "https://example.test/reading", .italic = true }},
        &.{.{ .kind = .link, .text = "(", .target = "Opening", .underline = true }}, &.{.{ .text = ")" }});
    const zero: RubyTypes.RubyAnnotationMargins = .{
        .top = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .em, .value = 0 },
    };
    const margins: RubyTypes.RubyAnnotationMargins = .{
        .top = .{ .unit = .em, .value = 0.25 }, .bottom = .{ .unit = .px, .value = 3 },
    };
    var original_ansi: std.Io.Writer.Allocating = .init(a);
    try spansText(&original_ansi.writer, &.{original}, true);
    for ([_]?RubyTypes.RubyAnnotationMargins{ null, zero, margins }) |pair| {
        const owner = try RubyAnnotationMarginTerminalTest.withMargins(a, original, pair);
        const values = [_]model.Span{ .{ .text = "before " }, owner, owner, .{ .text = " after" } };
        const warned = if (pair) |value| value.top.value != 0 or value.bottom.value != 0 else false;
        var rendered: std.Io.Writer.Allocating = .init(a);
        try spansText(&rendered.writer, &values, false);
        try std.testing.expectEqualStrings(if (warned)
            terminal_geometry_notice ++ "before 字(じ)字(じ) after"
        else "before 字(じ)字(じ) after", rendered.written());
        var plain: std.Io.Writer.Allocating = .init(a);
        try spansPlainText(&plain.writer, &values);
        try std.testing.expectEqualStrings("before 字(じ)字(じ) after", plain.written());
        var ansi: std.Io.Writer.Allocating = .init(a);
        try spansText(&ansi.writer, &.{owner}, true);
        const prefix: usize = if (warned) terminal_geometry_notice.len else 0;
        if (warned) try std.testing.expect(std.mem.startsWith(u8, ansi.written(), terminal_geometry_notice));
        try std.testing.expectEqualStrings(original_ansi.written(), ansi.written()[prefix..]);
        const Actions = struct {
            base: usize = 0,
            reading: usize = 0,
            rp: usize = 0,
            fn spans(self: *@This(), items: []const model.Span) !bool {
                for (items) |span| {
                    if (std.mem.eql(u8, span.target, "Base")) {
                        try std.testing.expectEqualStrings("part", span.target_fragment.?);
                        try std.testing.expect(span.bold);
                        self.base += 1;
                    } else if (std.mem.eql(u8, span.target, "https://example.test/reading")) {
                        try std.testing.expect(span.italic);
                        self.reading += 1;
                    } else if (std.mem.eql(u8, span.target, "Opening")) {
                        try std.testing.expect(span.underline);
                        self.rp += 1;
                    }
                }
                return false;
            }
        };
        var actions: Actions = .{};
        _ = try visitEntrySpanLists(.{ .title = "Margins", .kind = .supplemental, .preamble_spans = &values }, &actions);
        try std.testing.expectEqual(@as(usize, 2), actions.base);
        try std.testing.expectEqual(@as(usize, 2), actions.reading);
        try std.testing.expectEqual(@as(usize, 2), actions.rp);
        try std.testing.expectEqualDeep(pair, owner.ruby.?.segments[0].annotations[0].margins);
        try std.testing.expect(original.ruby.?.segments[0].annotations[0].margins == null);
    }
}

test "Ruby annotation margin notice reaches empty nested and later levels without inventing text or hiding geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const margins: RubyTypes.RubyAnnotationMargins = .{
        .top = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .em, .value = 0.5 },
    };
    const zero: RubyTypes.RubyAnnotationMargins = .{
        .top = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .em, .value = 0 },
    };
    var empty = try RubyTerminalTest.owner(a, &.{}, &.{}, &.{}, &.{});
    empty.inline_style = .{ .line_height = .{ .font_relative = .{ .factor = 1.2, .font = .{} } } };
    for ([_]?RubyTypes.RubyAnnotationMargins{ null, zero, margins }) |pair| {
        const owner = try RubyAnnotationMarginTerminalTest.withMargins(a, empty, pair);
        const outer = try RubyTerminalTest.owner(a, &.{owner}, &.{}, &.{}, &.{});
        var rendered: std.Io.Writer.Allocating = .init(a);
        try spansText(&rendered.writer, &.{outer}, false);
        try std.testing.expectEqualStrings(if (pair != null and pair.?.bottom.value != 0) terminal_geometry_notice else "", rendered.written());
        var plain: std.Io.Writer.Allocating = .init(a);
        try spansPlainText(&plain.writer, &.{outer});
        try std.testing.expectEqualStrings("", plain.written());
    }
    // A zero first level must not conceal margins on a later annotation.
    const annotations = [_]RubyTypes.RubyAnnotation(model.Span){
        .{ .owner = .{ .font = .{} }, .base_start = 0, .base_count = 1, .level = 0, .spans = &.{}, .margins = zero },
        .{ .owner = .{ .font = .{} }, .base_start = 0, .base_count = 1, .level = 1, .spans = &.{}, .margins = margins },
    };
    const ruby: RubyTypes.Ruby(model.Span) = .{ .segments = &.{.{
        .bases = &.{.{ .owner = .{ .font = .{} }, .spans = &.{.{ .text = "base" }} }}, .annotations = &annotations,
    }} };
    var levels: std.Io.Writer.Allocating = .init(a);
    try spansText(&levels.writer, &.{.{ .text = "", .ruby = &ruby }}, false);
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "base", levels.written());
    // Original equality may affect native auto-hiding; terminal text is no proof
    // that these authored margins have no geometry.
    const equal = try RubyAnnotationMarginTerminalTest.withMargins(a,
        try RubyTerminalTest.owner(a, &.{.{ .text = "same" }}, &.{.{ .text = "same" }}, &.{}, &.{}), margins);
    var equal_text: std.Io.Writer.Allocating = .init(a);
    try spansText(&equal_text.writer, &.{equal}, false);
    try std.testing.expectEqualStrings(terminal_geometry_notice ++ "same（same）", equal_text.written());
    var nested = try RubyAnnotationMarginTerminalTest.withMargins(a, empty, margins);
    for (1..RubyTypes.max_ruby_depth) |_| {
        const children = try a.dupe(model.Span, &.{nested});
        nested = try RubyTerminalTest.owner(a, children, &.{}, &.{}, &.{});
    }
    var limit: std.Io.Writer.Allocating = .init(a);
    try spansText(&limit.writer, &.{nested}, false);
    try std.testing.expectEqualStrings(terminal_geometry_notice, limit.written());
    const over = try RubyTerminalTest.owner(a, &.{nested}, &.{}, &.{}, &.{});
    var refused: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.InvalidPresentation, spansText(&refused.writer, &.{over}, false));
    try std.testing.expectEqual(@as(usize, 0), refused.written().len);
}

test "Ruby annotation margins cannot conceal invalid values or empty invalid action children in terminal fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = try RubyTerminalTest.owner(a, &.{.{ .text = "base" }}, &.{}, &.{}, &.{});
    for ([_]f32{ -1, std.math.inf(f32), std.math.nan(f32) }) |invalid| {
        const owner = try RubyAnnotationMarginTerminalTest.withMargins(a, original, .{
            .top = .{ .unit = .em, .value = invalid }, .bottom = .{ .unit = .px, .value = 0 },
        });
        var rendered: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectError(error.InvalidPresentation, spansText(&rendered.writer, &.{owner}, false));
        try std.testing.expectEqual(@as(usize, 0), rendered.written().len);
    }
    const invalid_child = try RubyAnnotationMarginTerminalTest.withMargins(a,
        try RubyTerminalTest.owner(a, &.{.{ .text = "base" }}, &.{.{ .kind = .link, .text = "", .target = "" }}, &.{}, &.{}), .{
            .top = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .em, .value = 0 },
        });
    var rendered: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.InvalidPresentation, spansText(&rendered.writer, &.{invalid_child}, false));
    try std.testing.expectEqual(@as(usize, 0), rendered.written().len);
}


test "Ruby margin refusal stays in its captured owning flow and preserves decoded text actions and JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const codec = @import("blob_encoder").presentation_codec;
    const original = try RubyTerminalTest.owner(a,
        &.{.{ .kind = .link, .text = "RTBASE", .target = "Base", .target_fragment = "kept" }},
        &.{.{ .kind = .external_link, .text = "RTREAD", .target = "https://example.test/rt" }},
        &.{.{ .text = "[" }}, &.{.{ .text = "]" }});
    const zero: RubyTypes.RubyAnnotationMargins = .{
        .top = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .em, .value = 0 },
    };
    const nonzero: RubyTypes.RubyAnnotationMargins = .{
        .top = .{ .unit = .em, .value = 0.25 }, .bottom = .{ .unit = .px, .value = 3 },
    };
    for ([_]?RubyTypes.RubyAnnotationMargins{ null, zero, nonzero }) |margins| {
        const owner = try RubyAnnotationMarginTerminalTest.withMargins(a, original, margins);
        const values = [_]model.Span{ owner, owner };
        const entry: model.Entry = .{ .title = "RT captured flow", .kind = .citations, .preamble_spans = &values };
        const before_json = try std.json.Stringify.valueAlloc(a, entry, .{});
        const bytes = try codec.encodeAlloc(a, .{ .entry = entry });
        var doc = try model.fromRecord(a, .{ .citations = .{ .title = entry.title, .payload = bytes } }); defer doc.deinit();
        try std.testing.expectEqualDeep(entry, doc.entry);
        const decoded = doc.entry.preamble_spans;
        const warned = if (margins) |pair| pair.top.value != 0 or pair.bottom.value != 0 else false;
        const wanted_count: usize = if (warned) 1 else 0;
        for (0..3) |route| {
            var frame: std.Io.Writer.Allocating = .init(a);
            var lines: std.ArrayList(terminal.PoemLine) = .empty;
            var flow: FloatProjection = .{ .allocator = a, .frame = &frame, .columns = 90 };
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines,
                .float_flow = if (route == 0) &flow else null,
                .geometry_report = if (route == 1) &flow else null };
            // The third route is a staged caption/cell carrying only its owning report sink.
            const paint: ?SpanContainerPaint = if (route == 2) .{ .geometry_report = &flow } else null;
            try frame.writer.writeAll("BEFORE\n");
            const start = frame.written().len;
            flow.capturing = true;
            var state: SpanDisplayState = .{};
            try spansTextDisplayWithState(&frame.writer, decoded, false,
                if (route < 2) &projection else null, false, null, false, null, paint, &state);
            try frame.writer.writeByte('\n');
            const end = frame.written().len;
            try std.testing.expectEqual(@as(usize, 0), flow.events.items.len);
            try std.testing.expectEqual(wanted_count, flow.captured_fallbacks);
            try flow.record(.{ .kind = .table, .table = .{ .style = .{ .float_side = .left } } }, start);
            flow.capturing = false;
            flow.captured_fallbacks = 0;
            try frame.writer.writeAll("AFTER\n");
            try std.testing.expectEqual(@as(usize, 1), flow.events.items.len);
            const event = flow.events.items[0];
            try std.testing.expect(event.kind == .float_grid and event.start == start and event.end == end);
            try std.testing.expectEqual(wanted_count, event.projection_fallbacks);
            try std.testing.expectEqualStrings(if (warned)
                "BEFORE\n" ++ terminal_geometry_notice ++ "RTBASE[RTREAD]RTBASE[RTREAD]\nAFTER\n"
            else "BEFORE\nRTBASE[RTREAD]RTBASE[RTREAD]\nAFTER\n", frame.written());
            const layout = try floatLayoutAlloc(a, frame.written(), 90, lines.items, flow.events.items, false);
            try std.testing.expectEqual(wanted_count, layout.unsupported);
            for ([_][]const u8{ "BEFORE", "AFTER" }) |text|
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, layout.text, text));
            for ([_][]const u8{ "RTBASE", "RTREAD" }) |text|
                try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, layout.text, text));
        }
        var machine: std.Io.Writer.Allocating = .init(a);
        try json(&machine.writer, .{ .operation = .lookup, .query = entry.title, .kind = .citations,
            .language = null, .record_count = 1, .total_matches = 1, .entries = &.{doc.entry} });
        const parsed = try std.json.parseFromSlice(std.json.Value, a, machine.written(), .{}); defer parsed.deinit();
        const exported_json = try std.json.Stringify.valueAlloc(a, parsed.value.object.get("entries").?.array.items[0], .{});
        const exported = try std.json.parseFromSlice(model.Entry, a, exported_json, .{}); defer exported.deinit();
        try std.testing.expectEqualDeep(entry, exported.value);
        try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(a, .{ .entry = exported.value }));
        try std.testing.expectEqualStrings(before_json, try std.json.Stringify.valueAlloc(a, entry, .{}));
    }
}

test "terminal chooses paired text paint only with an established scheme" {
    const spans = [_]model.Span{.{ .text = "headword", .foreground = "#333333", .inline_style = .{ .dark_foreground = "#e0e0e0" } }};
    for ([_]?bool{ false, true, null }) |scheme| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator); defer out.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(std.testing.allocator);
        var projection: PoemProjection = .{ .allocator = std.testing.allocator, .frame = &out, .lines = &lines, .dark_theme = scheme };
        try spansTextProjected(&out.writer, &spans, true, &projection);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "headword"));
        try std.testing.expectEqual(scheme == false, std.mem.indexOf(u8, out.written(), "\x1b[38;2;51;51;51m") != null);
        try std.testing.expectEqual(scheme == true, std.mem.indexOf(u8, out.written(), "\x1b[38;2;224;224;224m") != null);
    }
}

test "terminal wrapped heading projects its own frame and keeps folding and following body outside" {
    const a = std.testing.allocator;
    const T = ContainerTypes;
    const zero: T.StyleLength = .{ .unit = .px, .value = 0 };
    const edges: T.StyleEdges = .{ .top = zero, .right = zero, .bottom = zero, .left = zero };
    var margins = edges;
    margins.top = .{ .unit = .em, .value = 0.4 };
    var padding = edges;
    padding.top = .{ .unit = .em, .value = 1.25 };
    var borders = T.ContainerBorderEdges.all(.none);
    borders.top = .{ .dashed = .{ .width = .{ .unit = .px, .value = 1 },
        .color = .{ .light_dark = .{ .light = "#a2a9b1", .dark = "#72777d" } } } };
    const style: T.SectionHeadingStyle = .{
        .box = .{ .margins = edges, .padding = edges, .border = .none, .clear = .none,
            .line_height = .{ .multiplier = 1.6 }, .owner_font_scale = 1.2,
            .positioning = .relative_auto, .font_family = .sans_serif },
        .font = .{ .font_scale = 1.2, .font_scale_basis = .normal_body, .language = "id", .bold = true },
        .direction = .ltr,
        .wrappers = .{ .outer = .{ .margins = margins, .border = .{ .edges = borders }, .overflow = .visible_x_clip_y },
            .inner = .{ .padding = padding }, .title_block_padding_right = .{ .unit = .em, .value = 3.2 } },
    };
    const blocks = [_]model.Block{
        .{ .kind = .heading, .level = 3, .spans = &.{.{ .text = "babua [bug]", .font_scale = 1.68,
            .inline_style = .{ .line_height = .{ .computed = .{ .value = 2.352, .font_scale_basis = .normal_body } } } }} },
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "following body", .target = "Kept" }} },
    };
    var section: model.Section = .{ .level = 3, .title = "babua [bug]", .heading_style = style, .blocks = &blocks };
    const entry: model.Entry = .{ .kind = .supplemental, .title = "babua", .sections = (&section)[0..1] };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{});
    defer a.free(before);
    const shape = (try sectionHeadingTerminal(section)).?;
    try std.testing.expectEqual(@as(usize, 8), shape.right_cells);
    try std.testing.expectEqual(@as(usize, 3), shape.line_rows);
    for ([_]usize{ 18, 40 }) |columns| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var points: std.ArrayList(terminal.PoemLine) = .empty;
        defer points.deinit(a);
        var projection: PoemProjection = .{ .allocator = a, .frame = &out, .lines = &points, .table_columns = columns };
        try entryTextWithDetailsProjected(&out.writer, entry, false, true, &projection);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), terminal_heading_notice) != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "following body") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "----") != null);
        const body = std.mem.indexOf(u8, out.written(), "following body").?;
        try std.testing.expect(body != 0 and out.written()[body - 1] == '\n');
        out.clearRetainingCapacity();
        points.clearRetainingCapacity();
        projection.scanned = 0;
        projection.line_start = 0;
        const selected = try entryTextFoldedProjected(&out, entry, false, .{ .details = true }, &.{}, 0, &projection);
        try std.testing.expect(std.mem.startsWith(u8, out.written()[selected..], "> babua"));
        try std.testing.expect(std.mem.indexOf(u8, out.written()[selected..], "following body") != null);
        if (columns == 18) {
            try std.testing.expect(std.mem.indexOf(u8, out.written()[selected..], "> babua\n\n\n[bug]") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, out.written()[selected..], "> babua [bug]\n\n\n") != null);
        }
    }
    const after = try std.json.Stringify.valueAlloc(a, entry, .{});
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    // This spacing-mark cluster occupies three terminal cells and remains one
    // editing/wrapping unit. Two inner columns must refuse it without clipping.
    terminal.initLocale();
    const wide_text = "काः";
    try std.testing.expectEqual(@as(usize, 3), terminal.cellWidth(wide_text));
    var wide = section;
    wide.title = wide_text;
    wide.blocks = &.{.{ .kind = .heading, .level = 3, .spans = &.{.{ .text = wide_text }} }};
    var tiny: std.Io.Writer.Allocating = .init(a);
    defer tiny.deinit();
    var tiny_points: std.ArrayList(terminal.PoemLine) = .empty;
    defer tiny_points.deinit(a);
    var tiny_projection: PoemProjection = .{ .allocator = a, .frame = &tiny, .lines = &tiny_points, .table_columns = 10 };
    try std.testing.expectError(error.UnsupportedTerminalGeometry,
        sectionHeadingTextProjected(&tiny.writer, wide, false, &tiny_projection, "", ""));
    try std.testing.expectEqual(@as(usize, 0), tiny.written().len);
    tiny_projection.table_columns = 11;
    _ = try sectionHeadingTextProjected(&tiny.writer, wide, false, &tiny_projection, "", "");
    try std.testing.expect(std.mem.indexOf(u8, tiny.written(), wide_text) != null);
    // A valid but unimplemented box field must still refuse before any entry
    // bytes are written. It cannot be silently lost by the wrapper projection.
    section.heading_style.?.box.background = .{ .rgb = "#ffffff" };
    var refused: std.Io.Writer.Allocating = .init(a);
    defer refused.deinit();
    try std.testing.expectError(error.UnsupportedSectionHeadingStyle, entryText(&refused.writer, entry, false));
    try std.testing.expectEqual(@as(usize, 0), refused.written().len);
}

test "terminal source image needs a compiled occurrence with the exact filename" {
    const image: model.Media = .{ .file = "needle.jpg", .kind = .image, .caption = "caption" };
    var entry: model.Entry = .{ .title = "fixture", .kind = .citations, .media = &.{image} };
    try std.testing.expectEqual(MediaOccurrence.absent, try imageMediaOccurrence(entry, image.file));
    entry.preamble_spans = &.{
        .{ .image = .{ .file = "Needle.jpg", .width_px = 30 } },
        .{ .kind = .link, .target = "File:needle.jpg", .text = "bare link" },
    };
    try std.testing.expectEqual(MediaOccurrence.absent, try imageMediaOccurrence(entry, image.file));
    entry.references = &.{.{
        .number = 1, .group_number = 1, .spans = &.{.{ .image = .{ .file = "needle.jpg", .width_px = 30 } }},
    }};
    try std.testing.expectEqual(MediaOccurrence.authored, try imageMediaOccurrence(entry, image.file));
}


// Interactive terminal projection only. Stored/JSON and the ordinary CLI keep
// the complete immutable Entry. Every address is a typed route from its section;
// neither text, reflow order nor shared slice addresses identify a control.
pub const DisclosureState = @import("disclosure_state.zig").State;
const DisclosurePath = @import("disclosure_state.zig").Path;
const DisclosureEdge = @import("disclosure_state.zig").Edge;
const DisclosureBodyProjection = struct { captions: *VisibleMediaCaptions, path: DisclosurePath };

fn disclosureBlocksContain(blocks: []const model.Block, depth: usize, work: *usize) anyerror!bool {
    if (depth >= 64) return error.InvalidPresentation;
    for (blocks) |block| {
        if (work.* == 0) return error.InvalidPresentation;
        work.* -= 1;
        if (ContainerTypes.contentBox(block)) |box| {
            if (box.disclosure != null or try disclosureBlocksContain(box.blocks, depth + 1, work)) return true;
        }
        if (block.table) |table| if (try disclosureTableContains(table, depth + 1, work)) return true;
        if (block.figure) |figure| if (figure.caption_blocks) |caption|
            if (try disclosureBlocksContain(caption, depth + 1, work)) return true;
        if (block.flow) |parts| if (try disclosureFlowContains(parts, depth + 1, work)) return true;
    }
    return false;
}
fn disclosureTableContains(table: model.Table, depth: usize, work: *usize) anyerror!bool {
    if (depth >= 64) return error.InvalidPresentation;
    if (table.caption_disclosure != null) return true;
    if (table.caption_blocks) |caption| if (try disclosureBlocksContain(caption, depth + 1, work)) return true;
    for (table.rows) |row| for (row.cells) |cell| {
        if (work.* == 0) return error.InvalidPresentation;
        work.* -= 1;
        if (cell.blocks) |blocks| {
            if (try disclosureBlocksContain(blocks, depth + 1, work)) return true;
        } else if (cell.nested_table) |nested| if (try disclosureTableContains(nested, depth + 1, work)) return true;
    };
    return false;
}
fn disclosureFlowContains(parts: anytype, depth: usize, work: *usize) anyerror!bool {
    if (depth >= 64) return error.InvalidPresentation;
    for (parts) |part| {
        if (work.* == 0) return error.InvalidPresentation;
        work.* -= 1;
        if (part.figure) |figure| if (figure.caption_blocks) |caption|
            if (try disclosureBlocksContain(caption, depth + 1, work)) return true;
        if (part.scope) |scope| if (try disclosureFlowContains(scope.parts, depth + 1, work)) return true;
    }
    return false;
}
fn disclosureChildren(p: *PoemProjection, captions: *VisibleMediaCaptions, blocks: []const model.Block, color: bool, path: DisclosurePath, edge: DisclosureEdge) anyerror!void {
    for (blocks, 0..) |block, i| try disclosureBlockText(p, captions, block, color, try path.child(edge, i, 0));
}
// At 8px/column and 16px/row, '|' paints the solid right edge and '.'
// paints the dotted bottom edge across the full surface, including the corner.
fn terminalDisclosureGeometryEdges(style: ContainerTypes.ContainerStyle, dark: ?bool) !terminalDisclosureGeometryBorder {
    var remainder = style;
    remainder.padding = null;
    remainder.background = null;
    remainder.border = null;
    if (remainder.layout == .flow) remainder.layout = null;
    if (!std.meta.eql(remainder, ContainerTypes.ContainerStyle{})) return error.UnsupportedTerminalGeometry;

    var result: terminalDisclosureGeometryBorder = .{};
    const border = style.border orelse return result;
    if (border == .none) return result;
    if (border != .edges) return error.UnsupportedTerminalGeometry;
    const edges = border.edges;
    if (edges.top != .none or edges.left != .none) return error.UnsupportedTerminalGeometry;
    if (edges.right != .none) {
        if (edges.right != .solid) return error.UnsupportedTerminalGeometry;
        result.right = .{ .width = try containerCells(edges.right.solid.width, false), .rgb = try containerRgb(edges.right.solid.color, dark) };
    }
    if (edges.bottom != .none) {
        if (edges.bottom != .dotted) return error.UnsupportedTerminalGeometry;
        result.bottom = .{ .width = try containerCells(edges.bottom.dotted.width, true), .rgb = try containerRgb(edges.bottom.dotted.color, dark) };
        result.bottom_glyph = '.';
    }
    return result;
}

// A flat normal-body button uses one or two rows and a one-cell focus mark.
fn terminalDisclosureGeometryButtonRows(policy: ContainerTypes.ContainerDisclosure) !usize {
    if (policy.placement != .float_right or policy.direction != .ltr or policy.focus != null) return error.UnsupportedTerminalGeometry;
    if (policy.foreground) |fg| if (fg.kind != .rgb) return error.UnsupportedTerminalGeometry;
    const button = policy.button orelse return error.UnsupportedTerminalGeometry;
    // Only this named normal-body profile has a terminal-cell projection.
    if (button.appearance != .none or button.font_size.unit != .px or button.font_size.value != 16 or
        button.font_weight != 400 or button.font_italic or !std.mem.eql(u8, button.font_family.name, "Liberation Sans"))
        return error.UnsupportedTerminalGeometry;
    inline for (.{ "top", "right", "bottom", "left" }) |side| {
        if (@field(button.padding, side).value != 0) return error.UnsupportedTerminalGeometry;
    }
    inline for (.{ "normal", "hover", "active", "hover_active" }) |name| {
        const surface = @field(button, name);
        if (surface.background.kind != .transparent or !std.meta.eql(surface.border, .all(.none))) return error.UnsupportedTerminalGeometry;
    }
    if (button.focus_visible) |focus| {
        const outline = focus.outline;
        if (outline.offset.value != 0 or try containerCells(outline.width, false) != 1) return error.UnsupportedTerminalGeometry;
    }
    const rows = try containerLineRows(button.line_height, 1);
    if (rows > 2) return error.UnsupportedTerminalGeometry;
    return rows;
}

// Caption and label use printable Latin. Body rows keep ordinary Unicode layout.
fn terminalDisclosureGeometryLtr(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| switch (cp) {
        0x20...0x7e, 0xc0...0x24f, 0x300...0x36f => {},
        else => return false,
    };
    return true;
}

fn terminalDisclosureGeometryCaption(block: model.Block) bool {
    if (block.kind != .paragraph or block.depth != 0 or block.text_align != null or block.style != null or
        block.flow != null or block.figure != null or block.table != null or block.feature != null or block.spans.len == 0 or hasRecursiveSpans(block.spans)) return false;
    for (block.spans) |span| {
        if (span.kind != .text and span.kind != .link and span.kind != .external_link) return false;
        if (span.direction.len != 0 and !std.mem.eql(u8, span.direction, "ltr")) return false;
        if (span.image != null or span.audio_control != null or
            PoemInfo.parse(span.classes).marked or !terminalDisclosureGeometryLtr(span.text) or !terminalDisclosureGeometryLtr(span.trail)) return false;
    }
    return true;
}

fn terminalDisclosureGeometryLabel(bytes: *std.Io.Writer.Allocating, policy: ContainerTypes.ContainerDisclosure, closed: bool, focused: bool, color: bool, background: ?[3]u8) !terminalDisclosureGeometryToggle {
    const label = if (closed) policy.expand_label else policy.collapse_label;
    const run = if (closed) policy.expand_run else policy.collapse_run;
    if (label.len > 1024 or !terminalDisclosureGeometryLtr(label) or terminal.cellWidth(label) == 0) return error.UnsupportedTerminalGeometry;
    const w = &bytes.writer;
    const base: terminal.TextStyle = .{ .foreground = if (policy.foreground) |fg| canonicalRgb(fg.value) else null };
    if (focused) {
        var marker = base;
        if (policy.button) |button| {
            if (try ContainerTypes.containerDisclosureButtonOutlineColor(button, true, true)) |ink| marker.foreground = canonicalRgb(ink.value);
        }
        if (color) try marker.write(w);
        try w.writeByte('*');
    }
    if (color) {
        try containerBackground(w, background, true);
        try base.write(w);
    }
    var label_start = bytes.written().len;
    if (run) |r| {
        try terminalText(w, label[0..r.start]);
        if (color) {
            const ink = ContainerTypes.containerDisclosureTextState(r.paint, false, false, focused);
            const paint: terminal.TextStyle = .{ .foreground = canonicalRgb(ink.foreground), .underline = ink.underline };
            try paint.write(w);
        }
        if (r.start == 0) label_start = bytes.written().len;
        try terminalText(w, label[r.start..r.end]);
        if (color) {
            try containerBackground(w, background, true);
            try base.write(w);
        }
        try terminalText(w, label[r.end..]);
    } else try terminalText(w, label);
    return .{ .bytes = bytes.written(), .cells = terminal.cellWidth(bytes.written()), .label_start = label_start };
}

fn terminalDisclosureGeometryText(p: *PoemProjection, captions: *VisibleMediaCaptions, box: ContainerTypes.Container, policy: ContainerTypes.ContainerDisclosure, color: bool, path: DisclosurePath) anyerror!void {
    const a = p.allocator;
    const columns = p.table_columns orelse return error.UnsupportedTerminalGeometry;
    if (path.len != 0 or columns < 2 or columns > p.remaining_container_cells or policy.content_index == 0 or
        !terminalDisclosureGeometryCaption(box.blocks[0])) return error.UnsupportedTerminalGeometry;
    if (p.float_flow) |flow| {
        if (flow.frame != p.frame or flow.columns != columns or
            try floatOverlapsDisclosure(flow, p.lines.items)) return error.UnsupportedTerminalGeometry;
    }
    const strut = try terminalDisclosureGeometryButtonRows(policy);
    const border = try terminalDisclosureGeometryEdges(box.style, p.dark_theme);
    const background = if (box.style.background) |paint| try containerRgb(paint, p.dark_theme) else null;
    const padding: ContainerInsets = if (box.style.padding) |e| .{ .top = try containerCells(e.top, true),
        .right = try containerCells(e.right, false), .bottom = try containerCells(e.bottom, true), .left = try containerCells(e.left, false) } else .{};
    const inner = columns -| (padding.left + padding.right + border.right.width);
    if (inner < 2) return error.UnsupportedTerminalGeometry;

    var work: usize = ContainerTypes.max_presentation_items;
    if (try disclosureBlocksContain(box.blocks, 0, &work)) return error.UnsupportedTerminalGeometry;
    const state = p.disclosures.?;
    const closed = state.closed(path, policy.initially_collapsed);
    var label: std.Io.Writer.Allocating = .init(a);
    defer label.deinit();
    var toggle = try terminalDisclosureGeometryLabel(&label, policy, closed, state.isFocused(path), color, background);

    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty;
    defer points.deinit(a);
    var flow: FloatProjection = .{ .allocator = a, .frame = &rendered, .columns = inner };
    defer flow.events.deinit(a);
    var budget = p.remaining_container_cells;
    var ordinal: usize = 0;
    const context: BlockDisplayContext = .{ .columns = inner, .container_child_flow = true, .content_depth = 1,
        .container_budget = &budget, .ordinal = &ordinal, .container_paint = .{ .background = background } };
    var local: PoemProjection = .{ .allocator = a, .frame = &rendered, .lines = &points, .float_flow = &flow,
        .table_columns = inner, .viewport_columns = p.viewport_columns orelse columns, .dark_theme = p.dark_theme };
    for (box.blocks, 0..) |_, index| {
        if (closed and index == policy.content_index) continue;
        try blocksTextInContext(&rendered.writer, box.blocks[index..][0..1], color, &local, context);
        if (index == 0) {
            const lane = inner -| (toggle.cells + 1);
            if (lane < 2 or points.items.len != 0 or flow.events.items.len != 0) return error.UnsupportedTerminalGeometry;
            const caption = try rendered.toOwnedSlice();
            defer a.free(caption);
            local.scanned = 0;
            local.line_start = 0;
            if (caption.len > 16 * 1024 or !std.mem.endsWith(u8, caption, "\n")) return error.UnsupportedTerminalGeometry;
            const line = caption[0 .. caption.len - 1];
            if (std.mem.indexOfScalar(u8, line, '\n') != null or terminal.cellWidth(line) == 0) return error.UnsupportedTerminalGeometry;
            const narrow = try terminal.wrapStyledProjected(a, line, lane, &.{});
            defer a.free(narrow);
            const beside = @min(strut, narrow.len);
            for (narrow[0..beside]) |row| {
                if (terminal.cellWidth(row.bytes) > lane) return error.UnsupportedTerminalGeometry;
                try rendered.writer.writeAll(row.bytes);
                try rendered.writer.writeByte('\n');
            }
            // After the button strut, the remaining original styled bytes get
            // the entire inner width. The normal wrapper carries SGR across rows.
            if (beside < narrow.len) {
                const rest = @intFromPtr(narrow[beside].bytes.ptr) - @intFromPtr(line.ptr);
                try rendered.writer.writeAll(caption[rest..]);
            } else try rendered.writer.splatByteAll('\n', strut - beside);
        }
    }
    for (flow.events.items) |event| if (event.kind == .float_grid) return error.UnsupportedTerminalGeometry;
    const layout = try floatLayoutAlloc(a, rendered.written(), inner, points.items, flow.events.items, color);
    defer layout.deinit(a);
    if (layout.unsupported != 0) return error.UnsupportedTerminalGeometry;

    // Commit the decorated frame offset only after layout and charging.
    try containerSurfaceText(&p.frame.writer, layout.rows, box.style, color, p, context, columns, inner, .{}, padding, border, background, &toggle);
    const offset = toggle.frame_offset orelse return error.InvalidPresentation;
    try state.observe(p.disclosure_allocator orelse return error.InvalidPresentation,
        .{ .path = path, .initially_collapsed = policy.initially_collapsed, .offset = offset });
    p.remaining_container_cells = budget;
    for (box.blocks, 0..) |_, index| {
        if (!closed or index != policy.content_index) try captions.observeBlocks(box.blocks[index..][0..1]);
    }
}

fn disclosureControl(p: *PoemProjection, policy: anytype, path: DisclosurePath) !bool {
    const state = p.disclosures.?;
    const closed = state.closed(path, policy.initially_collapsed);
    const offset = p.frame.written().len;
    try p.frame.writer.writeAll(if (state.isFocused(path)) "[disclosure*] " else "[disclosure] ");
    try terminalText(&p.frame.writer, if (closed) policy.expand_label else policy.collapse_label);
    try p.frame.writer.writeAll(if (closed) " (collapsed)\n" else " (expanded)\n");
    try p.frame.writer.writeAll("  n/p focus; Space toggle\n");
    try state.observe(p.disclosure_allocator orelse return error.InvalidPresentation,
        .{ .path = path, .initially_collapsed = policy.initially_collapsed, .offset = offset });
    return closed;
}
fn disclosureBlockText(p: *PoemProjection, captions: *VisibleMediaCaptions, block: model.Block, color: bool, path: DisclosurePath) anyerror!void {
    var work: usize = ContainerTypes.max_presentation_items;
    if (!try disclosureBlocksContain(&.{block}, 0, &work)) return captions.emitBlocks(&p.frame.writer, &.{block}, color, p);
    const w = &p.frame.writer;
    if (ContainerTypes.contentBox(block)) |box| {
        const valid = if (block.description_body != null) ContainerTypes.validDescriptionOwner(block) else ContainerTypes.validContainerContext(block);
        if (!valid or !ContainerTypes.validContainerHeader(box)) return error.InvalidPresentation;
        if (block.container != null) if (box.disclosure) |policy| {
            if (terminalDisclosureGeometryText(p, captions, box, policy, color, path)) |_| {
                return;
            } else |err| switch (err) {
                error.UnsupportedTerminalGeometry, error.UnsupportedTerminalTheme => {},
                else => return err,
            }
        };
        if (p.float_flow) |flow| try flow.stop();
        try terminalGeometryRefusal(w, p);
        const edge: DisclosureEdge = if (block.description_body != null) .description else .container;
        for (box.blocks, 0..) |child, i| {
            if (box.disclosure) |policy| if (i == policy.content_index) {
                if (try disclosureControl(p, policy, path)) continue;
            };
            try disclosureBlockText(p, captions, child, color, try path.child(edge, i, 0));
        }
        return;
    }
    if (p.float_flow) |flow| try flow.stop();
    try terminalGeometryRefusal(w, p);
    if (block.table == null and block.figure == null and block.flow == null) return error.InvalidPresentation;
    // Keep the ordinary block-kind marker, indentation, language annotation and
    // final separators. Only the body traversal differs for interactive leaves.
    try blocksTextInContext(w, &.{block}, color, p, .{ .columns = p.table_columns,
        .alignment_suppressed = true, .disclosure_body = .{ .captions = captions, .path = path } });
}
fn disclosureTableText(p: *PoemProjection, captions: *VisibleMediaCaptions, table: model.Table, color: bool, path: DisclosurePath) anyerror!void {
    if (!ContainerTypes.validTableCaptionDisclosure(table)) return error.InvalidPresentation;
    const w = &p.frame.writer;
    // A table containing controls uses labelled logical cells, not invented
    // interactive grid geometry. Tables with no controls use the old grid.
    if (table.caption_blocks) |caption| {
        try disclosureChildren(p, captions, caption, color, path, .table_caption);
    } else {
        try captions.emitSpans(w, table.caption, color, p);
        if (table.caption.len != 0) try w.writeByte('\n');
    }
    // The control follows the caption and owns the table path. Caption
    // children keep their own paths and remain reachable in both states.
    if (table.caption_disclosure) |policy| {
        if (try disclosureControl(p, policy, path)) return;
    }
    for (table.rows, 0..) |row, r| for (row.cells, 0..) |cell, c| {
        try w.print("row {d}, cell {d} (colspan {d}, rowspan {d})\n", .{ r + 1, c + 1, cell.colspan, cell.rowspan });
        const cell_path = try path.child(.table_cell, r, c);
        if (cell.blocks) |blocks| {
            try disclosureChildren(p, captions, blocks, color, cell_path, .cell_block);
        } else {
            try captions.emitSpans(w, cell.spans, color, p);
            try w.writeByte('\n');
            if (cell.nested_table) |nested| try disclosureTableText(p, captions, nested, color, try cell_path.child(.nested_table, 0, 0));
        }
    };
}
fn disclosureFigureText(p: *PoemProjection, captions: *VisibleMediaCaptions, figure: ContainerTypes.Figure, color: bool, path: DisclosurePath) anyerror!void {
    // Preserve the real image/action and authored caption blocks. The separate
    // fallback above explicitly declines graphical caption placement.
    if (figure.content == .video) try videoFigureLead(&p.frame.writer, figure)
    else try captions.emitSpans(&p.frame.writer, &.{figure.content.span()}, color, p);
    try p.frame.writer.writeByte('\n');
    if (figure.caption_blocks) |caption| try disclosureChildren(p, captions, caption, color, path, .figure_caption)
    else try captions.emitSpans(&p.frame.writer, figure.caption, color, p);
}
fn disclosureFlowText(p: *PoemProjection, captions: *VisibleMediaCaptions, parts: []const ContainerTypes.FlowPart, color: bool, path: DisclosurePath) anyerror!void {
    for (parts, 0..) |part, i| {
        if (!ContainerTypes.validFlowPart(part)) return error.InvalidPresentation;
        const part_path = try path.child(.flow, i, 0);
        switch (part.kind) {
            .@"inline" => try captions.emitSpans(&p.frame.writer, part.spans, color, p),
            .figure => try disclosureFigureText(p, captions, part.figure.?, color, part_path),
            .scope => {
                // Retain compiled bidi direction, not a fresh language guess.
                const scope = part.scope.?;
                const prefix: []const u8 = if (scope.mode == .isolate_override)
                    (if (scope.resolved_direction == .rtl) "\u{2067}\u{202e}" else "\u{2066}\u{202d}")
                else if (scope.resolved_direction == .rtl) "\u{2067}" else "\u{2066}";
                const suffix: []const u8 = if (scope.mode == .isolate_override) "\u{202c}\u{2069}" else "\u{2069}";
                var frame: std.Io.Writer.Allocating = .init(p.allocator); defer frame.deinit();
                var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(p.allocator);
                var local: PoemProjection = .{ .frame = &frame, .allocator = p.allocator, .lines = &lines,
                    .table_columns = p.table_columns, .disclosures = p.disclosures, .disclosure_allocator = p.disclosure_allocator };
                const first_control = p.disclosures.?.visible.items.len;
                try disclosureFlowText(&local, captions, scope.parts, color, try part_path.child(.scope, 0, 0));
                // Match the existing scopeText rule: each real LF is a UBA
                // paragraph. Rebase typed control offsets with the exact copy,
                // never search for label bytes (which may be duplicates).
                var source_offset: usize = 0;
                var control = first_control;
                var point: usize = 0;
                var first = true;
                var split = std.mem.splitScalar(u8, frame.written(), '\n');
                while (split.next()) |line| {
                    const current = p.frame.written();
                    const line_start = if (std.mem.lastIndexOfScalar(u8, current, '\n')) |at| at + 1 else 0;
                    const earlier = if (first) current[line_start..] else "";
                    // Control offsets name text bytes; poem offsets name the
                    // physical line start, including the writer's UBA controls.
                    const destination = current.len + prefix.len;
                    while (control < p.disclosures.?.visible.items.len and
                        p.disclosures.?.visible.items[control].offset <= source_offset + line.len) : (control += 1) {
                        p.disclosures.?.visible.items[control].offset = destination + p.disclosures.?.visible.items[control].offset - source_offset;
                    }
                    while (point < lines.items.len and lines.items[point].offset == source_offset) : (point += 1) {
                        var record = lines.items[point];
                        record.offset = line_start;
                        record.lead_bytes += earlier.len + prefix.len;
                        record.lead_cells += terminal.cellWidth(earlier);
                        record.continuation_left += terminal.cellWidth(earlier);
                        if (p.lines.items.len != 0 and p.lines.items[p.lines.items.len - 1].offset == record.offset) {
                            const previous = &p.lines.items[p.lines.items.len - 1];
                            if (previous.left != record.left or previous.right != record.right) {
                                previous.left = 0; previous.right = 0; previous.continuation_left = record.lead_cells;
                            }
                        } else try p.lines.append(p.allocator, record);
                    }
                    try p.frame.writer.writeAll(prefix);
                    try p.frame.writer.writeAll(line);
                    try p.frame.writer.writeAll(suffix);
                    source_offset += line.len;
                    if (source_offset < frame.written().len) { try p.frame.writer.writeByte('\n'); source_offset += 1; }
                    first = false;
                }
                if (point != lines.items.len or control != p.disclosures.?.visible.items.len) return error.InvalidPresentation;
            },
        }
    }
}


const DisclosureInteractionTest = struct {
    const caption = [_]model.Block{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "caption-link", .target = "caption-target" }} }};
    const words = [_]model.Block{.{ .kind = .paragraph, .spans = &.{
        .{ .kind = .link, .text = "croato", .target = "croato" },
        .{ .text = ": " }, .{ .kind = .link, .text = "obitelj", .target = "obitelj" },
    } }};
    const children = [_]model.Block{ caption[0], .{ .kind = .container, .container = .{ .blocks = &words } },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "outside-tail" }} } };
    const owner: model.Block = .{ .kind = .container, .container = .{ .blocks = &children, .disclosure = .{
        .content_index = 1, .initially_collapsed = true, .expand_label = "[Mostra]", .collapse_label = "[Nascondi]",
    } } };
    fn render(a: std.mem.Allocator, state: *DisclosureState, blocks: []const model.Block, width: usize) ![]u8 {
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var p: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = width, .disclosures = state, .disclosure_allocator = a };
        var observer_arena = std.heap.ArenaAllocator.init(a); defer observer_arena.deinit();
        var captions = try VisibleMediaCaptions.init(observer_arena.allocator(), &.{}, false);
        state.begin();
        for (blocks, 0..) |block, i| try disclosureBlockText(&p, &captions, block, false, .{ .section = 9, .block = i + 1 });
        state.end();
        return a.dupe(u8, frame.written());
    }
};

const terminalDisclosureGeometryFixture = struct {
    const T = ContainerTypes;
    const a = std.testing.allocator;
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;
    const strings = std.testing.expectEqualStrings;
    const count = std.mem.count;
    const same = DisclosurePath.equal;
    const zero: T.StyleLength = .{ .unit = .px, .value = 0 };
    const one: T.StyleLength = .{ .unit = .px, .value = 1 };
    const vertical: T.StyleLength = .{ .unit = .em, .value = 0.2 };
    const horizontal: T.StyleLength = .{ .unit = .em, .value = 0.6 };
    const face: T.ContainerDisclosureButtonState = .{ .background = .{ .kind = .transparent }, .border = .all(.none) };
    const black: T.FigureColor = .{ .kind = .rgb, .value = "#000000" };
    const blue: T.FigureColor = .{ .kind = .rgb, .value = "#3366cc" };
    const paint: T.ContainerDisclosureTextPaint = .{
        .normal = .{ .foreground = "#3366cc", .underline = false },
        .hover = .{ .foreground = "#3056a9", .underline = true },
        .active = .{ .foreground = "#233566", .underline = true },
        .hover_active = .{ .foreground = "#233566", .underline = true },
    };
    const policy: T.ContainerDisclosure = .{
        .content_index = 1, .initially_collapsed = true, .direction = .ltr, .placement = .float_right,
        .expand_label = "[Mostra]", .collapse_label = "[Nascondi]", .foreground = black,
        .expand_run = .{ .start = 1, .end = 7, .paint = paint, .pointer_on_run = true },
        .collapse_run = .{ .start = 1, .end = 9, .paint = paint, .pointer_on_run = true },
        .button = .{ .appearance = .none, .font_family = .{ .name = "Liberation Sans" },
            .font_size = .{ .unit = .px, .value = 16 }, .font_weight = 400, .font_italic = false,
            .line_height = .{ .length = .{ .unit = .px, .value = 26 } },
            .padding = .all(zero),
            .normal = face, .hover = face, .active = face, .hover_active = face,
            .focus_visible = .{ .mode = .ua_auto, .outline = .{ .width = one, .color = blue, .radius = zero, .offset = zero } },
            .outline_colors = .{ .unfocused = black, .focused = blue } },
    };
    const style: T.ContainerStyle = .{ .padding = .{ .top = vertical, .right = horizontal, .bottom = vertical, .left = horizontal },
        .background = .{ .rgb = "#ededed" }, .border = .{ .edges = .{ .top = .none, .left = .none,
            .right = .{ .solid = .{ .width = one, .color = .{ .rgb = "#bebebe" } } },
            .bottom = .{ .dotted = .{ .width = one, .color = .{ .rgb = "#000000" } } } } } };
    const caption: model.Block = .{ .kind = .paragraph, .spans = &.{
        .{ .text = "abitante dell'", .foreground = "#000000" }, .{ .kind = .link, .text = "Inghilterra", .foreground = "#000000", .target = "Inghilterra" },
    } };
    const content: model.Block = .{ .kind = .container, .container = .{ .style = .{ .border = .none }, .blocks = &.{
        .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "child word with translations extending over more than one narrow row", .target = "slovacco" }} },
    } } };
    const citation: model.Block = .{ .kind = .paragraph, .spans = &.{.{
        .kind = .external_link, .text = "external source", .target = "https://example.invalid/work", .target_fragment = "edition",
    }} };
    const owner: model.Block = .{ .kind = .container, .container = .{ .style = style, .disclosure = policy, .blocks = &.{ caption, content } } };

    const Frame = struct {
        bytes: std.Io.Writer.Allocating,
        points: std.ArrayList(terminal.PoemLine) = .empty,
        flow: FloatProjection,
        p: PoemProjection,
        media: VisibleMediaCaptions,

        fn create(scratch: std.mem.Allocator, controls: *DisclosureState, width: usize) !*@This() {
            const self = try scratch.create(@This());
            self.* = .{ .bytes = .init(scratch), .flow = undefined, .p = undefined,
                .media = try VisibleMediaCaptions.init(scratch, &.{}, false) };
            self.flow = .{ .allocator = scratch, .frame = &self.bytes, .columns = width };
            self.p = .{ .allocator = scratch, .frame = &self.bytes, .lines = &self.points, .float_flow = &self.flow,
                .table_columns = width, .disclosures = controls, .disclosure_allocator = a };
            controls.begin();
            return self;
        }
        fn block(self: *@This(), value: model.Block, color: bool, path: DisclosurePath) !void {
            try disclosureBlockText(&self.p, &self.media, value, color, path);
        }
    };
    fn expectAt(text: []const u8, word: []const u8, fg: ?[3]u8, bg: [3]u8) !void {
        const ink = terminal.styleAfter(.{}, text[0..std.mem.indexOf(u8, text, word).?]);
        try equal(fg, ink.foreground);
        try equal(@as(?[3]u8, bg), ink.background);
    }
};

test "terminalDisclosureGeometry missing button keeps legacy path caption action and one toggle" {
    const F = terminalDisclosureGeometryFixture;
    terminal.initLocale();
    try F.equal(@as(usize, 2), try terminalDisclosureGeometryButtonRows(F.policy));
    var owner = F.owner;
    owner.container.?.disclosure.?.button = null;
    owner.container.?.disclosure.?.expand_run = null;
    owner.container.?.disclosure.?.collapse_run = null;
    try F.expect(F.T.validContainerHeader(owner.container.?));
    try std.testing.expectError(error.UnsupportedTerminalGeometry,
        terminalDisclosureGeometryButtonRows(owner.container.?.disclosure.?));
    const entry: model.Entry = .{ .title = "legacy", .kind = .citations,
        .sections = &.{.{ .level = 2, .title = "Translations", .blocks = &.{owner} }} };
    const path: DisclosurePath = .{ .section = 0, .block = 0 };
    const caption = try path.child(.container, 0, 0);
    const body = try (try path.child(.container, 1, 0)).child(.container, 0, 0);
    var controls: DisclosureState = .{};
    defer controls.deinit(F.a);
    var links: BodyLinkState = .{};
    defer links.deinit();
    for ([_]bool{ true, false, true }, 0..) |closed, step| {
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &controls, 80);
        frame.p.body_links = &links;
        links.begin(F.a);
        _ = try entryTextFoldedProjected(&frame.bytes, entry, false, .{ .details = true }, &.{}, 0, &frame.p);
        controls.end();
        links.end();
        const text = frame.bytes.written();
        try F.equal(1, F.count(u8, text, terminal_geometry_notice));
        try F.equal(1, controls.visible.items.len);
        try F.expect(F.same(path, controls.visible.items[0].path));
        try F.expect(std.mem.startsWith(u8, text[controls.visible.items[0].offset..],
            if (step == 0) "[disclosure] " else "[disclosure*] "));
        try F.equal(1, F.count(u8, text, if (closed) "[Mostra]" else "[Nascondi]"));
        try F.equal(1, F.count(u8, text, "Inghilterra"));
        try F.equal(@as(usize, if (closed) 0 else 1), F.count(u8, text, "child word"));
        try F.equal(@as(usize, if (closed) 1 else 2), links.items.items.len);
        _ = links.clearFocus();
        try F.expect(links.move(true));
        const action = links.current().?;
        try F.expect(action.action == .internal and F.same(caption, action.id.path));
        try F.equal(1, action.id.span);
        try F.strings("Inghilterra", action.target);
        if (!closed) {
            try F.expect(F.same(body, links.items.items[1].id.path));
            try F.strings("slovacco", links.items.items[1].target);
        }
        if (step == 0) try F.expect(controls.move(true));
        if (step < 2) try F.expect(try controls.toggle(F.a));
    }
}

test "terminalDisclosureGeometry closed open reclosed keep original child paths and external bindings" {
    const F = terminalDisclosureGeometryFixture;
    terminal.initLocale();
    var box = F.owner;
    box.container.?.blocks = &.{ F.caption, F.content, F.citation };
    const entry: model.Entry = .{ .title = "source", .kind = .citations, .sections = &.{
        .{ .level = 2, .title = "Translations", .blocks = &.{ F.citation, box, F.citation } },
    } };
    const path: DisclosurePath = .{ .section = 0, .block = 1 };
    const caption = try path.child(.container, 0, 0);
    const body = try (try path.child(.container, 1, 0)).child(.container, 0, 0);
    const tail = try path.child(.container, 2, 0);
    var controls: DisclosureState = .{};
    defer controls.deinit(F.a);
    var links: BodyLinkState = .{};
    defer links.deinit();
    for ([_]bool{ true, false, true }, 0..) |closed, step| {
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &controls, 36);
        frame.p.body_links = &links;
        links.begin(F.a);
        _ = try entryTextFoldedProjected(&frame.bytes, entry, false, .{ .details = true }, &.{}, 0, &frame.p);
        controls.end();
        links.end();
        const text = frame.bytes.written();
        try F.expect(std.mem.indexOf(u8, text, terminal_geometry_notice) == null);
        try F.equal(@as(usize, if (closed) 0 else 1), F.count(u8, text, "child word"));
        try F.equal(3, F.count(u8, text, "external source"));
        try F.equal(1, controls.visible.items.len);
        const control = controls.visible.items[0];
        try F.expect(F.same(path, control.path));
        const label = if (closed) "[Mostra]" else "[Nascondi]";
        const start = std.mem.indexOf(u8, text, "  abitante ").?;
        try F.equal(start + 36 - 3 - label.len, control.offset);
        if (step != 0) try F.equal(@as(u8, '*'), text[control.offset - 1]);
        try F.strings(label, text[control.offset..][0..label.len]);
        try F.expect(std.mem.startsWith(u8, text[control.offset + label.len ..], "  |\n  dell'Inghilterra"));
        try F.equal(1, F.count(u8, text, label));

        const items = links.items.items;
        try F.equal(@as(usize, if (closed) 4 else 5), items.len);
        try F.expect(F.same(caption, items[1].id.path));
        try F.equal(1, items[1].id.span);
        try F.strings("Inghilterra", items[1].target);
        if (!closed) {
            try F.expect(F.same(body, items[2].id.path));
            try F.strings("slovacco", items[2].target);
            try F.expect(std.mem.indexOfPos(u8, text, control.offset, "child word") != null);
        }
        try F.expect(F.same(tail, items[items.len - 2].id.path));
        try F.expect(F.same(.{ .section = 0, .block = 0 }, items[0].id.path));
        try F.expect(F.same(.{ .section = 0, .block = 2 }, items[items.len - 1].id.path));
        for ([_]usize{ 0, items.len - 2, items.len - 1 }) |index| {
            try F.expect(items[index].action == .external);
            try F.strings("https://example.invalid/work", items[index].target);
            try F.strings("edition", items[index].fragment.?);
        }
        if (step == 0) {
            try F.expect(controls.move(true));
            try F.expect(links.move(false));
        }
        if (step != 0) try F.expect(F.same(items[items.len - 1].id.path, links.current().?.id.path));
        if (step < 2) try F.expect(try controls.toggle(F.a));
    }
}

test "TUI disclosure01 duplicate labels and aliased bodies retain full typed identity" {
    const a = std.testing.allocator;
    var state: DisclosureState = .{}; defer state.deinit(a);
    // The two owners deliberately share the exact same blocks pointer/labels.
    const both = [_]model.Block{ DisclosureInteractionTest.owner, DisclosureInteractionTest.owner };
    const initial = try DisclosureInteractionTest.render(a, &state, &both, 100); defer a.free(initial);
    try std.testing.expectEqual(@as(usize, 2), state.visible.items.len);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, initial, "[Mostra]"));
    try std.testing.expect(std.mem.indexOf(u8, initial, "obitelj") == null);
    try std.testing.expect(state.move(true)); try std.testing.expect(state.move(true));
    try std.testing.expect(try state.toggle(a));
    const changed = try DisclosureInteractionTest.render(a, &state, &both, 40); defer a.free(changed);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, changed, "obitelj"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, changed, "[Mostra]"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, changed, "[disclosure*] [Nascondi]"));
    try std.testing.expect(!DisclosurePath.equal(.{ .section = 8, .block = 2 }, state.focused.?));
    try std.testing.expect(DisclosurePath.equal(.{ .section = 9, .block = 2 }, state.focused.?));
    try std.testing.expect(ContainerTypes.validContainerHeader(both[1].container.?));
    try std.testing.expectEqual(@as(u32, 1), both[1].container.?.disclosure.?.content_index);
    try std.testing.expect(both[1].container.?.disclosure.?.initially_collapsed);
}

test "terminalDisclosureGeometry local caption label strut padding and asymmetric painted edges" {
    const F = terminalDisclosureGeometryFixture;
    terminal.initLocale();
    var controls: DisclosureState = .{};
    defer controls.deinit(F.a);
    const width = 42;
    const text = try DisclosureInteractionTest.render(F.a, &controls, &.{F.owner}, width);
    defer F.a.free(text);
    var rows = std.mem.tokenizeScalar(u8, text, '\n');
    const top = rows.next().?;
    try F.expect(top.len == width and top[width - 1] == '|' and std.mem.allEqual(u8, top[0 .. width - 1], ' '));
    const title = rows.next().?;
    try F.expect(std.mem.startsWith(u8, title, "  abitante dell'Inghilterra"));
    try F.expect(std.mem.endsWith(u8, title, " [Mostra]  |"));
    try F.equal(width, terminal.cellWidth(title));
    try F.strings(top, rows.next().?); // second row of button strut
    try F.strings(top, rows.next().?); // bottom padding
    const rule = rows.next().?;
    try F.expect(rule.len == width and std.mem.allEqual(u8, rule, '.'));
    try F.expect(rows.next() == null);

    try F.expect(controls.move(true));
    var arena = std.heap.ArenaAllocator.init(F.a);
    defer arena.deinit();
    const frame = try F.Frame.create(arena.allocator(), &controls, 23);
    try frame.block(F.owner, true, .{ .section = 9, .block = 1 });
    const bg = [3]u8{ 237, 237, 237 };
    const styled = frame.bytes.written();
    const blue = [3]u8{ 51, 102, 204 };
    const black = [3]u8{ 0, 0, 0 };
    // An eight-cell caption lane splits the black link across rows two and three.
    try F.expectAt(styled, "Ing", black, bg);
    const tail = std.mem.indexOf(u8, styled, "hilterra").?;
    try F.equal(3, F.count(u8, styled[0..tail], "\n"));
    try F.expectAt(styled, "hilterra", black, bg);
    try F.expectAt(styled, "*", blue, bg);
    try F.expectAt(styled, "Mostra", blue, bg);
    try F.expectAt(styled, "|", .{ 190, 190, 190 }, bg);
    try F.expectAt(styled, "...", black, bg);
    const offset = controls.focusedOffset().?;
    try F.equal(@as(u8, '['), frame.bytes.written()[offset]);
    const bracket = terminal.styleAfter(.{}, styled[0..offset]);
    try F.equal(@as(?[3]u8, black), bracket.foreground);
    try F.equal(@as(?[3]u8, bg), bracket.background);
}

test "terminalDisclosureFloatExclusion uses the current row and preserves source origins" {
    const F = terminalDisclosureGeometryFixture;
    terminal.initLocale();
    const zero: F.T.StyleLength = .{ .unit = .px, .value = 0 };
    const half_em: F.T.StyleLength = .{ .unit = .em, .value = 0.5 };
    const margins: F.T.StyleEdges = .{ .top = zero, .right = zero, .bottom = half_em, .left = half_em };
    const table: model.Table = .{ .rows = &.{
        .{ .cells = &.{.{ .spans = &.{.{ .text = "float-one" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "float-two" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "float-three" }} }} },
    } };
    const cases = [_]enum { serial, left, right, exhausted, clear_left, clear_right, capture, nested }{
        .serial, .left, .right, .exhausted, .clear_left, .clear_right, .capture, .nested,
    };
    for ([_]usize{ 100, 40 }) |width| for (cases) |case| {
        var state: DisclosureState = .{};
        defer state.deinit(F.a);
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &state, width);
        var floated = table;
        floated.style = .{ .float_side = if (case == .left) .left else .right,
            .margins = if (case == .serial) margins else null };
        if (case != .capture and case != .nested) {
            try frame.block(.{ .kind = .paragraph, .table = floated }, true, .{ .section = 2, .block = 0 });
            try F.expect(frame.flow.started);
            try F.equal(1, frame.flow.events.items.len);
            try F.expect(frame.flow.events.items[0].kind == .float_grid);
            try F.equal(case != .serial, frame.flow.events.items[0].supported);
        }
        if (case == .left or case == .right) {
            try frame.block(F.citation, true, .{ .section = 2, .block = 1 });
        }
        if (case == .exhausted) {
            // Plenty of real prose rows; this does not clear or end projection.
            for (0..12) |i| try frame.block(F.citation, true, .{ .section = 2, .block = i + 1 });
        }
        if (case == .clear_left or case == .clear_right) {
            const at = frame.bytes.written().len;
            try frame.flow.events.append(frame.flow.allocator, .{
                .kind = .boundary, .start = at, .end = at,
                .clear_side = if (case == .clear_left) .left else .right,
            });
        }
        const path: DisclosurePath = .{ .section = 2, .block = 14 };
        const box_start = frame.bytes.written().len;
        if (case == .capture or case == .nested) {
            frame.flow.capturing = case == .capture;
            const probe_path = if (case == .nested) try path.child(.container, 0, 0) else path;
            try std.testing.expectError(error.UnsupportedTerminalGeometry,
                terminalDisclosureGeometryText(&frame.p, &frame.media, F.owner.container.?, F.policy, true, probe_path));
            try F.equal(box_start, frame.bytes.written().len);
            try F.equal(0, state.visible.items.len);
            continue;
        }
        const overlaps = case == .left or case == .right or case == .clear_left;
        state.focused = path;
        try frame.block(F.owner, true, path);
        state.end();
        const offset = state.focusedOffset().?;
        try F.equal(@as(u8, '['), frame.bytes.written()[offset]);
        try F.equal(@as(usize, @intFromBool(overlaps)), F.count(u8, frame.bytes.written(), terminal_geometry_notice));
        try F.equal(1, state.visible.items.len);
        try F.expect(F.same(path, state.visible.items[0].path));
        if (overlaps) continue;

        const last = frame.flow.events.items[frame.flow.events.items.len - 1];
        try F.expect(last.kind == .grid and last.start == box_start and last.side == null);
        try F.expect(frame.flow.enabled);
        floated.style.?.margins = null;
        try frame.block(.{ .kind = .paragraph, .table = floated }, true, .{ .section = 2, .block = 15 });
        const later = frame.flow.events.items[frame.flow.events.items.len - 1];
        try F.expect(later.kind == .float_grid and later.supported and later.start >= last.end);

        const layout = try floatLayoutAlloc(F.a, frame.bytes.written(), width, frame.points.items, frame.flow.events.items, true);
        defer layout.deinit(F.a);
        try F.equal(@as(usize, @intFromBool(case == .serial)), layout.unsupported);
        const row = layout.rows[layout.rowForOffset(offset)];
        try F.equal(width, terminal.cellWidth(row.bytes));
        try F.expect(std.mem.indexOf(u8, row.bytes, "Mostra") != null);
        try F.expect(std.mem.indexOf(u8, row.bytes, "*") != null);
        try F.expect(std.mem.indexOf(u8, row.bytes, "float-one") == null);
        try F.expect(layout.rowForOffset(later.start) > layout.rowForOffset(offset));
        try F.expect(try state.toggle(F.a));
    };

    // Two exact rows exercise the last-row boundary and a subsequent live
    // float, including a grid emitted after parent capture was disabled.
    for ([_]usize{ 100, 40 }) |width| for (0..3) |variant| {
        var state: DisclosureState = .{};
        defer state.deinit(F.a);
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &state, width);
        const first = "\x1b[1mfloat A\x1b[0m\nfloat B\n";
        try frame.bytes.writer.writeAll(first ++ "ordinary \u{00e9}\n");
        try frame.flow.events.append(frame.flow.allocator, .{
            .kind = .float_grid, .side = .right, .start = 0, .end = first.len,
        });
        frame.flow.started = true;
        if (variant != 0) try frame.bytes.writer.writeAll("last row\n");
        if (variant == 2) {
            const at = frame.bytes.written().len;
            const second = "second float\n";
            try frame.bytes.writer.writeAll(second);
            try frame.flow.events.append(frame.flow.allocator, .{
                .kind = .float_grid, .side = .left, .start = at, .end = at + second.len,
            });
            frame.flow.enabled = false;
        }
        const path: DisclosurePath = .{ .section = 3, .block = 4 };
        state.focused = path;
        try frame.block(F.owner, true, path);
        state.end();
        try F.equal(1, state.visible.items.len);
        try F.equal(@as(usize, @intFromBool(variant != 1)), F.count(u8, frame.bytes.written(), terminal_geometry_notice));
        try F.expect(F.same(path, state.visible.items[0].path));
    };

    var state: DisclosureState = .{};
    defer state.deinit(F.a);
    var links: BodyLinkState = .{};
    defer links.deinit();
    var styled_table = table;
    styled_table.style = .{ .float_side = .right, .margins = margins };
    const previous: model.Block = .{ .kind = .paragraph, .table = styled_table };
    const entry: model.Entry = .{ .title = "floats", .kind = .citations, .sections = &.{
        .{ .level = 2, .title = "Translations", .blocks = &.{ previous, F.owner } },
    } };
    const path: DisclosurePath = .{ .section = 0, .block = 1 };
    const caption = try path.child(.container, 0, 0);
    const body = try (try path.child(.container, 1, 0)).child(.container, 0, 0);
    for ([_]usize{ 100, 40, 100 }, 0..) |width, step| {
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &state, width);
        state.focused = path;
        frame.p.body_links = &links;
        links.begin(F.a);
        _ = try entryTextFoldedProjected(&frame.bytes, entry, true, .{ .details = true }, &.{}, 0, &frame.p);
        state.end();
        links.end();
        const offset = state.focusedOffset().?;
        try F.expect(F.same(path, state.visible.items[0].path));
        try F.equal(@as(u8, '['), frame.bytes.written()[offset]);
        const layout = try floatLayoutAlloc(F.a, frame.bytes.written(), width, frame.points.items, frame.flow.events.items, true);
        defer layout.deinit(F.a);
        const row = layout.rows[layout.rowForOffset(offset)];
        const open = step == 1;
        try F.equal(1, layout.unsupported);
        try F.equal(width, terminal.cellWidth(row.bytes));
        try F.equal(1, F.count(u8, row.bytes, if (open) "Nascondi" else "Mostra"));
        try F.equal(@as(usize, @intFromBool(open)), F.count(u8, layout.text, "child word"));
        const items = links.items.items;
        try F.equal(@as(usize, if (open) 2 else 1), items.len);
        try F.expect(F.same(caption, items[0].id.path));
        try F.strings("Inghilterra", items[0].target);
        if (open) {
            try F.expect(F.same(body, items[1].id.path));
            try F.strings("slovacco", items[1].target);
        }
        if (step < 2) try F.expect(try state.toggle(F.a));
    }
}

test "terminalDisclosureGeometry resize maps focused bytes to painted rows after wrapped siblings" {
    const F = terminalDisclosureGeometryFixture;
    terminal.initLocale();
    var state: DisclosureState = .{};
    defer state.deinit(F.a);
    const path: DisclosurePath = .{ .section = 2, .block = 4 };
    var first = F.owner;
    first.container.?.disclosure.?.initially_collapsed = false;
    var offsets: [3]usize = undefined;
    for ([_]usize{ 100, 40, 100 }, 0..) |width, step| {
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &state, width);
        state.focused = path;
        try frame.bytes.writer.writeAll("prefix é\n");
        try frame.block(first, true, .{ .section = 2, .block = 3 });
        try frame.block(F.owner, true, path);
        state.end();
        try F.equal(2, state.visible.items.len);
        try F.expect(F.same(path, state.visible.items[1].path));
        const offset = state.focusedOffset().?;
        offsets[step] = offset;
        try F.equal(@as(u8, '['), frame.bytes.written()[offset]);
        try F.equal(2, frame.flow.events.items.len);
        for (frame.flow.events.items) |event| try F.expect(event.kind == .grid and event.side == null);
        const layout = try floatLayoutAlloc(F.a, frame.bytes.written(), width, frame.points.items, frame.flow.events.items, true);
        defer layout.deinit(F.a);
        try F.equal(0, layout.unsupported);
        const row = layout.rows[flowRowForOffset(layout.origins, offset)];
        try F.equal(width, terminal.cellWidth(row.bytes));
        try F.expect(std.mem.indexOf(u8, row.bytes, "Inghilterra") != null);
        try F.expect(std.mem.indexOf(u8, row.bytes, "Mostra") != null);
        try F.expect(std.mem.indexOf(u8, row.bytes, "*") != null);
    }
    try F.expect(offsets[0] != offsets[1]);
    try F.equal(offsets[0], offsets[2]);
}

test "terminalDisclosureGeometry RTL overlap nested chrome and budget refusals keep one live control" {
    const F = terminalDisclosureGeometryFixture;
    terminal.initLocale();
    for (0..13) |case| {
        var owner = F.owner;
        var width: usize = 80;
        var budget: usize = 4 * 1024 * 1024;
        const nested: model.Block = .{ .kind = .container, .container = .{ .blocks = &.{F.owner} } };
        const unsupported: model.Block = .{ .kind = .container, .container = .{ .blocks = &.{F.citation},
            .style = .{ .height = .{ .unit = .px, .value = 48 } } } };
        switch (case) {
            0 => owner.container.?.disclosure.?.direction = .rtl,
            1 => width = 15, // one caption cell remains
            2 => owner.container.?.blocks = &.{ F.caption, nested },
            3 => owner.container.?.style.border.?.edges.right = .hidden,
            4 => owner.container.?.disclosure.?.button.?.hover.background = F.blue,
            5 => budget = width * 2,
            6 => {
                owner.container.?.blocks = &.{ F.caption, unsupported };
                owner.container.?.disclosure.?.initially_collapsed = false;
            },
            7 => owner.container.?.disclosure.?.button.?.appearance = .native_button,
            8 => owner.container.?.disclosure.?.button.?.font_size.unit = .em,
            9 => owner.container.?.disclosure.?.button.?.font_weight = 700,
            10 => owner.container.?.disclosure.?.button.?.font_italic = true,
            11 => owner.container.?.disclosure.?.button.?.font_family.name = "Liberation Serif",
            12 => owner.container.?.disclosure.?.button.?.font_size.value = 32,
            else => unreachable,
        }
        var state: DisclosureState = .{};
        defer state.deinit(F.a);
        var arena = std.heap.ArenaAllocator.init(F.a);
        defer arena.deinit();
        const frame = try F.Frame.create(arena.allocator(), &state, width);
        frame.p.remaining_container_cells = budget;
        const path: DisclosurePath = .{ .section = 4, .block = 2 };
        try frame.bytes.writer.writeAll("prefix\n");
        if (case >= 8) try std.testing.expectError(error.UnsupportedTerminalGeometry,
            terminalDisclosureGeometryButtonRows(owner.container.?.disclosure.?));
        if (case >= 8 and case <= 10) {
            // Stored/header validation independently rejects malformed metrics.
            try std.testing.expectError(error.InvalidPresentation, frame.block(owner, false, path));
            try F.equal(0, state.visible.items.len);
            try F.strings("prefix\n", frame.bytes.written());
            continue;
        }
        try frame.block(owner, false, path);
        const bytes = frame.bytes.written();
        try F.expect(std.mem.startsWith(u8, bytes, "prefix\n" ++ terminal_geometry_notice));
        try F.equal(1, state.visible.items.len);
        try F.expect(F.same(path, state.visible.items[0].path));
        try F.expect(std.mem.startsWith(u8, bytes[state.visible.items[0].offset..], "[disclosure] "));
        try F.equal(1, F.count(u8, bytes, if (case == 6) "[Nascondi]" else "[Mostra]"));
        try F.expect(std.mem.indexOf(u8, bytes, "child word") == null);
        try F.equal(@as(usize, if (case == 6) 1 else 0), F.count(u8, bytes, "external source"));
        if (case == 5) try F.equal(budget, frame.p.remaining_container_cells);
    }
}

test "TUI disclosure01 nested parent hides only bound child and preserves caption link" {
    const a = std.testing.allocator;
    var state: DisclosureState = .{}; defer state.deinit(a);
    const inner = [_]model.Block{DisclosureInteractionTest.owner};
    const children = [_]model.Block{ DisclosureInteractionTest.caption[0], .{ .kind = .container, .container = .{ .blocks = &inner } }, DisclosureInteractionTest.children[2] };
    var parent = DisclosureInteractionTest.owner; parent.container.?.blocks = &children;
    const closed = try DisclosureInteractionTest.render(a, &state, &.{parent}, 100); defer a.free(closed);
    try std.testing.expectEqual(@as(usize, 1), state.visible.items.len);
    try std.testing.expect(std.mem.indexOf(u8, closed, "caption-link") != null);
    try std.testing.expect(std.mem.indexOf(u8, closed, "outside-tail") != null);
    try std.testing.expect(state.move(true)); try std.testing.expect(try state.toggle(a));
    const parent_open = try DisclosureInteractionTest.render(a, &state, &.{parent}, 100); defer a.free(parent_open);
    try std.testing.expectEqual(@as(usize, 2), state.visible.items.len);
    try std.testing.expect(std.mem.indexOf(u8, parent_open, "obitelj") == null);
    const nested = try (try (DisclosurePath{ .section = 9, .block = 1 }).child(.container, 1, 0)).child(.container, 0, 0);
    try std.testing.expect(DisclosurePath.equal(nested, state.visible.items[1].path));
    try std.testing.expect(state.move(true)); try std.testing.expect(try state.toggle(a));
    const both_open = try DisclosureInteractionTest.render(a, &state, &.{parent}, 40); defer a.free(both_open);
    try std.testing.expect(std.mem.indexOf(u8, both_open, "obitelj") != null);
    try std.testing.expect(state.move(false)); try std.testing.expect(try state.toggle(a));
    const reclosed = try DisclosureInteractionTest.render(a, &state, &.{parent}, 100); defer a.free(reclosed);
    try std.testing.expectEqual(@as(usize, 1), state.visible.items.len);
    try std.testing.expect(std.mem.indexOf(u8, reclosed, "obitelj") == null);
    try std.testing.expectEqualStrings("caption-target", parent.container.?.blocks[0].spans[0].target);
    try std.testing.expect(ContainerTypes.validContainerContext(parent));
    try std.testing.expect(ContainerTypes.validContainerHeader(parent.container.?));
}

test "TUI disclosure01 table cell path and initial expanded policy are independent" {
    const a = std.testing.allocator;
    var state: DisclosureState = .{}; defer state.deinit(a);
    var opened = DisclosureInteractionTest.owner; opened.container.?.disclosure.?.initially_collapsed = false;
    const table: model.Block = .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{
        .{ .blocks = &.{DisclosureInteractionTest.owner} }, .{ .blocks = &.{opened} },
    } }} } };
    const text = try DisclosureInteractionTest.render(a, &state, &.{table}, 40); defer a.free(text);
    try std.testing.expectEqual(@as(usize, 2), state.visible.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "obitelj"));
    try std.testing.expect(!DisclosurePath.equal(state.visible.items[0].path, state.visible.items[1].path));
    try std.testing.expectEqual(@as(usize, 1), state.visible.items[1].path.steps[0].second);
    try std.testing.expectEqual(DisclosureEdge.table_cell, state.visible.items[1].path.steps[0].kind);
}

test "TUI disclosure01 focused control offsets survive 100 40 100 without changing source links" {
    const a = std.testing.allocator;
    var state: DisclosureState = .{}; defer state.deinit(a);
    const blocks = [_]model.Block{DisclosureInteractionTest.owner};
    const first = try DisclosureInteractionTest.render(a, &state, &blocks, 100); defer a.free(first);
    try std.testing.expect(state.move(true)); try std.testing.expect(try state.toggle(a));
    const path = state.focused.?;
    for ([_]usize{100, 40, 100}) |width| {
        const text = try DisclosureInteractionTest.render(a, &state, &blocks, width); defer a.free(text);
        try std.testing.expect(DisclosurePath.equal(path, state.focused.?));
        const offset = state.focusedOffset().?;
        try std.testing.expect(std.mem.startsWith(u8, text[offset..], "[disclosure*] [Nascondi]"));
        const rows = try terminal.wrapPaneProse(a, text, width, &.{}); defer a.free(rows);
        var found = false;
        for (rows) |row| if (@intFromPtr(row.bytes.ptr) - @intFromPtr(text.ptr) == offset) { found = true; };
        try std.testing.expect(found);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "obitelj"));
    }
    try std.testing.expectEqualStrings("croato", blocks[0].container.?.blocks[1].container.?.blocks[0].spans[0].target);
    try std.testing.expectEqualStrings("obitelj", blocks[0].container.?.blocks[1].container.?.blocks[0].spans[2].target);
    // Null interactive state remains the established complete-text projection.
    var legacy: std.Io.Writer.Allocating = .init(a); defer legacy.deinit();
    try blocksText(&legacy.writer, &blocks, false);
    try std.testing.expect(std.mem.indexOf(u8, legacy.written(), "obitelj") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy.written(), "[disclosure") == null);
}

test "TUI disclosure01 malformed content index refuses before registering a control" {
    const a = std.testing.allocator;
    var state: DisclosureState = .{}; defer state.deinit(a);
    var invalid = DisclosureInteractionTest.owner; invalid.container.?.disclosure.?.content_index = 99;
    try std.testing.expectError(error.InvalidPresentation, DisclosureInteractionTest.render(a, &state, &.{invalid}, 40));
    try std.testing.expectEqual(@as(usize, 0), state.visible.items.len);
}

test "TUI disclosure03 hidden media does not suppress catalogue caption and visible ownership stays exact" {
    const a = std.testing.allocator;
    const media = [_]model.Media{
        .{ .file = "hidden.svg", .kind = .image, .caption = "same caption" },
        .{ .file = "visible.svg", .kind = .image, .caption = "same caption" },
    };
    const hidden = [_]model.Block{.{ .kind = .paragraph, .spans = &.{
        .{ .image = .{ .file = "hidden.svg", .alt = "same caption" } },
    } }};
    const children = [_]model.Block{
        .{ .kind = .paragraph, .spans = &.{.{ .image = .{ .file = "visible.svg", .alt = "same caption" } }} },
        .{ .kind = .container, .container = .{ .blocks = &hidden } },
    };
    var owner = DisclosureInteractionTest.owner; owner.container.?.blocks = &children;
    var state: DisclosureState = .{}; defer state.deinit(a);
    for ([_]bool{true, false}) |closed| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        var captions = try VisibleMediaCaptions.init(arena.allocator(), &media, true);
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var p: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines, .table_columns = 40, .disclosures = &state, .disclosure_allocator = a };
        state.begin();
        try disclosureBlockText(&p, &captions, owner, false, .{ .section = 9, .block = 1 });
        state.end();
        try std.testing.expectEqual(!closed, captions.inline_seen[0]);
        try std.testing.expectEqual(!closed, captions.seen[0]);
        try std.testing.expect(captions.inline_seen[1] and captions.seen[1]);
        // Identical caption strings cannot merge distinct Media.file owners.
        try std.testing.expectEqual(@as(usize, if (closed) 1 else 2), std.mem.count(u8, frame.written(), "same caption"));
        if (closed) { try std.testing.expect(state.move(true)); try std.testing.expect(try state.toggle(a)); }
    }
}


test "TUI disclosure05 numbered list table preserves its shell and rebased control" {
    const a = std.testing.allocator;
    var state: DisclosureState = .{}; defer state.deinit(a);
    const block: model.Block = .{ .kind = .list_item, .number = "3", .list_path = "#", .depth = 1,
        .table = .{ .rows = &.{.{ .cells = &.{.{ .blocks = &.{DisclosureInteractionTest.owner} }} }} } };
    {
        var scratch = std.heap.ArenaAllocator.init(a); defer scratch.deinit();
        const temporary = scratch.allocator();
        var frame: std.Io.Writer.Allocating = .init(temporary);
        var points: std.ArrayList(terminal.PoemLine) = .empty;
        var projection: PoemProjection = .{ .frame = &frame, .allocator = temporary, .lines = &points,
            .table_columns = 40, .disclosures = &state, .disclosure_allocator = a };
        var captions = try VisibleMediaCaptions.init(temporary, &.{}, false);
        state.begin();
        try disclosureBlockText(&projection, &captions, block, false, .{ .section = 9, .block = 1 });
        state.end();
        try std.testing.expectEqual(@as(usize, 1), state.visible.items.len);
    }
    // The scratch frame is gone; persistent state remains readable/reusable.
    try std.testing.expectEqual(DisclosureEdge.table_cell, state.visible.items[0].path.steps[0].kind);
    for ([_]bool{ true, false }) |closed| {
        for ([_]usize{ 100, 40, 100 }) |width| {
            const text = try DisclosureInteractionTest.render(a, &state, &.{block}, width); defer a.free(text);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "  3. row 1, cell 1"));
            try std.testing.expectEqual(@as(usize, 1), state.visible.items.len);
            try std.testing.expect(std.mem.startsWith(u8, text[state.visible.items[0].offset..], "[disclosure"));
            try std.testing.expectEqual(closed, std.mem.indexOf(u8, text, "obitelj") == null);
            try std.testing.expectEqual(DisclosureEdge.table_cell, state.visible.items[0].path.steps[0].kind);
        }
        if (closed) { try std.testing.expect(state.move(true)); try std.testing.expect(try state.toggle(a)); }
    }
}

test "TUI disclosure05 figure flow retains block prefixes and paragraph separators" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    var figure = FigureOutputTest.block(.paragraph).figure.?;
    figure.caption = &.{}; figure.caption_blocks = &.{DisclosureInteractionTest.owner};
    const next: model.Block = .{ .kind = .paragraph, .spans = &.{.{ .text = "NEXT" }} };
    for ([_]T.BlockKind{ .paragraph, .list_item, .definition, .example, .quotation, .term, .list_detail, .indent }) |kind| {
        var state: DisclosureState = .{}; defer state.deinit(a);
        const block: model.Block = .{ .kind = kind, .depth = if (kind == .paragraph) 0 else 1,
            .number = if (kind == .paragraph) "" else "3", .list_path = if (kind == .paragraph) "" else "#:",
            .flow = &.{.{ .kind = .figure, .figure = figure }, .{ .kind = .@"inline", .spans = &.{.{ .text = "TAIL" }} }} };
        for ([_]bool{ true, false }) |closed| {
            const text = try DisclosureInteractionTest.render(a, &state, &.{ block, next }, 40); defer a.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "TAILNEXT") == null);
            const ending = if (kind == .paragraph or kind == .quotation) "TAIL\n\nNEXT\n\n" else "TAIL\nNEXT\n\n";
            try std.testing.expect(std.mem.endsWith(u8, text, ending));
            const prefix = switch (kind) {
                .paragraph => "[image: Map]", .list_item, .definition => "  3. [image: Map]",
                .example, .quotation => "  │ [image: Map]", else => "  [image: Map]",
            };
            try std.testing.expect(std.mem.indexOf(u8, text, prefix) != null);
            try std.testing.expectEqual(@as(usize, 1), state.visible.items.len);
            try std.testing.expect(std.mem.startsWith(u8, text[state.visible.items[0].offset..], "[disclosure"));
            try std.testing.expectEqual(closed, std.mem.indexOf(u8, text, "obitelj") == null);
            if (closed) { try std.testing.expect(state.move(true)); try std.testing.expect(try state.toggle(a)); }
        }
    }
}

test "TUI disclosure05 nested bidi scope keeps physical poem lines and separate control offsets" {
    const a = std.testing.allocator;
    const T = @import("blob_encoder").presentation_types;
    var figure = FigureOutputTest.block(.paragraph).figure.?;
    figure.caption = &.{}; figure.caption_blocks = &.{DisclosureInteractionTest.owner};
    const poem = "wikidict-poem wikidict-poem-indent-3";
    const inner: T.BidiScope = .{ .mode = .isolate, .resolved_direction = .rtl, .parts = &.{
        .{ .kind = .@"inline", .spans = &.{
            .{ .text = "first poem line with enough words to require several real narrow terminal continuations while keeping its authored indentation", .classes = poem },
            .{ .kind = .line_break, .classes = poem }, .{ .text = "second poem line", .classes = poem },
        } }, .{ .kind = .figure, .figure = figure },
    } };
    for ([_]bool{ false, true }) |nested| {
        const scope: T.BidiScope = if (nested) .{ .mode = .isolate, .resolved_direction = .ltr, .parts = &.{
            .{ .kind = .@"inline", .spans = &.{.{ .text = "inside " }} }, .{ .kind = .scope, .scope = inner },
        } } else inner;
        const block: model.Block = .{ .kind = .paragraph, .flow = &.{
            .{ .kind = .@"inline", .spans = &.{.{ .text = "prefix " }} }, .{ .kind = .scope, .scope = scope },
        } };
        var state: DisclosureState = .{}; defer state.deinit(a);
        for ([_]usize{ 100, 40, 100 }) |width| {
            var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
            var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
            var projection: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &points,
                .table_columns = width, .disclosures = &state, .disclosure_allocator = a };
            var observer_arena = std.heap.ArenaAllocator.init(a); defer observer_arena.deinit();
            var captions = try VisibleMediaCaptions.init(observer_arena.allocator(), &.{}, false);
            state.begin();
            try disclosureBlockText(&projection, &captions, block, false, .{ .section = 9, .block = 1 });
            state.end();
            const text = frame.written();
            try std.testing.expect(points.items.len >= 2);
            for (points.items) |point| try std.testing.expect(point.offset == 0 or text[point.offset - 1] == '\n');
            const first = points.items[0];
            try std.testing.expectEqual(@as(usize, 3), first.left);
            try std.testing.expectEqual(@as(usize, if (nested) 20 else 10), first.lead_bytes);
            try std.testing.expectEqual(@as(usize, if (nested) 14 else 7), first.lead_cells);
            const rows = try terminal.wrapPaneProse(a, text, width, points.items); defer a.free(rows);
            var matched = false;
            for (rows) |row| if (@intFromPtr(row.bytes.ptr) - @intFromPtr(text.ptr) == first.offset) {
                try std.testing.expectEqual(@as(usize, 3), row.left); matched = true;
            };
            try std.testing.expect(matched);
            try std.testing.expectEqual(@as(usize, 1), state.visible.items.len);
            try std.testing.expect(std.mem.startsWith(u8, text[state.visible.items[0].offset..], "[disclosure"));
        }
    }
}


test "TUI body links01 folded body reflow preserves typed focus and original bytes" {
    const a = std.testing.allocator;
    const linked = [_]model.Span{.{ .kind = .link, .text = "same", .target = "target" }};
    const entry: model.Entry = .{ .title = "source", .kind = .citations, .sections = &.{.{ .level = 2, .title = "Links", .blocks = &.{
        .{ .kind = .table, .table = .{ .rows = &.{.{ .cells = &.{ .{ .spans = &linked }, .{ .spans = &linked } } }} } },
    } }} };
    var links: BodyLinkState = .{}; defer links.deinit();
    var controls: DisclosureState = .{}; defer controls.deinit(a);
    var id: ?@import("body_links.zig").Identity = null;
    for ([_]usize{ 100, 40, 100 }) |width| {
        var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
        var legacy: std.Io.Writer.Allocating = .init(a); defer legacy.deinit();
        var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
        var legacy_points: std.ArrayList(terminal.PoemLine) = .empty; defer legacy_points.deinit(a);
        var p: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &points, .table_columns = width,
            .disclosures = &controls, .disclosure_allocator = a, .body_links = &links };
        var old: PoemProjection = .{ .frame = &legacy, .allocator = a, .lines = &legacy_points, .table_columns = width,
            .disclosures = &controls, .disclosure_allocator = a };
        links.begin(a); links.section = 0;
        _ = try entryTextFoldedProjected(&frame, entry, false, .{ .details = true }, &.{}, 0, &p);
        links.end();
        _ = try entryTextFoldedProjected(&legacy, entry, false, .{ .details = true }, &.{}, 0, &old);
        try std.testing.expectEqualStrings(legacy.written(), frame.written());
        try std.testing.expectEqual(@as(usize, 2), links.items.items.len);
        if (id) |expected| try std.testing.expect(@import("body_links.zig").Identity.equal(expected, links.focused.?))
        else { try std.testing.expect(links.move(false)); id = links.focused.?; }
    }
    // The renderer's actual folded-section gate suppresses body occurrences.
    var frame: std.Io.Writer.Allocating = .init(a); defer frame.deinit();
    var points: std.ArrayList(terminal.PoemLine) = .empty; defer points.deinit(a);
    var p: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &points, .disclosures = &controls, .disclosure_allocator = a, .body_links = &links };
    links.begin(a); links.section = 0;
    _ = try entryTextFoldedProjected(&frame, entry, false, .{ .details = false, .collapse_other = true }, &.{}, 0, &p);
    links.end();
    try std.testing.expect(links.items.items.len == 0 and links.focused == null);
}


test "table caption controller keeps caption controls and gates all row controls across resize" {
    const a = std.testing.allocator;
    const nested = DisclosureInteractionTest.owner;
    const table: model.Block = .{ .kind = .table, .table = .{
        .caption_disclosure = .{ .initially_collapsed = true, .expand_label = "Tèmprakin", .collapse_label = "Gulung" },
        .caption_blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "caption action", .target = "caption" }} }, nested},
        .rows = &.{.{ .cells = &.{.{ .header = true, .spans = &.{.{ .text = "hidden header" }} },
            .{ .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "hidden row" }} }, nested} }} }},
    } };
    try std.testing.expect(ContainerTypes.validTableCaptionDisclosure(table.table.?));
    const before = try std.json.Stringify.valueAlloc(a, table, .{}); defer a.free(before);
    const owner: DisclosurePath = .{ .section = 9, .block = 1 };
    const caption_path = try owner.child(.table_caption, 1, 0);
    const body_path = try (try owner.child(.table_cell, 0, 1)).child(.cell_block, 1, 0);
    var state: DisclosureState = .{}; defer state.deinit(a);
    for ([_]usize{100, 40, 100}, 0..) |width, step| {
        const closed = step != 1;
        const text = try DisclosureInteractionTest.render(a, &state, &.{table}, width); defer a.free(text);
        try std.testing.expectEqual(@as(usize, if (closed) 2 else 3), state.visible.items.len);
        try std.testing.expect(DisclosurePath.equal(caption_path, state.visible.items[0].path));
        try std.testing.expect(DisclosurePath.equal(owner, state.visible.items[1].path));
        try std.testing.expect(state.visible.items[0].offset < state.visible.items[1].offset);
        if (!closed) try std.testing.expect(DisclosurePath.equal(body_path, state.visible.items[2].path));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "caption action"));
        try std.testing.expectEqual(@as(usize, if (closed) 0 else 1), std.mem.count(u8, text, "hidden header"));
        try std.testing.expectEqual(@as(usize, if (closed) 0 else 1), std.mem.count(u8, text, "hidden row"));
        const label = if (closed) "Tèmprakin" else "Gulung";
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, label));
        const label_offset = std.mem.indexOf(u8, text, label).?;
        try std.testing.expect(std.mem.indexOf(u8, text, "caption action").? < label_offset);
        if (!closed) try std.testing.expect(label_offset < std.mem.indexOf(u8, text, "hidden header").?);
        if (step == 0) {
            try std.testing.expect(state.move(true));
            try std.testing.expect(state.isFocused(caption_path));
            try std.testing.expect(state.move(true));
        }
        try std.testing.expect(state.isFocused(owner));
        try std.testing.expect(try state.toggle(a));
    }
    // Caption controller remains navigable while the row controller vanishes.
    try std.testing.expect(state.move(true));
    try std.testing.expect(state.isFocused(caption_path));
    const after = try std.json.Stringify.valueAlloc(a, table, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "terminal cell alternate selector keeps black absence unknown and inactive channels distinct" {
    const T = ContainerTypes;
    const white: ?[3]u8 = .{ 255, 255, 255 };
    const black: ?[3]u8 = .{ 0, 0, 0 };
    const inherited: ?[3]u8 = .{ 18, 52, 86 };
    var cell: T.Cell = .{ .background = "#ffffff", .spans = &.{},
        .style = .{ .background_alternates = T.CellBackgroundAlternates.init(0, 0x123456) } };
    try std.testing.expectEqualDeep(white, try terminalCellBackground(cell, false, inherited));
    try std.testing.expectEqualDeep(black, try terminalCellBackground(cell, true, inherited));
    try std.testing.expect((try terminalCellBackground(cell, null, inherited)) == null);
    cell.style.?.background_alternates = T.CellBackgroundAlternates.init(null, 0);
    for ([_]?bool{ false, true, null }) |scheme|
        try std.testing.expectEqualDeep(white, try terminalCellBackground(cell, scheme, inherited));
    cell.style = null; cell.background = null;
    try std.testing.expectEqualDeep(inherited, try terminalCellBackground(cell, true, inherited));
    cell.background = "#000000";
    try std.testing.expectEqualDeep(black, try terminalCellBackground(cell, null, inherited));
    cell.style = .{ .background_alternates = .{ .states = 1, .reserved = 1 } };
    try std.testing.expectError(error.InvalidPresentation, terminalCellBackground(cell, false, inherited));
    cell.style.?.background_alternates = .{ .states = 2, .dark = 1 };
    try std.testing.expectError(error.InvalidPresentation, terminalCellBackground(cell, false, inherited));
    cell.style.?.background_alternates = T.CellBackgroundAlternates.init(0, null);
    cell.background = null;
    try std.testing.expectError(error.InvalidPresentation, terminalCellBackground(cell, true, inherited));
    cell.background = "#FFFFFF";
    try std.testing.expectError(error.InvalidPresentation, terminalCellBackground(cell, true, inherited));
}

test "terminal cell alternatives carry through grid list nested ordered and stacked source routes" {
    const a = std.testing.allocator;
    const T = ContainerTypes;
    const table: model.Table = .{ .rows = &.{.{ .cells = &.{
        .{ .spans = &.{.{ .kind = .link, .text = "PAINT", .target = "Sun" }}, .background = "#ffffff",
            .style = .{ .background_alternates = T.CellBackgroundAlternates.init(0, 0x123456) } },
    } }} };
    const legacy: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{}, .nested_table = table }} }} };
    const ordered: model.Table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{},
        .blocks = &.{.{ .kind = .table, .table = table }} }} }} };
    const before = try std.json.Stringify.valueAlloc(a, .{ table, legacy, ordered }, .{}); defer a.free(before);
    for (0..5) |route| for ([_]?bool{ false, true, null, false }) |scheme| {
        const selected = if (route == 2) legacy else if (route == 3) ordered else table;
        const block: model.Block = .{ .kind = if (route == 1) .list_item else .table, .table = selected };
        var plain: std.Io.Writer.Allocating = .init(a); defer plain.deinit();
        var colored: std.Io.Writer.Allocating = .init(a); defer colored.deinit();
        for ([_]bool{ false, true }) |color| {
            const out = if (color) &colored else &plain;
            var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
            var projection: PoemProjection = .{ .frame = out, .allocator = a, .lines = &lines,
                .table_columns = 40, .dark_theme = scheme };
            if (route == 4) {
                try tableTextWidthInContext(&out.writer, selected, color, &projection, 40, 0, null,
                    .{ .stacked_tables = true });
            } else try blocksTextProjected(&out.writer, &.{block}, color, &projection);
        }
        const visible = try NarrowTableTest.plain(a, colored.written()); defer a.free(visible);
        try std.testing.expectEqualStrings(plain.written(), visible);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, visible, "PAINT"));
        try std.testing.expect(std.mem.indexOfScalar(u8, plain.written(), 0x1b) == null);
        const at = std.mem.indexOf(u8, colored.written(), "PAINT") orelse return error.TestUnexpectedResult;
        const paint = TypedColorOutputTest.at(colored.written(), at);
        if (scheme) |dark| {
            const bg: [3]u8 = if (dark) .{ 0, 0, 0 } else .{ 255, 255, 255 };
            try std.testing.expectEqualDeep(@as(?[3]u8, contrastForeground(bg)), paint.foreground);
            if (route != 4) try std.testing.expectEqualDeep(@as(?[3]u8, bg), paint.background);
        } else {
            try std.testing.expect(paint.background == null);
            try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[48;2;255;255;255m") == null);
            try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[48;2;0;0;0m") == null);
        }
        try std.testing.expect(std.mem.indexOf(u8, colored.written(), "\x1b[48;2;18;52;86m") == null);
    };
    try std.testing.expectEqualStrings("Sun", table.rows[0].cells[0].spans[0].target);
    const after = try std.json.Stringify.valueAlloc(a, .{ table, legacy, ordered }, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "terminal cell alternate paint preserves issuer05 wire and source JSON" {
    const a = std.testing.allocator;
    const T = ContainerTypes;
    const codec = @import("blob_encoder").presentation_codec;
    const entry: model.Entry = .{ .title = "synthetic terminal alternate paint", .kind = .supplemental,
        .sections = &.{.{ .level = 2, .title = "body", .blocks = &.{.{ .kind = .table,
            .table = .{ .rows = &.{.{ .cells = &.{.{ .spans = &.{.{ .text = "body" }},
                .background = "#ffffff", .style = .{ .background_alternates = T.CellBackgroundAlternates.init(0, 0x123456) } }} }} },
        }} }} };
    const before = try std.json.Stringify.valueAlloc(a, entry, .{}); defer a.free(before);
    const bytes = try codec.encodeAlloc(a, T.Stored{ .entry = entry }); defer a.free(bytes);
    try std.testing.expectEqualStrings("DPRd", bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 1), bytes[4]);
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const decoded = try codec.decodeAlloc(arena.allocator(), bytes, entry.title, .supplemental, null);
    for ([_]?bool{ false, true, null }) |scheme| {
        var out: std.Io.Writer.Allocating = .init(a); defer out.deinit();
        var lines: std.ArrayList(terminal.PoemLine) = .empty; defer lines.deinit(a);
        var projection: PoemProjection = .{ .frame = &out, .allocator = a, .lines = &lines,
            .table_columns = 40, .dark_theme = scheme };
        try entryTextWithDetailsProjected(&out.writer, decoded.entry, true, true, &projection);
    }
    const recoded = try codec.encodeAlloc(a, decoded); defer a.free(recoded);
    try std.testing.expectEqualSlices(u8, bytes, recoded);
    const after = try std.json.Stringify.valueAlloc(a, decoded.entry, .{}); defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "terminal text shows the compiled page creation placeholder and submit label" {
    const form: model.Span = .{ .inputbox_create = .{
        .action_url = "https://ti.wiktionary.org/w/index.php", .button_label = "ገጽ ፍጠር",
        .title_label = "Accessible title", .placeholder = "Title", .size_chars = 50, .required = true,
    } };
    try std.testing.expect(try spansPresent(&.{form}));
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try spansText(&text.writer, &.{ .{ .text = "Before " }, form, .{ .text = " after" } }, false);
    try std.testing.expectEqualStrings("Before [Title] [ገጽ ፍጠር] after", text.written());
}

test "terminal form measurement includes neutral scale and complete placeholder in a cell" {
    const a = std.testing.allocator;
    const form: model.Span = .{ .inputbox_create = .{
        .action_url = "https://ti.wiktionary.org/w/index.php", .button_label = "ገጽ ፍጠር",
        .placeholder = "Wide title", .required = true, .size_chars = 50,
    } };
    const scaled: model.Span = .{ .text = "x", .font_scale = 2 };
    try std.testing.expectEqual(@as(?f32, 2), containerUniformScale(.{ .kind = .paragraph, .spans = &.{scaled, .{}} }));
    try std.testing.expect(containerUniformScale(.{ .kind = .paragraph, .spans = &.{scaled, form} }) == null);
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try tableCellText(&text.writer, .{ .header = true, .spans = &.{form} }, false, 64, 1, null);
    try std.testing.expectEqualStrings("[Wide title] [ገጽ ፍጠር]", text.written());
}

test "Manx terminal quotation bullets use the dated sense children in all nine entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const codec = @import("blob_encoder").presentation_codec;
    const cases = [_]struct { title: []const u8, wire: []const u8, labels: []const []const u8 }{
        .{ .title = "Samuel", .wire = @embedFile("testdata/gv-quotation-list/Samuel.dpr"), .labels = &.{
            "1 Samuel: 31 bun-argids;",
            "2 Samuel: 24 bun-argids",
        } },
        .{ .title = "Reeaghyn", .wire = @embedFile("testdata/gv-quotation-list/Reeaghyn.dpr"), .labels = &.{
            "1 Reeaghyn: 22 bun-argids;",
            "2 Reeaghyn: 25 bun-argids",
        } },
        .{ .title = "Recortyssyn", .wire = @embedFile("testdata/gv-quotation-list/Recortyssyn.dpr"), .labels = &.{
            "1 Recortyssyn: 29 bun-argids;",
            "2 Recortyssyn: 36 bun-argids",
        } },
        .{ .title = "Psalmyn", .wire = @embedFile("testdata/gv-quotation-list/Psalmyn.dpr"), .labels = &.{
            "Lioar I: 1 aittyn 41;",
            "Lioar II: 42 aittyn 72;",
            "Lioar III: 73 aittyn 89;",
            "Lioar IV: 90 aittyn 106;",
            "Lioar V: 107 aittyn 150",
        } },
        .{ .title = "Juan", .wire = @embedFile("testdata/gv-quotation-list/Juan.dpr"), .labels = &.{
            "1 Juan: 5 bun-argids;",
            "2 Juan: 1 bun-argid covroojid 13 bingysyn. Beg lioar Yn Vible;",
            "3 Juan: 1 bun-argid covroojid 15 bingysyn. Tullagh beg lioar Yn Vible",
        } },
        .{ .title = "Corinthianee", .wire = @embedFile("testdata/gv-quotation-list/Corinthianee.dpr"), .labels = &.{
            "1 Corinthianee: 16 bun-argids;",
            "2 Corinthianee: 13 bun-argids",
        } },
        .{ .title = "Thessalonianee", .wire = @embedFile("testdata/gv-quotation-list/Thessalonianee.dpr"), .labels = &.{
            "1 Thessalonianee: 5 bun-argids;",
            "2 Thessalonianee: 3 bun-argids",
        } },
        .{ .title = "Timothy", .wire = @embedFile("testdata/gv-quotation-list/Timothy.dpr"), .labels = &.{
            "1 Timothy: 6 bun-argids;",
            "2 Timothy: 4 bun-argids",
        } },
        .{ .title = "Peddyr", .wire = @embedFile("testdata/gv-quotation-list/Peddyr.dpr"), .labels = &.{
            "1 Peddyr: 5 bun-argids;",
            "2 Peddyr: 3 bun-argids",
        } },
    };
    var count: usize = 0;
    for (cases) |case| {
        const stored = try codec.decodeAlloc(a, case.wire, case.title, .language, .{ .heading = "Gaelg", .code = "gv" });
        const before = try codec.encodeAlloc(a, stored);
        var cli: std.Io.Writer.Allocating = .init(a);
        try entryTextWithDetails(&cli.writer, stored.entry, false, true);
        for ([_]usize{ 40, 100 }) |width| {
            var frame: std.Io.Writer.Allocating = .init(a);
            var lines: std.ArrayList(terminal.PoemLine) = .empty;
            var disclosures: DisclosureState = .{};
            var p: PoemProjection = .{ .frame = &frame, .allocator = a, .lines = &lines,
                .table_columns = width, .disclosures = &disclosures, .disclosure_allocator = a };
            _ = try entryTextFoldedProjected(&frame, stored.entry, false, .{ .details = true }, &.{}, 0, &p);
            for (case.labels) |label| {
                const marked = try std.fmt.allocPrint(a, "\n    • {s}\n", .{label});
                const old = try std.fmt.allocPrint(a, "\n    │ {s}\n", .{label});
                for ([_][]const u8{ cli.written(), frame.written() }) |text| {
                    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, marked));
                    try std.testing.expect(std.mem.indexOf(u8, text, old) == null);
                }
            }
        }
        count += case.labels.len;
        try std.testing.expectEqualSlices(u8, before, try codec.encodeAlloc(a, stored));
    }
    try std.testing.expectEqual(@as(usize, 22), count);
}

test "Manx terminal quotation bullets preserve orphan rails detail breaks and projection offsets" {
    const spans = [_]model.Span{ .{ .kind = .link, .target = "one", .text = "One" }, .{ .kind = .line_break },
        .{ .kind = .link, .target = "two", .text = "Two" } };
    const quote: model.Block = .{ .kind = .quotation, .depth = 2, .list_path = "#*", .spans = &spans };
    var sequence = [_]model.Block{
        .{ .kind = .definition, .depth = 1, .number = "1", .list_path = "#", .spans = &.{.{ .text = "Sense" }} },
        quote,
        .{ .kind = .example, .depth = 2, .list_path = "#:", .spans = &.{.{ .text = "Example" }} },
        quote,
        .{ .kind = .quotation, .depth = 3, .list_path = "#*:", .spans = &.{.{ .text = "Continuation" }} },
        .{ .kind = .paragraph, .spans = &.{.{ .text = "Boundary" }} },
        quote,
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |color| {
        var marked: std.Io.Writer.Allocating = .init(a);
        var points: std.ArrayList(terminal.PoemLine) = .empty;
        var p: PoemProjection = .{ .frame = &marked, .allocator = a, .lines = &points, .table_columns = 12 };
        sequence[0].list_path = "#";
        try blocksTextProjected(&marked.writer, &sequence, color, &p);
        const plain = try NarrowTableTest.plain(a, marked.written());
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, plain, "\n    • One\n    │ Two"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "\n    │ One\n    │ Two"));
        try std.testing.expect(std.mem.indexOf(u8, plain, "\n    │ Example\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, plain, "\n      │ Continuation\n") != null);
        // Losing the original parent path with identical visible definition text revokes both bullets.
        sequence[0].list_path = "";
        var control: std.Io.Writer.Allocating = .init(a);
        var other: std.ArrayList(terminal.PoemLine) = .empty;
        var q: PoemProjection = .{ .frame = &control, .allocator = a, .lines = &other, .table_columns = 12 };
        try blocksTextProjected(&control.writer, &sequence, color, &q);
        try std.testing.expectEqualSlices(u8, control.written(), try std.mem.replaceOwned(u8, a, marked.written(), "• ", "│ "));
        try std.testing.expectEqualDeep(points.items, other.items);
    }
}

test "terminal reading panel keeps visible section-heading actions across folds" {
    const a = std.testing.allocator;
    const entry: model.Entry = .{ .kind = .language, .title = "kayt", .sections = &.{
        .{ .level = 3, .title = "Bun-ocklaght", .blocks = &.{
            .{ .kind = .heading, .level = 3, .spans = &.{.{
                .kind = .link, .text = "Bun-ocklaght", .target = "Wiktionary:Lhieggan magh#Bun-ocklaght / Etymology",
            }} },
            .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "cat", .target = "cat#Baarle" }} },
        } },
        .{ .level = 3, .title = "Other", .blocks = &.{
            .{ .kind = .heading, .level = 3, .spans = &.{.{ .kind = .link, .text = "Different", .target = "other-target" }} },
        } },
    } };
    var links: BodyLinkState = .{};
    defer links.deinit();
    var controls: DisclosureState = .{};
    defer controls.deinit(a);
    for ([_]usize{ 0, 1 }) |section| {
        for ([_]bool{ false, true, false }) |closed| {
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            var lines: std.ArrayList(terminal.PoemLine) = .empty;
            defer lines.deinit(a);
            var projection: PoemProjection = .{ .allocator = a, .frame = &frame, .lines = &lines,
                .disclosures = &controls, .disclosure_allocator = a, .body_links = &links };
            links.begin(a);
            links.section = section;
            _ = try entryTextFoldedProjected(&frame, entry, false,
                .{ .details = false, .collapse_other = closed }, &.{}, section, &projection);
            links.end();
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame.written(), "Bun-ocklaght"));
            if (section == 0) {
                try std.testing.expectEqual(@as(usize, if (closed) 1 else 2), links.items.items.len);
                const heading = links.items.items[0];
                try std.testing.expectEqualStrings("Bun-ocklaght", heading.label);
                try std.testing.expectEqualStrings("Wiktionary:Lhieggan magh#Bun-ocklaght / Etymology", heading.target);
                try std.testing.expectEqual(@as(usize, 0), heading.id.path.section);
                try std.testing.expectEqual(@as(usize, 0), heading.id.path.block);
                if (!closed) try std.testing.expectEqualStrings("cat#Baarle", links.items.items[1].target);
            } else {
                try std.testing.expectEqual(@as(usize, if (closed) 0 else 1), links.items.items.len);
                if (!closed) try std.testing.expectEqualStrings("other-target", links.items.items[0].target);
            }
        }
    }
}
