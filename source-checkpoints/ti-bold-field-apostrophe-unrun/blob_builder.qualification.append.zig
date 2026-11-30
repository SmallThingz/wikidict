
// Test-only observability for the TI bold-field candidate. This does not
// replace, emulate or exempt the physical expander or any input helper.
pub const TiBoldFieldQualification = if (@import("builtin").is_test) struct {
    pub const Text = MissingText;
    pub const Seen = struct {
        calls: usize = 0,
        accepted: bool = false,
        overflow: bool = false,
        raw_len: usize = 0,
        prepared_len: usize = 0,
        raw: [2048]u8 = undefined,
        prepared: [2048]u8 = undefined,
        unknown: bool = false,
        lost: bool = false,
        ranges: usize = 0,
        literal_ranges: usize = 0,
        links: usize = 0,
        generated: bool = false,
    };
    threadlocal var withheld: bool = false;
    threadlocal var seen: Seen = .{};

    pub fn arm(disable_candidate_only: bool) void {
        withheld = disable_candidate_only;
        seen = .{};
    }
    pub fn disarm() void {
        withheld = false;
        seen = .{};
    }
    pub fn observation() Seen { return seen; }

    // Substituted only at the new candidate invocation in the test graph.
    // The other fallback arms and the product helper remain byte-identical.
    pub fn invocation(codes: LanguageCodes, title: []const u8, raw: ?[]const u8, source: MissingText) ?ResolvedLanguage {
        seen.calls += 1;
        seen.raw_len = if (raw) |value| value.len else 0;
        seen.prepared_len = source.bytes.len;
        seen.overflow = seen.raw_len > seen.raw.len or source.bytes.len > seen.prepared.len;
        if (!seen.overflow) {
            if (raw) |value| @memcpy(seen.raw[0..value.len], value);
            @memcpy(seen.prepared[0..source.bytes.len], source.bytes);
        }
        seen.unknown = source.unknown;
        seen.lost = source.lost_missing_range;
        seen.ranges = source.ranges.len;
        seen.literal_ranges = source.literal_curly_ranges.len;
        seen.links = source.generated_links.len;
        seen.generated = source.generated_source != null;
        if (withheld) return null;
        const owner = direct(codes, title, raw, source);
        seen.accepted = owner != null;
        return owner;
    }

    pub fn direct(codes: LanguageCodes, title: []const u8, raw: ?[]const u8, source: MissingText) ?ResolvedLanguage {
        return unsectionedTigrinyaSingleTranslationLanguage(codes, title, raw, source);
    }
    // Matcher-only controls: this is not an observed Worker response.
    pub fn fieldMatches(title: []const u8, source: []const u8) bool {
        return TigrinyaSingleTranslationField.matches(title, source);
    }
    pub fn generic(codes: LanguageCodes, raw: ?[]const u8, expanded: []const u8) ?ResolvedLanguage {
        return unsectionedPlainBoldPrefixLanguage(codes, raw, expanded);
    }

    pub fn responseOwner(a: std.mem.Allocator, codes: LanguageCodes, title: []const u8,
        raw: []const u8, expanded: []const u8, display: ?[]const u8, metadata: ?[]const u8) !?ResolvedLanguage
    {
        var phase: ?missing_dependency.Phase = if (metadata) |bytes|
            try missing_dependency.decode(a, bytes, expanded, display orelse "") else null;
        defer if (phase) |*value| value.deinit();
        const tracked = if (phase) |*value| value.output() else MissingText.untracked(expanded);
        // This is the same optional-metadata contract as PreparedPage, with
        // explicit checks on the observed response rather than fabricated JSON.
        try std.testing.expect(tracked.bytes.ptr == expanded.ptr and tracked.bytes.len == expanded.len);
        try std.testing.expect(!tracked.unknown and !tracked.lost_missing_range);
        try std.testing.expectEqual(@as(usize, 0), tracked.ranges.len);
        try std.testing.expectEqual(@as(usize, 0), tracked.literal_curly_ranges.len);
        try std.testing.expectEqual(@as(usize, 0), tracked.generated_links.len);
        try std.testing.expect(tracked.generated_source == null);
        return direct(codes, title, raw, tracked);
    }

    pub fn expectInvocation(raw: []const u8, accepted: bool) !void {
        try std.testing.expectEqual(@as(usize, 1), seen.calls);
        try std.testing.expectEqual(accepted, seen.accepted);
        try std.testing.expect(!seen.overflow);
        try std.testing.expectEqualStrings(raw, seen.raw[0..seen.raw_len]);
        if (accepted) {
            try std.testing.expectEqualStrings(raw, seen.prepared[0..seen.prepared_len]);
            try std.testing.expect(!seen.unknown and !seen.lost and !seen.generated);
            try std.testing.expectEqual(@as(usize, 0), seen.ranges + seen.literal_ranges + seen.links);
        }
    }

    fn refused(codes: LanguageCodes, title: []const u8, raw: ?[]const u8, tracked: MissingText) !void {
        try std.testing.expect(direct(codes, title, raw, tracked) == null);
    }

    // These callbacks deliberately contradict a genuine Registry. They are
    // synthetic fault injection, not a claim about the captured Registry.
    const Fault = enum { owner_code, owner_heading, target_code, target_heading, target_absent };
    fn syntheticFault(ctx: ?*const anyopaque, name: []const u8) ?ResolvedLanguage {
        const fault: *const Fault = @ptrCast(@alignCast(ctx orelse return null));
        if (std.mem.eql(u8, name, "ትግርኛ")) return .{
            .code = if (fault.* == .owner_code) "am" else "ti",
            .heading = if (fault.* == .owner_heading) "Tigrinya" else "ትግርኛ",
        };
        if (!std.mem.eql(u8, name, "እንግሊዝኛ") or fault.* == .target_absent) return null;
        return .{
            .code = if (fault.* == .target_code) "fr" else "en",
            .heading = if (fault.* == .target_heading) "English" else "እንግሊዝኛ",
        };
    }

    pub fn refusals(a: std.mem.Allocator, genuine: LanguageCodes, title: []const u8, raw: []const u8) !void {
        const clean = MissingText.untracked(raw);
        const positive = direct(genuine, title, raw, clean) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("ti", positive.code);
        try std.testing.expectEqualStrings("ትግርኛ", positive.heading);

        var absent = genuine;
        absent.namespace_catalog = null;
        try refused(absent, title, raw, clean);
        for (0..3) |field| {
            var changed_ns = genuine.namespace_catalog.?.*;
            switch (field) {
                0 => changed_ns.wiki = "enwiktionary",
                1 => changed_ns.content_language = "en",
                2 => changed_ns.dump_date = "20260901",
                else => unreachable,
            }
            var changed = genuine;
            changed.namespace_catalog = &changed_ns;
            try refused(changed, title, raw, clean);
        }
        for ([_][]const u8{ "", "different headword", "bad|title", "bad\n title" }) |wrong|
            try refused(genuine, wrong, raw, clean);
        try refused(genuine, title, null, clean);
        const changed_raw = try std.mem.concat(a, u8, &.{ raw, "x" });
        try refused(genuine, title, changed_raw, clean);
        try refused(genuine, title, raw, .untracked(changed_raw));
        try refused(genuine, title, raw, .untracked(raw[1..]));
        const prefixed = try std.mem.concat(a, u8, &.{ "prefix\n", raw });
        try refused(genuine, title, raw, .untracked(prefixed));

        var tainted = clean; tainted.unknown = true;
        try refused(genuine, title, raw, tainted);
        tainted = clean; tainted.lost_missing_range = true;
        try refused(genuine, title, raw, tainted);
        tainted = clean; tainted.ranges = &.{.{ .start = 0, .end = 1, .occurrence = 1 }};
        try refused(genuine, title, raw, tainted);
        tainted = clean; tainted.literal_curly_ranges = &.{.{ .start = 0, .end = 1 }};
        try refused(genuine, title, raw, tainted);
        tainted = clean; tainted.generated_source = raw;
        try refused(genuine, title, raw, tainted);
        const link: missing_dependency.generated_link.Bound = .{
            .root = raw, .start = 0, .end = 1,
            .value = .{ .token = "synthetic", .argument = "synthetic", .target = "synthetic", .label = "synthetic" },
        };
        tainted = clean; tainted.generated_links = &.{.{ .start = 0, .end = 1, .bound = &link }};
        // Only the refusal of a nonempty generated-link carrier is under test;
        // this synthetic carrier is not asserted to pass its own validator.
        try refused(genuine, title, raw, tainted);

        // Removing both trust callbacks must not fall back to ordinary resolve.
        var no_trust = genuine; no_trust.strong_fn = null; no_trust.trusted_fn = null;
        try std.testing.expect(no_trust.resolve("ትግርኛ") != null);
        try refused(no_trust, title, raw, clean);
        // Each genuine callback independently supplies the same real authority.
        var only_trusted = genuine; only_trusted.strong_fn = null;
        var only_strong = genuine; only_strong.trusted_fn = null;
        try std.testing.expect(direct(only_trusted, title, raw, clean) != null);
        try std.testing.expect(direct(only_strong, title, raw, clean) != null);
        for ([_]Fault{ .owner_code, .owner_heading, .target_code, .target_heading, .target_absent }) |fault| {
            var synthetic = genuine;
            synthetic.ctx = &fault;
            synthetic.strong_fn = syntheticFault;
            synthetic.trusted_fn = syntheticFault;
            try refused(synthetic, title, raw, clean);
        }

        // Derived grammar controls; none is presented as Worker-observed data.
        const head = try std.fmt.allocPrint(a, "'''ትግርኛ''': {s}", .{title});
        const tail = "\n\n'''''ተርጓሚ'''''<br/>\n'''እንግሊዝኛ''': ";
        const valid = try std.mem.concat(a, u8, &.{ head, tail, "flat gloss" });
        try std.testing.expect(direct(genuine, title, valid, .untracked(valid)) != null);
        const malformed = [_][]const u8{
            try std.mem.concat(a, u8, &.{ " ", valid }),
            try std.mem.concat(a, u8, &.{ "<span>", valid, "</span>" }),
            try std.mem.concat(a, u8, &.{ "<!--prefix-->", valid }),
            try std.mem.concat(a, u8, &.{ head, tail }),
            try std.mem.concat(a, u8, &.{ head, tail, "[[linked]]" }),
            try std.mem.concat(a, u8, &.{ head, tail, "{{templated}}" }),
            try std.mem.concat(a, u8, &.{ head, tail, "<b>nested</b>" }),
            try std.mem.concat(a, u8, &.{ head, tail, "one\nsecond line" }),
            try std.mem.concat(a, u8, &.{ head, tail, "one|two" }),
            try std.mem.concat(a, u8, &.{ head, tail, "one\x00two" }),
            try std.mem.concat(a, u8, &.{ head, tail, "----" }),
            try std.mem.concat(a, u8, &.{ valid, "\n[[Category:ትግርኛ]]" }),
            try std.mem.concat(a, u8, &.{ valid, "\n==English==\npeer" }),
            try std.mem.concat(a, u8, &.{ valid, "\n'''Unknown language''': peer" }),
            try std.mem.concat(a, u8, &.{ valid, "\n----\n", head, tail, "peer" }),
            try std.mem.concat(a, u8, &.{ head, "\n", head, tail, "peer" }),
            try std.mem.concat(a, u8, &.{ "'''እንግሊዝኛ''': ", title, tail, "translation label alone" }),
            try std.mem.replaceOwned(u8, a, valid, "'''ትግርኛ''': ", "'''ትግርኛ''':"),
            try std.mem.replaceOwned(u8, a, valid, "'''ትግርኛ''':", "'''ትግርኛ'''："),
            try std.mem.replaceOwned(u8, a, valid, "'''''ተርጓሚ'''''", "'''ተርጓሚ'''"),
            try std.mem.replaceOwned(u8, a, valid, "'''''ተርጓሚ'''''", "'''''ተርጓሚ'''''\n'''''ተርጓሚ'''''"),
            try std.mem.replaceOwned(u8, a, valid, "'''''ተርጓሚ'''''<br/>\n", "'''''ተርጓሚ''''' "),
            try std.mem.replaceOwned(u8, a, valid, "'''እንግሊዝኛ''': ", "'''እንግሊዝኛ''':"),
            try std.mem.replaceOwned(u8, a, valid, "'''እንግሊዝኛ''':", "'''English''':"),
            "[[Category:ትግርኛ]]\nflat gloss",
        };
        for (malformed, 0..) |source, index| {
            errdefer std.debug.print("TI_BOLD_SYNTHETIC_REFUSAL index={d}\n", .{index});
            try refused(genuine, title, source, .untracked(source));
        }
    }
} else struct {};
