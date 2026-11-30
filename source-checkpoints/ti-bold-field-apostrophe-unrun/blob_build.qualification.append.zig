
// Appended to compiler/tools/blob_build.zig for the new selectors only.
// No test creates a fixture tree, rewrites a source page or writes an artifact.
const TiBoldFieldControl = struct {
    const Q = encoder.blob_builder.TiBoldFieldQualification;
    const Case = struct {
        title: []const u8, page: u64, revision: u64, offset: usize,
        row_bytes: usize, row_hash: []const u8, raw: []const u8,
        raw_hash: []const u8, positive: bool, gloss: []const u8,
    };
    const cases = [_]Case{
        .{ .title = "ኣርባዕተ", .page = 1949, .revision = 8759, .offset = 14393, .row_bytes = 126,
            .row_hash = "a91f54bbc4540e1b7d5327eefef5bdaa1ed65dd9fbb9f12a0f6fdd42601575d7", .raw = "'''ትግርኛ:''' \tኣርባዕተ\t<br> <br> '''''ተርጓሚ''''' <br> '''እንግሊዝኛ:'''\tfour",
            .raw_hash = "be61d412844a0e83f7a439e558d261b836941c0fb07f70cba60fbbec04e4f92a", .positive = true, .gloss = "four" },
        .{ .title = "ሃካይ", .page = 1987, .revision = 8600, .offset = 18883, .row_bytes = 118,
            .row_hash = "5385729f771e4e2f37b7af58cd693998b74d05480b1e8e0fc505bc61dbfb09b9", .raw = "'''ትግርኛ''': ሃካይ\n\n'''''ተርጓሚ'''''<br/>\n'''እንግሊዝኛ''': lazy",
            .raw_hash = "e7662792a734e1a2b481a0986a58c177aaefc890fc6330c229b76318f45f2f6a", .positive = true, .gloss = "lazy" },
        .{ .title = "ሎሚ", .page = 2000, .revision = 8613, .offset = 20422, .row_bytes = 117,
            .row_hash = "2114e08950a5bf391af793961f53c684174a83122604e30bfe4e2383419274e4", .raw = "'''ትግርኛ''': ሎሚ\n\n'''''ተርጓሚ'''''<br/>\n'''እንግሊዝኛ''': today\n\n----\n\n'''ኣምሓረኛ''': ሎሚ\n\n'''''ተርጓሚ'''''<br/>\n'''እንግሊዝኛ''': lime (fruit), lemon\n\n[[Category:ናይ ኣምሓረኛ ቛንቋ]]",
            .raw_hash = "939922048065e6e95e0eb2ff8318188c348dec1daac395f99eaf946759c9fbac", .positive = false, .gloss = "today" },
    };

    fn env(name: [*:0]const u8) ![]const u8 {
        return std.mem.span(getenv(name) orelse return error.MissingTiBoldPhysicalOperand);
    }
    fn hash(bytes: []const u8) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }
    fn pinned(bytes: []const u8, size: usize, sha: []const u8) !void {
        try std.testing.expectEqual(size, bytes.len);
        try std.testing.expectEqualStrings(sha, &hash(bytes));
    }
    fn read(io: std.Io, a: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(limit));
    }
    fn absent(io: std.Io, a: std.mem.Allocator, root: []const u8, name: []const u8) !void {
        const path = try std.fs.path.join(a, &.{ root, name });
        defer a.free(path);
        const bytes = read(io, a, path, 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer a.free(bytes);
        return error.UnboundAdditionalTiBoldOperand;
    }

    // Authenticate every full-archive member, including the empty lock member.
    // Zeno's 35-member selection excludes that member; this verifier does not.
    // The historical absolute paths in custody are never used as live paths.
    fn verifyPhysical(io: std.Io, a: std.mem.Allocator, capsule: []const u8, custody: []const u8) !void {
        const bytes = try read(io, a, custody, 8256);
        defer a.free(bytes);
        try pinned(bytes, 8255, "264ef743a814e749685c2e7ea2ba75a10ff4854b44fd6e7dabe393c43a1db46a");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer parsed.deinit();
        const members = parsed.value.object.get("members") orelse return error.InvalidTiBoldCustody;
        if (members != .object) return error.InvalidTiBoldCustody;
        try std.testing.expectEqual(@as(usize, 36), members.object.count());
        var total: usize = 0;
        var iterator = members.object.iterator();
        while (iterator.next()) |member| {
            const relative = member.key_ptr.*;
            if (!(std.mem.startsWith(u8, relative, "expander/") or std.mem.startsWith(u8, relative, "input/")) or
                std.mem.indexOf(u8, relative, "/../") != null) return error.InvalidTiBoldCustody;
            const value = member.value_ptr.*;
            if (value != .object) return error.InvalidTiBoldCustody;
            const size_value = value.object.get("bytes") orelse return error.InvalidTiBoldCustody;
            const sha_value = value.object.get("sha256") orelse return error.InvalidTiBoldCustody;
            if (size_value != .integer or sha_value != .string) return error.InvalidTiBoldCustody;
            const size = std.math.cast(usize, size_value.integer) orelse return error.InvalidTiBoldCustody;
            if (size > 20 * 1024 * 1024) return error.InvalidTiBoldCustody;
            const path = try std.fs.path.join(a, &.{ capsule, relative });
            defer a.free(path);
            const physical = try read(io, a, path, size + 1);
            defer a.free(physical);
            errdefer std.debug.print("TI_BOLD_PHYSICAL_MISMATCH member={s}\n", .{relative});
            try pinned(physical, size, sha_value.string);
            total += size;
        }
        try std.testing.expectEqual(@as(usize, 21265560), total);
    }

    const Context = struct {
        io: std.Io,
        a: std.mem.Allocator,
        capsule: []const u8,
        custody: []const u8,
        root: []const u8,
        dump_path: []const u8,
        executable: []const u8,
        ns: *namespace_registry.Registry,
        registry: *language_registry.Registry,
        index: []const u8,
        titles: dump_source.PageTitleIndex,
        dump: dump_source.SourceReader,

        fn init(io: std.Io, a: std.mem.Allocator) !Context {
            const capsule = try env("TI_BOLD_CAPSULE");
            const custody = try env("TI_BOLD_CUSTODY");
            if (!std.fs.path.isAbsolute(capsule) or !std.fs.path.isAbsolute(custody))
                return error.InvalidTiBoldPhysicalPath;
            try verifyPhysical(io, a, capsule, custody);
            const root = try std.fs.path.join(a, &.{ capsule, "expander" });
            const dump_path = try std.fs.path.join(a, &.{ capsule, "input/pages.xml.zst" });
            const executable = try std.fs.path.join(a, &.{ root, "dict-bundle-expander" });
            // These files are absent from the pinned archive. Normal optional
            // loaders therefore have no corresponding input; an extra physical
            // file is a changed graph, not permission to use unpinned content.
            for ([_][]const u8{ "behavior-switches.tsv", "image-options.tsv", "stylesheet-imports.json" }) |name|
                try absent(io, a, root, name);
            const ns = try a.create(namespace_registry.Registry);
            ns.* = try namespace_registry.Registry.load(io, a, root);
            errdefer ns.deinit();
            const interwiki = try read(io, a, try std.fs.path.join(a, &.{ root, "interwiki-map.tsv" }), 4 * 1024 * 1024);
            try ns.attachInterwikiMap(interwiki);
            try std.testing.expectEqualStrings("tiwiktionary", ns.wiki);
            try std.testing.expectEqualStrings("ti", ns.content_language);
            try std.testing.expectEqualStrings("20261001", ns.dump_date);
            // Use the real legacy-site loader; raw API JSON is not a conversion
            // profile and must never be passed directly to attachLanguageConversion.
            try std.testing.expect((try loadSiteMainPage(io, a, root, ns)) == null);
            try std.testing.expect(ns.language_conversion == null);
            const registry = try a.create(language_registry.Registry);
            registry.* = try loadLanguageRegistry(io, a, root, ns);
            errdefer registry.deinit();
            const index = try read(io, a, try std.fs.path.join(a, &.{ root, "page-index.tsv" }), 160905);
            try pinned(index, 160904, "de1e35efadb7aa963eb946f4f8c3c3f9f3b3a135b049e58f077e544c7a9d9d63");
            const title_bytes = try read(io, a, try std.fs.path.join(a, &.{ root, dump_source.page_title_index_filename }), 32833);
            const titles = try dump_source.PageTitleIndex.init(title_bytes);
            const kind = dump_source.pageIndexKind(index);
            if (titles.page_index_size != index.len or titles.kind != kind) return error.PageTitleIndexMismatch;
            const streams = try std.fs.path.join(a, &.{ root, "dump-streams.tsv" });
            var dump = try dump_source.SourceReader.openForRoot(io, a, a, root, dump_path, kind, index,
                if (dump_source.isMultistream(kind)) streams else null, .legacy);
            errdefer dump.deinit();
            // Observe the indexed stylesheet through the same normal source
            // reader. Do not seed a fake article/profile to reach ownership.
            const observation = try source_table_styles.observeWithImportsForTargetWithIdRootFont(
                a, ns, &dump, index, titles, null, .screen, null);
            var table_authority = observation.authority;
            defer if (table_authority) |*authority| authority.deinit();
            var screen_authority = observation.screen_styles;
            defer if (screen_authority) |*screen| screen.profile.deinit();
            defer if (observation.article_styles) |articles| source_table_styles.deinitArticleStyles(a, articles);
            try std.testing.expect(table_authority == null and screen_authority == null and observation.article_styles == null);
            return .{ .io = io, .a = a, .capsule = capsule, .custody = custody, .root = root,
                .dump_path = dump_path, .executable = executable, .ns = ns, .registry = registry,
                .index = index, .titles = titles, .dump = dump };
        }
        fn deinit(self: *Context) void {
            self.dump.deinit();
            self.registry.deinit();
            self.ns.deinit();
        }
        fn codes(self: *Context) encoder.blob_builder.LanguageCodes {
            // Both pointees live in the enclosing test arena.
            return languageCodes(self.registry, self.ns);
        }
        fn verifyAgain(self: *Context) !void {
            try verifyPhysical(self.io, self.a, self.capsule, self.custody);
            for ([_][]const u8{ "behavior-switches.tsv", "image-options.tsv", "stylesheet-imports.json" }) |name|
                try absent(self.io, self.a, self.root, name);
        }
        fn worker(self: *Context) bundle_expander.Worker {
            var result = bundle_expander.Worker.init(self.io, self.root, self.executable, self.dump_path);
            // Explicit test clock, 2026-10-01T00:00:00Z. No claim that this is
            // the clock of a historical whole-edition publication.
            result.now_unix = 1790812800;
            return result;
        }
    };

    fn authority(context: *Context) !void {
        const codes = context.codes();
        for ([_]struct { name: []const u8, code: []const u8 }{
            .{ .name = "ትግርኛ", .code = "ti" },
            .{ .name = "እንግሊዝኛ", .code = "en" },
        }) |expected| {
            const ordinary = context.registry.resolve(expected.name) orelse return error.TestUnexpectedResult;
            const strong = context.registry.resolveStrong(expected.name) orelse return error.TestUnexpectedResult;
            const trusted = context.registry.resolveTrusted(expected.name) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(expected.code, ordinary.code);
            try std.testing.expectEqualStrings(expected.name, ordinary.heading);
            try std.testing.expectEqualStrings(ordinary.code, strong.code);
            try std.testing.expectEqualStrings(ordinary.heading, strong.heading);
            try std.testing.expectEqualStrings(ordinary.code, trusted.code);
            try std.testing.expectEqualStrings(ordinary.heading, trusted.heading);
            try std.testing.expectEqualStrings(expected.code, codes.resolveStrong(expected.name).?.code);
            try std.testing.expectEqualStrings(expected.code, codes.resolveTrusted(expected.name).?.code);
        }
    }

    const Indexed = struct { ordinal: u64, raw: []const u8 };
    fn indexed(context: *Context, expected: Case) !Indexed {
        const ref = (try context.titles.lookup(context.index, expected.title)) orelse return error.MissingTiBoldIndexedPage;
        const start = dump_source.pageRowRefOffset(ref);
        try std.testing.expectEqual(expected.offset, start);
        const end = std.mem.indexOfScalarPos(u8, context.index, start, '\n') orelse context.index.len;
        const with_lf = if (end < context.index.len) end + 1 else end;
        try pinned(context.index[start..with_lf], expected.row_bytes, expected.row_hash);
        const row = try dump_source.parsePageIndexLine(context.titles.kind, context.index[start..end]);
        try std.testing.expectEqual(@as(u64, expected.page), row.page_id);
        try std.testing.expectEqual(@as(u64, expected.revision), row.revision_id);
        try std.testing.expect(row.ns == 0 and row.redirect == null and row.has_source);
        try std.testing.expectEqualStrings("wikitext", row.content_model);
        try std.testing.expect(context.ns.ofTitle(expected.title).id == 0);
        try std.testing.expect(dump_source.sourceLen(row.source) <= 4096);
        const encoded = try context.dump.readAlloc(context.a, row.source);
        const raw = if (row.source_needs_decode) try xml_decode.decodeSinglePassAlloc(context.a, encoded) else encoded;
        try pinned(raw, expected.raw.len, expected.raw_hash);
        try std.testing.expectEqualStrings(expected.raw, raw);
        return .{ .ordinal = @intCast(dump_source.pageRowRefOrdinal(ref)), .raw = raw };
    }

    fn compileObserved(a: std.mem.Allocator, codes: encoder.blob_builder.LanguageCodes, title: []const u8,
        raw: []const u8, expanded: bundle_expander.Expansion, withhold_candidate: bool) !encoder.blob_builder.PreparedPage
    {
        Q.arm(withhold_candidate);
        var page: encoder.blob_builder.PreparedPage = .{
            .ns = .{ .id = 0, .kind = .language }, .title = title,
            .extra_reasons = if (expanded.unsupported_parser_function) &.{"unsupported_parser_function"} else &.{},
        };
        try page.compileWithPhasesAndRoot(a, codes, expanded.source, raw, expanded.display_title,
            expanded.poem_metadata, expanded.missing_dependency_metadata, null, .parser_output);
        return page;
    }

    fn checkedBoldRecord(a: std.mem.Allocator,
        record: encoder.blob_builder.PreparedPage.Record, expected_title: []const u8,
        expected_heading: []const u8, expected_code: []const u8) !encoder.presentation_types.Stored
    {
        try std.testing.expect(record.kind == .language);
        try std.testing.expectEqualStrings(expected_title, record.title);
        try std.testing.expectEqualStrings(expected_heading, record.key);
        try std.testing.expectEqualStrings(expected_code, record.language_code);
        const stored = try encoder.presentation_codec.decodeAlloc(a, record.payload,
            record.title, record.kind, .{ .heading = record.key, .code = record.language_code });
        try std.testing.expect(stored.entry.kind == .language);
        try std.testing.expectEqualStrings(expected_title, stored.entry.title);
        try std.testing.expect(stored.entry.language != null);
        try std.testing.expectEqualStrings(expected_heading, stored.entry.language.?);
        try std.testing.expectEqualStrings(expected_code, stored.entry.language_code);
        try std.testing.expectEqual(@as(usize, 1), stored.entry.sections.len);
        const root = stored.entry.sections[0];
        try std.testing.expectEqual(@as(u8, 2), root.level);
        try std.testing.expectEqualStrings(expected_heading, root.title);
        try std.testing.expectEqualStrings("", root.anchor);
        try std.testing.expectEqualStrings("", root.anchor_fallback);
        try std.testing.expectEqualStrings("", root.heading_content_destination);
        try std.testing.expect(root.heading_style == null);
        try std.testing.expectEqual(@as(usize, 0), stored.entry.organization.lexemes.len);
        try std.testing.expectEqualSlices(usize, &.{0}, stored.entry.organization.other_sections);
        // Check each original before any normalization.
        const roundtrip = try encoder.presentation_codec.encodeAlloc(a, stored);
        try std.testing.expectEqualSlices(u8, record.payload, roundtrip);
        return stored;
    }

    fn sameRecords(parent_allocator: std.mem.Allocator,
        a: []const encoder.blob_builder.PreparedPage.Record,
        b: []const encoder.blob_builder.PreparedPage.Record,
        expected_title: []const u8, allow_owner_change: bool) !void
    {
        try std.testing.expectEqual(a.len, b.len);
        if (!allow_owner_change) {
            for (a, b) |left, right| {
                try std.testing.expect(left.kind == .language);
                try std.testing.expectEqual(left.kind, right.kind);
                try std.testing.expectEqualStrings(expected_title, left.title);
                try std.testing.expectEqualStrings(expected_title, right.title);
                try std.testing.expectEqualStrings(left.key, right.key);
                try std.testing.expectEqualStrings(left.language_code, right.language_code);
                try std.testing.expectEqualSlices(u8, left.payload, right.payload);
            }
            return;
        }
        try std.testing.expectEqual(@as(usize, 1), a.len);
        var arena = std.heap.ArenaAllocator.init(parent_allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        // Record buffers and metadata remain alive throughout this comparison.
        const changed = try checkedBoldRecord(scratch, a[0], expected_title, "ትግርኛ", "ti");
        const baseline = try checkedBoldRecord(scratch, b[0], expected_title, "Unclassified", "");
        var normalized = changed;
        const sections = try scratch.dupe(encoder.presentation_types.Section, changed.entry.sections);
        sections[0].title = "Unclassified";
        normalized.entry.sections = sections;
        normalized.entry.language = "Unclassified";
        normalized.entry.language_code = "";
        // Organization and every nested body/routing field remain untouched.
        try std.testing.expectEqualDeep(baseline, normalized);
    }

    fn orderedVisible(a: std.mem.Allocator, record: encoder.blob_builder.PreparedPage.Record,
        tokens: []const []const u8) !void
    {
        const decoded = try encoder.presentation_codec.decodeAlloc(a, record.payload, record.title, .language,
            .{ .heading = record.key, .code = record.language_code });
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        for (decoded.entry.sections) |section| for (section.blocks) |block| {
            for (block.spans) |span| try text.writer.writeAll(span.text);
            try text.writer.writeAll("\n");
        };
        var at: usize = 0;
        for (tokens) |token| {
            const found = std.mem.indexOfPos(u8, text.written(), at, token) orelse return error.MissingTiBoldBodyToken;
            at = found + token.len;
        }
    }

    fn metadataReceipt(label: []const u8, bytes: ?[]const u8) void {
        if (bytes) |value| {
            std.debug.print("TI_BOLD_METADATA kind={s} present=true bytes={d} sha256={s}\n", .{ label, value.len, hash(value) });
        } else std.debug.print("TI_BOLD_METADATA kind={s} present=false\n", .{label});
    }

    fn authentic(context: *Context, worker_value: *bundle_expander.Worker, expected: Case) !void {
        defer Q.disarm();
        const input = try indexed(context, expected);
        const expanded = (try worker_value.expand(context.a, input.ordinal, .{
            .index_offset = expected.offset, .page_id = expected.page,
            .revision_id = expected.revision, .namespace = 0,
        }, expected.title, input.raw)) orelse return error.UnexpectedTiBoldWorkerSkip;
        try std.testing.expect(worker_value.last_failure == null);
        try std.testing.expect(!expanded.unsupported_parser_function);
        try std.testing.expect(expanded.page_effect_metadata == null);
        try std.testing.expectEqual(@as(u64, 0), worker_value.oom_retry_attempts);
        std.debug.print("TI_BOLD_OBSERVED p={d} r={d} ordinal={d} offset={d} raw_bytes={d} raw_sha={s} expanded_bytes={d} expanded_sha={s}\n",
            .{ expected.page, expected.revision, input.ordinal, expected.offset, input.raw.len, hash(input.raw),
                expanded.source.len, hash(expanded.source) });
        metadataReceipt("missing", expanded.missing_dependency_metadata);
        metadataReceipt("poem", expanded.poem_metadata);
        metadataReceipt("display", expanded.display_title);
        // This must be an observation of the real response. A mismatch fails;
        // no fallback assigns input.raw to expanded.source or fabricates metadata.
        try pinned(expanded.source, expected.raw.len, expected.raw_hash);
        try std.testing.expect(expanded.display_title == null);
        const codes = context.codes();
        const direct_owner = try Q.responseOwner(context.a, codes, expected.title, input.raw,
            expanded.source, expanded.display_title, expanded.missing_dependency_metadata);
        if (expected.positive) {
            const owner = direct_owner orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("ti", owner.code);
            try std.testing.expectEqualStrings("ትግርኛ", owner.heading);
        } else try std.testing.expect(direct_owner == null);

        const changed = try compileObserved(context.a, codes, expected.title, input.raw, expanded, false);
        try Q.expectInvocation(input.raw, expected.positive);
        const observed = Q.observation();
        std.debug.print("TI_BOLD_PREPARED p={d} bytes={d} sha256={s} accepted={} unknown={} lost={} missing={d} literal={d} links={d} generated={}\n",
            .{ expected.page, observed.prepared_len, hash(observed.prepared[0..observed.prepared_len]),
                observed.accepted, observed.unknown, observed.lost, observed.ranges, observed.literal_ranges,
                observed.links, observed.generated });
        // Same exact Worker buffers and metadata; no second Worker request.
        const baseline = try compileObserved(context.a, codes, expected.title, input.raw, expanded, true);
        try Q.expectInvocation(input.raw, false);
        try std.testing.expectEqual(@as(usize, 1), changed.records.items.len);
        try std.testing.expectEqual(@as(usize, 1), baseline.records.items.len);
        try std.testing.expectEqualStrings("", baseline.records.items[0].language_code);
        try std.testing.expectEqualStrings("Unclassified", baseline.records.items[0].key);
        try std.testing.expect(baseline.fallbacks.missing_language_heading);
        try sameRecords(context.a, changed.records.items, baseline.records.items, expected.title, expected.positive);
        try std.testing.expectEqualDeep(baseline.stats, changed.stats);
        var expected_fallbacks = baseline.fallbacks;
        if (expected.positive) {
            expected_fallbacks.missing_language_heading = false;
            try std.testing.expectEqualStrings("ti", changed.records.items[0].language_code);
            try std.testing.expectEqualStrings("ትግርኛ", changed.records.items[0].key);
            try orderedVisible(context.a, changed.records.items[0],
                &.{ "ትግርኛ", expected.title, "ተርጓሚ", "እንግሊዝኛ", expected.gloss });
        } else {
            try std.testing.expectEqualStrings("", changed.records.items[0].language_code);
            try std.testing.expectEqualStrings("Unclassified", changed.records.items[0].key);
            try orderedVisible(context.a, changed.records.items[0],
                &.{ "ትግርኛ", "ሎሚ", "ተርጓሚ", "እንግሊዝኛ", "today",
                    "ኣምሓረኛ", "ሎሚ", "ተርጓሚ", "እንግሊዝኛ", "lime (fruit), lemon" });
        }
        try std.testing.expectEqualDeep(expected_fallbacks, changed.fallbacks);
        for (changed.records.items) |record|
            std.debug.print("TI_BOLD_RECORD p={d} r={d} owner={s} heading={s} bytes={d} sha256={s}\n",
                .{ expected.page, expected.revision, record.language_code, record.key, record.payload.len, hash(record.payload) });
    }

    fn genericConservation(context: *Context) !void {
        defer Q.disarm();
        const codes = context.codes();
        // A synthetic old-route grammar fixture, using the real loaded Registry.
        // It is not an archive page, an observed expansion, or a repaired edition.
        const source = "'''ትግርኛ:''' ሃካይ\n[[Category:ትግርኛ]]\nOld-route body.";
        const owner = Q.generic(codes, source, source) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("ti", owner.code);
        try std.testing.expect(Q.direct(codes, "ሃካይ", source, .untracked(source)) == null);
        var pages: [2]encoder.blob_builder.PreparedPage = undefined;
        for (&pages, 0..) |*page, i| {
            Q.arm(i == 1);
            page.* = .{ .ns = .{ .id = 0, .kind = .language }, .title = "ሃካይ" };
            try page.compileWithPhasesAndRoot(context.a, codes, source, source, null, null, null, null, .parser_output);
            // The earlier generic route must win before the new candidate.
            try std.testing.expectEqual(@as(usize, 0), Q.observation().calls);
            try std.testing.expectEqual(@as(usize, 1), page.records.items.len);
            try std.testing.expectEqualStrings("ti", page.records.items[0].language_code);
            try std.testing.expect(!page.fallbacks.missing_language_heading);
        }
        try sameRecords(context.a, pages[0].records.items, pages[1].records.items, "ሃካይ", false);
        try std.testing.expectEqualDeep(pages[0].fallbacks, pages[1].fallbacks);
        try std.testing.expectEqualDeep(pages[0].stats, pages[1].stats);
    }
};

test "TI bold-field indexed Worker both authentic colon forms and full-body conservation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try TiBoldFieldControl.Context.init(std.testing.io, arena.allocator());
    defer context.deinit();
    try TiBoldFieldControl.authority(&context);
    var worker = context.worker();
    defer worker.deinit();
    for (TiBoldFieldControl.cases[0..2]) |expected|
        try TiBoldFieldControl.authentic(&context, &worker, expected);
    try context.verifyAgain();
}

test "TI bold-field indexed Worker Lomi direct refusal and peer-body conservation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try TiBoldFieldControl.Context.init(std.testing.io, arena.allocator());
    defer context.deinit();
    try TiBoldFieldControl.authority(&context);
    var worker = context.worker();
    defer worker.deinit();
    try TiBoldFieldControl.authentic(&context, &worker, TiBoldFieldControl.cases[2]);
    try context.verifyAgain();
}

test "TI bold-field derived refusals genuine Registry and synthetic old generic conservation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try TiBoldFieldControl.Context.init(std.testing.io, arena.allocator());
    defer context.deinit();
    try TiBoldFieldControl.authority(&context);
    // Read each genuine positive through the actual title index/source reader.
    // This selector invokes no Worker, and its derived cases are labelled above.
    for (TiBoldFieldControl.cases[0..2]) |expected| {
        const input = try TiBoldFieldControl.indexed(&context, expected);
        try TiBoldFieldControl.Q.refusals(context.a, context.codes(), expected.title, input.raw);
    }
    const lomi = try TiBoldFieldControl.indexed(&context, TiBoldFieldControl.cases[2]);
    try std.testing.expect(TiBoldFieldControl.Q.direct(context.codes(), "ሎሚ", lomi.raw, .untracked(lomi.raw)) == null);
    try TiBoldFieldControl.genericConservation(&context);
    try context.verifyAgain();
}

test "TI bold-field indexed raw word apostrophes matcher-only controls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var context = try TiBoldFieldControl.Context.init(std.testing.io, a);
    defer context.deinit();
    try TiBoldFieldControl.authority(&context);
    const cases = [_]TiBoldFieldControl.Case{
        .{ .title = "ኮሞሮት", .page = 2184, .revision = 4934, .offset = 43041, .row_bytes = 130,
            .row_hash = "e9dc3d4e89dd83e1f0ae766e213227de352ec59aa2077a1a72f7d3e1fa5d38c4",
            .raw = "'''ትግርኛ''': ኮሞሮት\n\n'''''ተርጓሚ'''''<br/>\n'''እንግሊዝኛ''': (priest or blacksmith's) fee",
            .raw_hash = "5de6b32731cbf1f75f48bed944b733fe0f445de6a6cdb1e9d3c0ad3bf8df2a4d",
            .positive = true, .gloss = "(priest or blacksmith's) fee" },
        .{ .title = "ኮሞራሩ", .page = 2320, .revision = 5075, .offset = 59587, .row_bytes = 130,
            .row_hash = "0cd8daf3f12ae5a138e7f05a38df6822138f35e0870894dc58f3747f7c8a63b4",
            .raw = "'''ትግርኛ''': ኮሞራሩ\n\n'''''ተርጓሚ'''''<br/>\n'''እንግሊዝኛ''': (priest or blacksmith's) fees",
            .raw_hash = "b21d5e4604a5759a0650b3f1b840b0be534a2c9d218bce6ae257b90c08e85e9b",
            .positive = true, .gloss = "(priest or blacksmith's) fees" },
    };
    for (cases) |expected| {
        // Read the exact physical index/source operands through existing checks.
        // No Worker or PreparedPage is invoked, and raw is not called expansion.
        const input = try TiBoldFieldControl.indexed(&context, expected);
        try std.testing.expect(TiBoldFieldControl.Q.fieldMatches(expected.title, input.raw));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, input.raw, "blacksmith's"));
        // Derived counterexamples, not retained pages or observed responses.
        for ([_][]const u8{
            "blacksmith''s", "blacksmith'''s",
            "'blacksmiths", "blacksmiths'",
            "1's", "s'1",
            "'''ኣምሓረኛ''': peer", "'Unknown language': peer",
        }) |replacement| {
            const changed = try std.mem.replaceOwned(u8, a, input.raw, "blacksmith's", replacement);
            try std.testing.expect(!TiBoldFieldControl.Q.fieldMatches(expected.title, changed));
        }
        const peer = try std.mem.concat(a, u8, &.{ input.raw, "\n\n'''ኣምሓረኛ''': peer" });
        try std.testing.expect(!TiBoldFieldControl.Q.fieldMatches(expected.title, peer));
    }
    try context.verifyAgain();
}
