const std = @import("std");

/// Complete computed semantics of one video Figure owner. No CSS text, generic
/// ContainerStyle, image sizing policy, source authority, or binary allocation.
pub fn Schema(comptime P: type) type {
    return struct {
        const S = @This();
        pub const Align = enum { start, end, left, center, right };
        pub const Dimension = union(enum) { auto, length: P.StyleWidth };
        pub const Limit = union(enum) { none, length: P.StyleWidth };
        pub const Font = struct {
            metric: P.InlineFontSnapshot,
            direction: P.BidiResolvedDirection,
            line_height: P.ContainerLineHeight,
        };
        pub const Paint = struct {
            foreground: P.ContainerColor,
            background: P.ContainerColor,
            borders: P.ContainerBorderEdges,
        };
        pub const Wrapper = struct {
            display: enum { table },
            collapse: enum { collapse },
            text_align: Align,
            font: Font,
            width: Dimension,
            max_width: Limit,
            min_width: P.StyleLength,
            box_sizing: P.ContainerBoxSizing,
            margins: P.ContainerMargins,
            padding: P.StyleEdges,
            float_side: P.ContainerFloatOverride,
            clear: P.FigureClear,
            paint: Paint,
        };
        pub const Holder = struct {
            display: enum { @"inline" },
            positioning: enum { static_flow },
            vertical_align: P.InlineBoxVerticalAlign,
            font: Font,
            margins: P.StyleEdges,
            padding: P.StyleEdges,
            paint: Paint,
            // The initial holder creates no independent containing block.
            containing_width: enum { figure_content_box },
        };
        pub const Media = struct {
            display: enum { @"inline" },
            vertical_align: P.InlineBoxVerticalAlign,
            font: Font,
            // HTML width/height remain on Control. CSS auto is not rewritten to
            // those attributes or to a selected rendition's intrinsic axes.
            width: Dimension,
            height: Dimension,
            max_width: Limit,
            max_height: Limit,
            box_sizing: P.ContainerBoxSizing,
            containing_width: enum { figure_content_box },
            object_fit: enum { fill },
            margins: P.StyleEdges,
            padding: P.StyleEdges,
            paint: Paint,
        };
        pub const Caption = struct {
            display: enum { table_caption },
            side: enum { bottom },
            width: Dimension,
            max_width: Limit,
            box_sizing: P.ContainerBoxSizing,
            text_align: Align,
            word_break: enum { normal, break_all, keep_all, break_word },
            overflow_wrap: enum { normal, break_word, anywhere },
            white_space: enum { normal },
            font: Font,
            margins: P.ContainerMargins,
            padding: P.StyleEdges,
            paint: Paint,
        };
        /// The only initially admitted generated box is content:"" with no
        /// resource. Empty content still creates geometry. No magnify resource
        /// or holder::after may be inferred from this caption::before arm.
        pub const EmptyGeneratedBox = struct {
            content: enum { empty_string },
            display: enum { block },
            positioning: enum { static_flow },
            resource: enum { none },
            width: P.StyleLength,
            height: P.StyleLength,
            box_sizing: P.ContainerBoxSizing,
            font: Font,
            margins: P.ContainerMargins,
            padding: P.StyleEdges,
            float_side: P.ContainerFloatOverride,
            clear: P.FigureClear,
            paint: Paint,
        };
        pub const Before = union(enum) { absent, empty_box: EmptyGeneratedBox };
        pub const State = struct {
            wrapper: Wrapper,
            holder: Holder,
            media: Media,
            caption: Caption,
            caption_before: Before,
        };
        pub const Difference = struct {
            wrapper: bool,
            holder: bool,
            media: bool,
            caption: bool,
            caption_before: bool,
        };
        pub const Layout = struct {
            wide: State,
            max_width_px: u32,
            narrow: State,

            const Json = struct { wide: State, max_width_px: u32, narrow: State };
            pub fn valid(self: @This()) bool {
                return S.validState(self.wide) and S.validState(self.narrow);
            }
            pub fn at(self: *const @This(), viewport_css_px: f64) error{InvalidPresentation}!*const State {
                if (!self.valid() or !std.math.isFinite(viewport_css_px) or viewport_css_px < 0)
                    return error.InvalidPresentation;
                return if (viewport_css_px <= @as(f64, @floatFromInt(self.max_width_px)))
                    &self.narrow else &self.wide;
            }
            pub fn difference(self: @This()) Difference {
                return .{
                    .wrapper = !same(Wrapper, self.wide.wrapper, self.narrow.wrapper),
                    .holder = !same(Holder, self.wide.holder, self.narrow.holder),
                    .media = !same(Media, self.wide.media, self.narrow.media),
                    .caption = !same(Caption, self.wide.caption, self.narrow.caption),
                    .caption_before = !same(Before, self.wide.caption_before, self.narrow.caption_before),
                };
            }
            /// A comparison primitive, NOT an observation issuer. The caller
            /// must obtain both complete states from the same independently
            /// selected current cascade/insertion operation, rejecting all
            /// unrepresented winners before constructing either State.
            pub fn matches(self: @This(), bound: u32, wide: State, narrow: State) bool {
                return self.valid() and S.validState(wide) and S.validState(narrow) and
                    self.max_width_px == bound and same(State, self.wide, wide) and
                    same(State, self.narrow, narrow);
            }
            pub fn jsonStringify(self: @This(), jw: anytype) !void {
                try jw.beginObject();
                try jw.objectField("wide"); try jw.write(self.wide);
                try jw.objectField("max_width_px"); try jw.write(self.max_width_px);
                try jw.objectField("narrow"); try jw.write(self.narrow);
                try jw.endObject();
            }
            pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
                var strict = options;
                strict.ignore_unknown_fields = false;
                strict.duplicate_field_behavior = .@"error";
                return fromJson(try std.json.innerParse(Json, a, source, strict));
            }
            pub fn jsonParseFromValue(a: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) std.json.ParseFromValueError!@This() {
                var strict = options;
                strict.ignore_unknown_fields = false;
                strict.duplicate_field_behavior = .@"error";
                return fromJson(try std.json.innerParseFromValue(Json, a, source, strict));
            }
            fn fromJson(value: Json) error{UnexpectedToken}!@This() {
                const result: @This() = .{ .wide = value.wide, .max_width_px = value.max_width_px, .narrow = value.narrow };
                if (!result.valid()) return error.UnexpectedToken;
                return result;
            }
        };
        fn validFont(value: Font) bool {
            const metric = value.metric;
            // A context-relative unknown font cannot become a computed value.
            // Existing body/px bases are retained; no fallback or theme guess.
            return P.validContainerOwnerFont(metric) and metric.font_scale.? > 0 and
                metric.font_family != null and metric.font_features != null and
                metric.language.len > 0 and metric.classes.len == 0 and metric.role == .normal and
                !metric.small and !metric.superscript and !metric.subscript and !metric.code and
                P.validContainerLineHeight(value.line_height);
        }
        fn validPaint(value: Paint) bool {
            return P.validContainerColor(value.foreground) and
                P.validContainerColor(value.background) and P.validContainerBorderEdges(value.borders);
        }
        fn validDimension(value: Dimension, allow_percent: bool) bool {
            return switch (value) {
                .auto => true,
                .length => |length| P.validStyleWidth(length) and (allow_percent or length.unit != .percent),
            };
        }
        fn validLimit(value: Limit, allow_percent: bool) bool {
            return switch (value) {
                .none => true,
                .length => |length| P.validStyleWidth(length) and (allow_percent or length.unit != .percent),
            };
        }
        pub fn validState(value: State) bool {
            const w = value.wrapper;
            if (!validFont(w.font) or !validDimension(w.width, true) or !validLimit(w.max_width, true) or
                !P.validStyleLength(w.min_width) or !P.validContainerMargins(w.margins) or
                !P.validStyleEdges(w.padding) or !validPaint(w.paint)) return false;
            const h = value.holder;
            if (!validFont(h.font) or !P.validStyleEdges(h.margins) or !P.validStyleEdges(h.padding) or
                !validPaint(h.paint)) return false;
            const m = value.media;
            if (!validFont(m.font) or !validDimension(m.width, true) or !validDimension(m.height, false) or
                !validLimit(m.max_width, true) or !validLimit(m.max_height, false) or
                !P.validStyleEdges(m.margins) or !P.validStyleEdges(m.padding) or !validPaint(m.paint)) return false;
            const c = value.caption;
            if (!validFont(c.font) or !validDimension(c.width, true) or !validLimit(c.max_width, true) or
                !P.validContainerMargins(c.margins) or !P.validStyleEdges(c.padding) or !validPaint(c.paint)) return false;
            switch (value.caption_before) {
                .absent => {},
                .empty_box => |b| if (!P.validStyleLength(b.width) or !P.validStyleLength(b.height) or
                    !validFont(b.font) or !P.validContainerMargins(b.margins) or
                    !P.validStyleEdges(b.padding) or !validPaint(b.paint)) return false,
            }
            return true;
        }
        /// Plain-video eligibility may ignore ONLY the four declared wrapper
        /// changes. It still compares every media, caption, font and decoration
        /// value; this is intentionally stricter than image geometry helpers.
        pub fn sameExceptWrapperBand(a: State, b: State) bool {
            if (!validState(a) or !validState(b)) return false;
            var projected = a;
            projected.wrapper.margins = b.wrapper.margins;
            projected.wrapper.float_side = b.wrapper.float_side;
            projected.wrapper.clear = b.wrapper.clear;
            return same(State, projected, b);
        }
    };
}

/// Value equality includes slice bytes, not pointer identity, and never erases
/// newly added fields. Float bit patterns are retained, including signed zero.
pub fn same(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => result: {
            inline for (@typeInfo(T).@"struct".field_names) |name|
                if (!same(@TypeOf(@field(a, name)), @field(a, name), @field(b, name))) break :result false;
            break :result true;
        },
        .@"union" => result: {
            const tag = std.meta.activeTag(a);
            if (tag != std.meta.activeTag(b)) break :result false;
            inline for (@typeInfo(T).@"union".field_names) |name| {
                if (std.mem.eql(u8, @tagName(tag), name))
                    break :result same(@TypeOf(@field(a, name)), @field(a, name), @field(b, name));
            }
            unreachable;
        },
        .optional => if (a) |av| (if (b) |bv| same(@TypeOf(av), av, bv) else false) else b == null,
        .pointer => |info| result: {
            if (info.size != .slice) @compileError("video semantic comparison accepts only slice pointers");
            if (a.len != b.len) break :result false;
            for (a, b) |av, bv| if (!same(info.child, av, bv)) break :result false;
            break :result true;
        },
        .array => |info| result: {
            for (a, b) |av, bv| if (!same(info.child, av, bv)) break :result false;
            break :result true;
        },
        .float => @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(a)) ==
            @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(b)),
        .void => true,
        else => a == b,
    };
}
