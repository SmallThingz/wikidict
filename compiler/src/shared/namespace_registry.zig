//! Immutable, edition-local namespace facts. No English ID or alias guesses.
//! All names are owned by the registry; callers own normalized title results.
const std = @import("std");
pub const magic_words = @import("magic_words.zig");
const lower = @import("unicode_lower");
const title_case = @import("title_case.zig");

pub const Role = enum { main, compile_only, supplemental, rhymes, thesaurus, citations, sign_gloss, reconstruction };
pub const Spec = struct {
    id: i32,
    name: []const u8,
    canonical_name: []const u8,
    is_capitalized: bool,
    has_subpages: bool,
    is_content: bool,
    is_includable: bool,
    default_content_model: []const u8,
    role: Role,
    reason: []const u8,
    aliases: []const []const u8,
};
const Alias = struct { key: []const u8, index: usize };
pub const InterwikiRow = struct { prefix: []const u8, url: []const u8, is_current_wiki: bool, is_interlanguage: bool = false };
/// Explicit bundle input, not a browser/user preferred-variant observation.
/// Manual selection and automatic identity are separate source capabilities.
pub const ManualConversionContext = struct {
    policy: []const u8 = "bundle-base-content-v1",
    base: []const u8,
    fallbacks: []const []const u8,
    separator_variants: []const []const u8,
    automatic_identity: bool,
    // Pinned LanguageConverter static default; not a request preference and
    // deliberately distinct from the body choice fallback.
    static_default_variant: ?[]const u8 = null,
    source_core: []const u8,
    source_converter_sha256: []const u8,
    siteinfo_sha256: []const u8,
    effective_override: ?EffectiveOverride = null,
    // Independent same-core numeral-source proof, not conversion identity.
    source_citation_ascii_numbers: bool = false,
    cite_framing: ?CiteFraming = null,
    pub const CiteSource = struct { core_revision: []const u8, extension_revision: []const u8, snapshot_sha256: []const u8 };
    pub const CiteFraming = struct {
        source: CiteSource,
        interface_messages_sha256: []const u8,
        reference_link: []const u8,
        references_link_one: []const u8,
    };
    /// Reviewed Cite single-use framing. Match the selected message bytes, never
    /// infer them from an edition, missing row, or default language fallback.
    /// Unknown placeholder roles, custom body wrappers and converter bytes refuse.
    pub fn singleReferenceFramingSupported(marker: []const u8, list: []const u8) bool {
        if (!std.mem.eql(u8, marker, "<sup id=\"$1\" class=\"reference\">[[#$2|<span class=\"cite-bracket\">&#91;</span>$3<span class=\"cite-bracket\">&#93;</span>]]</sup>")) return false;
        return std.mem.eql(u8, list, "<li id=\"$1\"$4><span class=\"mw-cite-backlink\">[[#$2|↑]]</span> $3</li>") or
            std.mem.eql(u8, list, "<li id=\"$1\"$4><span class=\"mw-cite-backlink\">'''[[#$2|^]]'''</span> $3</li>");
    }
    pub const EffectiveOverride = struct {
        namespace_title: []const u8,
        message_key: []const u8,
        interface_messages_sha256: []const u8,
        language_fallbacks_sha256: []const u8,
        page_index_sha256: []const u8,
        page_index_bytes: usize,
        title_index_sha256: []const u8,
        title_index_bytes: usize,
        temporal_scope: []const u8 = "selected message observation plus retained indexed source; not a shared epoch",
    };
};
// Build-only facts from the authenticated site-info role, never a lexical owner.
pub const FigureSourceDefaults = struct { rtl: bool, default_thumbnail_width: ?u32 = null };

fn figureThumbnailWidth(query: std.json.Value) ?u32 {
    if (query != .object) return null;
    const general = query.object.get("general") orelse return null;
    const options = query.object.get("defaultoptions") orelse return null;
    if (general != .object or options != .object) return null;
    const limits = general.object.get("thumblimits") orelse return null;
    const index = options.object.get("thumbsize") orelse return null;
    if (index != .integer or index.integer < 0) return null;
    const selected_index = std.math.cast(usize, index.integer) orelse return null;
    const count: usize = switch (limits) { .array => limits.array.items.len, .object => limits.object.count(), else => return null };
    if (count == 0 or selected_index >= count) return null;
    var selected: ?u32 = null;
    for (0..count) |at| {
        var key_buffer: [32]u8 = undefined;
        const item = switch (limits) {
            .array => limits.array.items[at],
            .object => limits.object.get(std.fmt.bufPrint(&key_buffer, "{d}", .{at}) catch return null) orelse return null,
            else => unreachable,
        };
        if (item != .integer or item.integer <= 0 or item.integer > std.math.maxInt(u32)) return null;
        if (at == selected_index) selected = @intCast(item.integer);
    }
    // The API has already compacted sparse PHP keys and remapped thumbsize.
    return selected;
}
pub const Registry = struct {
    arena: std.heap.ArenaAllocator,
    source_sha256: [32]u8,
    mapper: title_case.Mapper,
    wiki: []const u8,
    dump_date: []const u8,
    content_language: []const u8,
    entries: []const Spec,
    names: []const Alias,
    exact_names: []const Alias = &.{},
    // Optional immutable site metadata, owned by this registry arena.
    interwiki_rows: []const InterwikiRow = &.{},
    interwiki_magic: ?bool = null,
    literal_link_titles: bool = false,
    language_conversion: ?[]const []const u8 = null,
    site_rtl: ?bool = null,
    figure_source_defaults: ?FigureSourceDefaults = null,
    manual_conversion_context: ?ManualConversionContext = null,
    table_caption_disclosure_labels: ?TableCaptionDisclosureLabels = null,

    bew_caption_disclosure_sources: []const BewCaptionDisclosureSource = &.{},

    pub const BewCaptionDisclosureSource = struct {
        title: []const u8,
        literal_table: []const u8,
    };

    pub fn datedBewCaptionDisclosure(self: *const Registry) bool {
        return std.mem.eql(u8, self.wiki, "bewwiktionary") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, self.content_language, "bew") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower),
                "5f5568e8f33905dfaf58a1c3dcc8692d7b73e65d9d0240f4333f0ebb60193d48");
    }

    pub const TableCaptionDisclosureLabels = struct {
        expand_label: []const u8,
        collapse_label: []const u8,
    };

    pub fn datedMkCaptionDisclosure(self: *const Registry) bool {
        return std.mem.eql(u8, self.wiki, "mkwiktionary") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, self.content_language, "mk");
    }

    pub fn load(io: std.Io, a: std.mem.Allocator, root: []const u8) !Registry {
        const path = try std.fs.path.join(a, &.{ root, "namespace-registry.tsv" });
        defer a.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024));
        defer a.free(bytes);
        return init(a, bytes);
    }
    pub fn init(backing: std.mem.Allocator, raw: []const u8) !Registry {
        if (raw.len > 1024 * 1024 or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidNamespaceRegistry;
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const bytes = try a.dupe(u8, raw);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        if (!std.mem.eql(u8, lines.next() orelse "", "# wikidict-namespace-registry-v1")) return error.InvalidNamespaceRegistry;
        const wiki = try header(&lines, "# wiki\t");
        const date = try header(&lines, "# dump-date\t");
        const language = try header(&lines, "# content-language\t");
        var mapper = try title_case.Mapper.init();
        errdefer mapper.deinit();
        var entries: std.ArrayList(Spec) = .empty;
        var names: std.ArrayList(Alias) = .empty;
        while (lines.next()) |line| {
            if (line.len == 0) {
                if (lines.peek() != null) return error.InvalidNamespaceRegistry;
                break;
            }
            var columns = std.mem.splitScalar(u8, line, '\t');
            const id = std.fmt.parseInt(i32, columns.next() orelse return error.InvalidNamespaceRegistry, 10) catch return error.InvalidNamespaceRegistry;
            if (entries.items.len > 0 and entries.items[entries.items.len - 1].id >= id) return error.InvalidNamespaceRegistry;
            const name = try column(&columns);
            const canonical = try column(&columns);
            if ((id == 0) != (name.len == 0) or (id == 0) != (canonical.len == 0)) return error.InvalidNamespaceRegistry;
            const case = try column(&columns);
            const capitalized = if (std.mem.eql(u8, case, "first-letter")) true else if (std.mem.eql(u8, case, "case-sensitive")) false else return error.InvalidNamespaceRegistry;
            const subpages = try boolean(&columns);
            const content = try boolean(&columns);
            const nonincludable = try boolean(&columns);
            const model = try column(&columns);
            const role = std.meta.stringToEnum(Role, try column(&columns)) orelse return error.InvalidNamespaceRegistry;
            if ((id == 0) != (role == .main)) return error.InvalidNamespaceRegistry;
            const reason = try column(&columns);
            if (reason.len == 0) return error.InvalidNamespaceRegistry;
            var aliases: std.ArrayList([]const u8) = .empty;
            while (columns.peek() != null) {
                const alias = try column(&columns);
                if (alias.len == 0) return error.InvalidNamespaceRegistry;
                try aliases.append(a, alias);
            }
            const index = entries.items.len;
            try entries.append(a, .{ .id = id, .name = name, .canonical_name = canonical, .is_capitalized = capitalized, .has_subpages = subpages, .is_content = content, .is_includable = !nonincludable, .default_content_model = model, .role = role, .reason = reason, .aliases = try aliases.toOwnedSlice(a) });
            for ([_][]const u8{ name, canonical }) |alias| try addName(a, &mapper, &names, alias, index);
            for (entries.items[index].aliases) |alias| try addName(a, &mapper, &names, alias, index);
        }
        if (entries.items.len == 0) return error.InvalidNamespaceRegistry;
        std.mem.sort(Alias, names.items, {}, struct {
            fn less(_: void, lhs: Alias, rhs: Alias) bool {
                return std.mem.order(u8, lhs.key, rhs.key) == .lt;
            }
        }.less);
        var count: usize = 0;
        for (names.items) |alias| {
            if (count > 0 and std.mem.eql(u8, names.items[count - 1].key, alias.key)) {
                if (names.items[count - 1].index != alias.index) return error.AmbiguousNamespaceAlias;
            } else {
                names.items[count] = alias;
                count += 1;
            }
        }
        names.items.len = count;
        var source_sha256: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &source_sha256, .{});
        var result: Registry = .{ .arena = arena, .source_sha256 = source_sha256, .mapper = mapper, .wiki = wiki, .dump_date = date, .content_language = language, .entries = try entries.toOwnedSlice(a), .names = try names.toOwnedSlice(a) };
        for ([_]i32{ 0, 10, 14 }) |id| if (result.byId(id) == null) return error.InvalidNamespaceRegistry;
        // Common corpus prefixes are the registry's own spellings. Validate
        // them through the bounded normal path once, then borrow their bytes.
        // In particular, a long alias must not bypass byName's scratch limits.
        var exact_names: std.ArrayList(Alias) = .empty;
        for (result.entries, 0..) |spec, index| {
            for ([_][]const u8{ spec.name, spec.canonical_name }) |name| {
                if (result.byNameNormalized(name) != null)
                    try exact_names.append(a, .{ .key = name, .index = index });
            }
            for (spec.aliases) |name| {
                if (result.byNameNormalized(name) != null)
                    try exact_names.append(a, .{ .key = name, .index = index });
            }
        }
        std.mem.sort(Alias, exact_names.items, {}, struct {
            fn less(_: void, lhs: Alias, rhs: Alias) bool {
                return std.mem.order(u8, lhs.key, rhs.key) == .lt;
            }
        }.less);
        result.exact_names = try exact_names.toOwnedSlice(a);
        result.arena = arena;
        return result;
    }
    pub const mon_current_figure_core = "57f2a6bfacc3c5cecc269214a8d726b0b6faa596";

    pub fn isCurrentMonFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "mnwwiktionary") and std.mem.eql(u8, self.content_language, "mnw") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "8dc45cc79e24e5d489b2a52cd10f528d6f93cf75451ef1af2ca27977017d4ffa") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "4835a6193e22b52a58ad189058ccc887b4d76a34065d3c016b4968fb4755aa8b");
    }

    pub fn isCurrentSqlFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        if (!std.mem.eql(u8, self.dump_date, "20261001")) return false;
        const profiles = .{
            .{ "sawiktionary", "sa", "44a33628d02c7db96752bedd8b11e0d6ff3442a4bd0a80a7517674787325a48f", "bab7b6aa50e3918cca7f3207f6fa11fbd470c4dd28e24e16494412cf5c6d918b" },
            .{ "shwiktionary", "sh", "a62703e254bd8dcc7606016d69db5a1e55bb96389681acaa05317e6056b8a57a", "589f4f7e434f6c3d3841b36d4d89b33e25a8a502b9e098dd17733dda37b89e2f" },
        };
        inline for (profiles) |profile| {
            if (std.mem.eql(u8, self.wiki, profile[0]) and std.mem.eql(u8, self.content_language, profile[1]) and
                std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), profile[2]) and
                std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), profile[3])) return true;
        }
        return false;
    }

    pub const csb_current_figure_core = "7fb9c913ca612a2e6176762b3eb4d0301166e88e";

    pub fn isCurrentCsbFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "csbwiktionary") and std.mem.eql(u8, self.content_language, "csb") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "817b2a6f3db419adfb78d2ca0a0a4c18c8e0a31918324b93dfa265f76262d8f8") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "9f52df7706435edde4a72d7ba32c75993206b125c0c2eab07fc540ce3e3e62bf");
    }

    pub const yi_current_figure_core = "901a9d48bec3e17bdde40049604019ff62aa4491";

    pub fn isCurrentYiFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "yiwiktionary") and
            std.mem.eql(u8, self.content_language, "yi") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "01a98ddcb3652323f092899682abcdf64c66a11485961766afcd3b15de8d6123") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "059fc0cb9a30d6d6afde9c227688fceb0b474078fbdac544e78142f9eab3aa07");
    }

    pub const selected_jpeg_core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2";

    // The current thumbnail preference is separate from file geometry.
    pub fn isSelectedJpegFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        const editions = [_][5][]const u8{
            .{ "nnwiktionary", "nn", "20261001",
                "16e38943d70c667e2f2be7b416c9a83e46270a1a617ff5666a6b02cb2ff09397",
                "8b13ffcefe09f41a76d76e4024e061f68338c3bd5bbcf384db6bf0b6b1d426e1" },
            .{ "nahwiktionary", "nah", "20261001",
                "ade511e7ea0b48d76c09aec23c7979caee8045db83ac1125c9077982eeb5fcb5",
                "c5c33354501c61041d263951427ef73ead53df5fad8410c3a9e79784fb4b49f0" },
        };
        for (editions) |edition| {
            if (std.mem.eql(u8, self.wiki, edition[0]) and std.mem.eql(u8, self.content_language, edition[1]) and
                std.mem.eql(u8, self.dump_date, edition[2]) and
                std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), edition[3]) and
                std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), edition[4])) return true;
        }
        return false;
    }

    pub const it_current_figure_core = "901a9d48bec3e17bdde40049604019ff62aa4491";

    pub fn isCurrentItFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "itwiktionary") and
            std.mem.eql(u8, self.content_language, "it") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "8fc73407a5f932ba725c3339034fc0aa9894078272b08a5ae62566a834496996") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "32716ceb687585326759ee718aee17bee2701bc309b973c9905849528315d746");
    }

    const sd_current_figure_core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2";

    pub fn isCurrentSdFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "sdwiktionary") and std.mem.eql(u8, self.content_language, "sd") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "1a335a658db305317b17e342af9a38fdfd12cf306244ba5e35fe102b703f1ff2") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "60a4bb91283a1dc9763b32308c440c28f4b97e5cdd045e9c66bd3ca459c4c153");
    }

    const or_current_figure_core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2";

    fn isCurrentOrFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "orwiktionary") and std.mem.eql(u8, self.content_language, "or") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "2bc14f20d9ac26293fc26503c97fd766f397a9a05d6e777668824b238c974852") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "8cbc63bd8533fdb34e09acd49fb3f38014dfc266d276133df94592fd7b18c604");
    }

    pub const gom_current_figure_core = "2cc57e980dd9a87e4317e8bc149645123deaaed3";

    pub fn isCurrentGomFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "gomwiktionary") and
            std.mem.eql(u8, self.content_language, "gom") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "9f0a6d8f37cf16a90ffebeecc943d9b128a091976a7eaba20eba23a9b780efe3") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "0d9743f516e66cd18b101fe8c572ab65aebb00f8eef75d49c8a62d4d415322b1");
    }

    pub const id_current_figure_core = "2cc57e980dd9a87e4317e8bc149645123deaaed3";

    pub fn isCurrentIdFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "idwiktionary") and
            std.mem.eql(u8, self.content_language, "id") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "cffb635401039a36753b9e11d7c101631f238460578c5d6ca6bcabda8c54e082") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "9c6c1c15ab73bdc67d818e1d6f6c0d8572518b7cd3e08f6d34f33f7dcde33254");
    }

    fn sha256Literal(comptime hex: *const [64]u8) [32]u8 {
        return comptime bytes: {
            var out: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&out, hex) catch unreachable;
            break :bytes out;
        };
    }

    pub fn isCurrentFyFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "fywiktionary") and
            std.mem.eql(u8, self.content_language, "fy") and std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &self.source_sha256, &sha256Literal("eac91b6cef25cd84d6479ea4a0061ca26c0d1a1154ffa1df7194a1dda50ea651")) and
            std.mem.eql(u8, &digest, &sha256Literal("01352a3d1a774c8cc08411f53c2921d94cef7a611fe4acda6c0490ea29bcd08f"));
    }

    pub fn isCurrentTiFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "tiwiktionary") and
            std.mem.eql(u8, self.content_language, "ti") and std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &self.source_sha256, &sha256Literal("6c11b2e1915001bdec98888f5cc135033994c5aad74090ed76abe61de1025d29")) and
            std.mem.eql(u8, &digest, &sha256Literal("eeeeb82c3c224ea9e22af450af6f9c2c7f83b460e78d084d5f37d8f8f6523930"));
    }

    pub fn isCurrentRoaFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "roa_rupwiktionary") and
            std.mem.eql(u8, self.content_language, "rup") and std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &self.source_sha256, &sha256Literal("63ca4ebafa2b121d758c65092c12bbff728d9fc0f9fcce77e521421954f298c8")) and
            std.mem.eql(u8, &digest, &sha256Literal("fd59dc42e199444176cbeec481df1bff9f42dc5f3ea24a67ead3037e1d90c437"));
    }

    pub const ru_current_figure_core = "2cc57e980dd9a87e4317e8bc149645123deaaed3";

    pub fn isCurrentRuFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "ruwiktionary") and
            std.mem.eql(u8, self.content_language, "ru") and
            std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &std.fmt.bytesToHex(self.source_sha256, .lower), "0bb98ca17691427f8d7ca7bc3b24c700af1918b42134904b2bc39a00d79bb707") and
            std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "38ab5f26d2cea938703c0d30d9d2829044705fa2abec0e591684610a9b2a2e72");
    }

    // Current Figure defaults are a separately authenticated role. Keep the
    // observed Fijian core distinct from the ID geometry reference revision.
    pub const fj_current_figure_core = "d982e4b2e593940227678d8197e09fd708ef09b4";

    pub fn isCurrentFjFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "fjwiktionary") and
            std.mem.eql(u8, self.content_language, "fj") and std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &self.source_sha256, &sha256Literal("754e3527169b7eeb2cbb7a55df940938da00130ab8a8dc9c0584e009e03104a5")) and
            std.mem.eql(u8, &digest, &sha256Literal("c5b70ccb88e8c1eeac682296323d930872f93d4e1f37a8bd01ca0ca4f438233c"));
    }

    // Cherokee's separately captured Figure role retains its actual deployment.
    // It does not authorize general site/conversion or another edition's files.
    pub const chr_current_figure_core = "0166e5e0b2b36580c0e973edc627ca5436b8d51f";

    pub fn isCurrentChrFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "chrwiktionary") and
            std.mem.eql(u8, self.content_language, "chr") and std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &self.source_sha256, &sha256Literal("283f71fd3348c3dc9d2b670f17963dc5dbf30b94d61eb325c8671a83b363137b")) and
            std.mem.eql(u8, &digest, &sha256Literal("9d31a83cd22ea74042071cb542a01f55bab6d8910923e50a74e1198812e16e1d"));
    }

    // RW's separately authenticated Figure defaults retain its own actual core.
    // The exact role does not grant main-page, language-conversion or File authority.
    pub const rw_current_figure_core = "254d63631a948d3b0cdc0cb4646fe1e886703410";

    pub fn isCurrentRwFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        return std.mem.eql(u8, self.wiki, "rwwiktionary") and
            std.mem.eql(u8, self.content_language, "rw") and std.mem.eql(u8, self.dump_date, "20261001") and
            std.mem.eql(u8, &self.source_sha256, &sha256Literal("8c3d910d6417b931ac8031f0b8e4a6a770a8d0092b8678c977b57d5c2fa3dda6")) and
            std.mem.eql(u8, &digest, &sha256Literal("d99119e928a6dddf842200f520dc6c956fa550b7eb080b3c2ffbe4b006cbdd58"));
    }

    // Manx's exact current defaults are separate from general site authority.
    pub const gv_current_figure_core = "6f6f13ea53ad573e23fd4b1bad51773039f18b5a";

    pub const gv_wmf7_figure_core = "63cbcf82d7cb2a8a7e14a57c42c5fc952ff75e94";

    pub fn isCurrentGvFigureDefaults(self: *const Registry, digest: [32]u8) bool {
        const core = self.gvFigureDefaultsCore(digest) orelse return false;
        return std.mem.eql(u8, core, gv_current_figure_core);
    }

    pub fn gvFigureDefaultsCore(self: *const Registry, digest: [32]u8) ?[]const u8 {
        if (!std.mem.eql(u8, self.wiki, "gvwiktionary") or !std.mem.eql(u8, self.content_language, "gv") or
            !std.mem.eql(u8, self.dump_date, "20261001") or
            !std.mem.eql(u8, &self.source_sha256, &sha256Literal("0108c61ae876d73ab9ae01a63e448f83441eb9ed595b536c038726dae00bd464"))) return null;
        if (std.mem.eql(u8, &digest, &sha256Literal("887ae30e111ad5476f338eb2f2545f4c19d5139f3314f10bc00c68b1cbc219b2"))) return gv_current_figure_core;
        if (std.mem.eql(u8, &digest, &sha256Literal("2d70ef86c3e95a1f8fbcb560061582a09d6972de40aa35a77001a9d2c5afadfc"))) return gv_wmf7_figure_core;
        return null;
    }

    /// Preserve the exact observed core without granting File handler authority.
    pub fn currentFigureDefaultsCore(self: *const Registry, digest: [32]u8, include_sql: bool) ?[]const u8 {
        if (self.isCurrentMonFigureDefaults(digest)) return mon_current_figure_core;
        if (!include_sql) return null;
        if (self.isCurrentSqlFigureDefaults(digest)) return mon_current_figure_core;
        if (self.isCurrentCsbFigureDefaults(digest)) return csb_current_figure_core;
        if (self.isCurrentItFigureDefaults(digest)) return it_current_figure_core;
        if (self.isCurrentSdFigureDefaults(digest)) return sd_current_figure_core;
        if (self.isCurrentYiFigureDefaults(digest)) return yi_current_figure_core;
        if (self.isSelectedJpegFigureDefaults(digest)) return selected_jpeg_core;
        if (self.isCurrentOrFigureDefaults(digest)) return or_current_figure_core;
        if (self.isCurrentGomFigureDefaults(digest)) return gom_current_figure_core;
        if (self.isCurrentIdFigureDefaults(digest) or self.isCurrentFyFigureDefaults(digest) or self.isCurrentTiFigureDefaults(digest) or self.isCurrentRoaFigureDefaults(digest)) return id_current_figure_core;
        if (self.isCurrentRuFigureDefaults(digest)) return ru_current_figure_core;
        if (self.isCurrentFjFigureDefaults(digest)) return fj_current_figure_core;
        if (self.isCurrentChrFigureDefaults(digest)) return chr_current_figure_core;
        if (self.isCurrentRwFigureDefaults(digest)) return rw_current_figure_core;
        return self.gvFigureDefaultsCore(digest);
    }

    /// The ordinary Figure input role may consume this selected current
    /// observation. It does not grant the main-page or conversion role.
    pub fn loadCurrentMonFigureDefaults(self: *const Registry, raw: []const u8) !?FigureSourceDefaults {
        return self.loadCurrentFigureDefaults(raw, false);
    }

    pub fn loadCurrentFigureDefaults(self: *const Registry, raw: []const u8, include_sql: bool) !?FigureSourceDefaults {
        if (raw.len > 1024 * 1024) return null;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        if (self.currentFigureDefaultsCore(digest, include_sql) == null) return null;
        const parsed = try std.json.parseFromSlice(std.json.Value, self.arena.child_allocator, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const query = parsed.value.object.get("query") orelse return null;
        if (query != .object) return null;
        const general = query.object.get("general") orelse return null;
        if (general != .object) return null;
        const rtl = general.object.get("rtl") orelse return null;
        if (rtl != .bool) return null;
        return .{ .rtl = rtl.bool, .default_thumbnail_width = figureThumbnailWidth(query) orelse return null };
    }

    pub const wmf9_siteinfo_core = "1926376d4a1eb25801d603d6df59268826efd4bb";
    pub const wmf9_generator = "MediaWiki 1.48.0-wmf.9";

    /// Called after the envelope and namespace digest have been authenticated.
    /// Return static strings only. The caller releases the JSON after attachment.
    pub fn figureDefaultsRevision(self: *const Registry, value: std.json.Value, query: std.json.Value, general: std.json.Value) ?[]const u8 {
        const revision = general.object.get("git-hash") orelse return null;
        if (revision != .string) return null;
        for ([_][]const u8{
            "79b81ba96674efc8a803fc956bc501d347d440d2",
            "0470f6c99a6456a366635bf25a517a1f951de6f5",
            "ead780177c5a02aa63ac6fd3a50977df9719fe63",
            "f45897451256aa3799aecc5d7ee320ade22beaec",
            "992ad5e3679f848254828e823860ba8b3ad3b39b",
            "bfe24921d500b20f2938fb8fe2a09cf5cac80161",
            "6c5fe215cf45da0b1448e7ece41bde087e7ef4e2",
            "f03f1fdaa2d112807b6ce63170eb50e86de615bd",
            "d1919ec5e4ebd7b0dea1ff6ea1cb4347a9349ca2",
            "6e76237de1cf29c08427d191f110a2c38c2b4cf9",
        }) |known| if (std.mem.eql(u8, revision.string, known)) return known;

        // WMF9 statistics and Figure defaults share a core, but only the
        // latter carries the authenticated thumbnail selection.
        if (!std.mem.eql(u8, revision.string, wmf9_siteinfo_core) or
            (!std.mem.eql(u8, self.dump_date, "20261001") and !std.mem.eql(u8, self.dump_date, "20261201")) or query.object.count() != 3 or
            (query.object.get("statistics") orelse return null) != .object or
            (general.object.get("rtl") orelse return null) != .bool or figureThumbnailWidth(query) == null) return null;
        const F = struct {
            fn text(object: std.json.Value, key: []const u8) ?[]const u8 {
                const field = object.object.get(key) orelse return null;
                return if (field == .string) field.string else null;
            }
        };
        const case = F.text(general, "case") orelse return null;
        const raw_hash = F.text(value, "raw_response_sha256") orelse return null;
        if (!std.mem.eql(u8, F.text(value, "profile") orelse return null, "general-statistics-and-figure-default-options") or
            !std.mem.eql(u8, F.text(general, "generator") orelse return null, wmf9_generator) or
            !std.mem.eql(u8, F.text(general, "lang") orelse return null, self.content_language) or
            (!std.mem.eql(u8, case, "case-sensitive") and !std.mem.eql(u8, case, "first-letter")) or
            raw_hash.len != 64) return null;
        for (raw_hash) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return null;
        const server = F.text(general, "server") orelse return null;
        if (!std.mem.endsWith(u8, self.wiki, "wiktionary") or self.wiki.len <= "wiktionary".len) return null;
        const prefix = self.wiki[0 .. self.wiki.len - "wiktionary".len];
        if (server.len != prefix.len + "//.wiktionary.org".len or !std.mem.startsWith(u8, server, "//") or
            !std.mem.endsWith(u8, server, ".wiktionary.org")) return null;
        for (prefix, 0..) |byte, index| if (server[index + 2] != (if (byte == '_') @as(u8, '-') else byte)) return null;
        return wmf9_siteinfo_core;
    }

    /// The selected installed site-info capture supplies conversion authority.
    /// Missing/legacy snapshots never infer it from an edition or language name.
    pub fn attachLanguageConversion(self: *Registry, raw: []const u8) !void {
        self.literal_link_titles = false;
        self.manual_conversion_context = null;
        self.site_rtl = null;
        errdefer self.site_rtl = null;
        self.figure_source_defaults = null;
        errdefer self.figure_source_defaults = null;
        if (raw.len > 1024 * 1024) return error.InvalidLanguageConversionProfile;
        const a = self.arena.allocator();
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        const F = struct {
            fn string(value: std.json.Value, name: []const u8) ![]const u8 {
                if (value != .object) return error.InvalidLanguageConversionProfile;
                const item = value.object.get(name) orelse return error.InvalidLanguageConversionProfile;
                if (item != .string) return error.InvalidLanguageConversionProfile;
                return item.string;
            }
        };
        const value = parsed.value;
        const digest = std.fmt.bytesToHex(self.source_sha256, .lower);
        if (!std.mem.eql(u8, try F.string(value, "schema"), "wikidict.site-info.v2") or
            !std.mem.eql(u8, try F.string(value, "wiki"), self.wiki) or
            !std.mem.eql(u8, try F.string(value, "date"), self.dump_date) or
            !std.mem.eql(u8, try F.string(value, "content_language"), self.content_language) or
            !std.mem.eql(u8, try F.string(value, "namespace_registry_sha256"), &digest)) return error.InvalidLanguageConversionProfile;
        const query = value.object.get("query") orelse return error.InvalidLanguageConversionProfile;
        if (query != .object) return error.InvalidLanguageConversionProfile;
        const general = query.object.get("general") orelse return error.InvalidLanguageConversionProfile;
        if (!std.mem.eql(u8, try F.string(general, "wikiid"), self.wiki) or
            !std.mem.eql(u8, try F.string(general, "lang"), self.content_language)) return error.InvalidLanguageConversionProfile;
        // Page direction belongs to the validated site, independent of image sizing.
        if (general.object.get("rtl")) |rtl| {
            if (rtl == .bool) self.site_rtl = rtl.bool;
        }
        if (self.figureDefaultsRevision(value, query, general) != null) {
            if (general.object.get("rtl")) |rtl| if (rtl == .bool) {
                const default_width = if (value.object.get("profile")) |profile|
                    if (profile == .string and std.mem.eql(u8, profile.string, "general-statistics-and-figure-default-options"))
                        figureThumbnailWidth(query) else null
                else null;
                self.figure_source_defaults = .{ .rtl = rtl.bool, .default_thumbnail_width = default_width };
            };
        }
        const enabled = general.object.get("langconversion") orelse {
            self.language_conversion = null;
            return;
        };
        if (enabled != .bool) return error.InvalidLanguageConversionProfile;
        if (!enabled.bool) {
            self.language_conversion = null;
            self.literal_link_titles = true;
            return;
        }
        // ApiQuerySiteinfo exposes the global enable switch independently of
        // whether this content language's converter has any variants.
        const variants = general.object.get("variants") orelse {
            self.language_conversion = null;
            // Only a complete captured general response makes omission meaningful.
            if (value.object.get("profile")) |profile| self.literal_link_titles = profile == .string and
                (std.mem.eql(u8, profile.string, "general-and-seven-scribunto-statistics") or
                 std.mem.eql(u8, profile.string, "general-statistics-and-figure-default-options"));
            return;
        };
        if (variants != .array or variants.array.items.len == 0) return error.InvalidLanguageConversionProfile;
        var codes: std.ArrayList([]const u8) = .empty;
        for (variants.array.items) |variant| {
            const code = try F.string(variant, "code");
            if (code.len == 0) return error.InvalidLanguageConversionProfile;
            for (code) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.InvalidLanguageConversionProfile;
            for (codes.items) |prior| if (std.mem.eql(u8, prior, code)) return error.InvalidLanguageConversionProfile;
            try codes.append(a, try a.dupe(u8, code));
        }
        self.language_conversion = try codes.toOwnedSlice(a);
        // The normal bundle chooses its source content language explicitly.
        // Site-info's general message fallback is not converter authority.
        // This source profile is proved against the exact captured core; other
        // revisions/languages keep manual alternatives unresolved until proved.
        const core_value = general.object.get("git-hash") orelse return;
        if (core_value != .string or !std.mem.eql(u8, core_value.string, "79b81ba96674efc8a803fc956bc501d347d440d2")) return;
        const SourceProfile = struct {
            variants: []const []const u8,
            fallbacks: []const []const u8,
            separators: []const []const u8,
            converter_sha256: []const u8,
            citation_ascii_numbers: bool = false,
        };
        const source_profile: SourceProfile = if (std.mem.eql(u8, self.content_language, "ku")) .{
            .variants = &.{ "ku", "ku-arab", "ku-latn" },
            .fallbacks = &.{"ku-latn"},
            .separators = &.{ "ku", "ku-arab", "ku-Arab", "ku-latn", "ku-Latn" },
            .converter_sha256 = "1f610f299bfc5b2976c440312a30958325006c36fb7b67e33810324f4c50e47e",
            // Matched LanguageFactory selects Language; formatNumNoSeparators
            // bypasses ICU/grouping. Core-only KU/ku-latn/en digit tables are
            // absent/null, independently of TranslateNumerals configuration.
            .citation_ascii_numbers = true,
        } else if (std.mem.eql(u8, self.content_language, "uz")) .{
            // Matched UzConverter has an empty base table, but both script
            // variants transliterate. This capability selects only base uz.
            .variants = &.{ "uz", "uz-latn", "uz-cyrl" },
            .fallbacks = &.{"uz-latn"},
            .separators = &.{ "uz", "uz-latn", "uz-cyrl" },
            .converter_sha256 = "88eece8419be72be06a0fe8dfe9d7f80c19ea291e44ec2aee54f6c83ec6d647f",
        } else if (std.mem.eql(u8, self.content_language, "sr")) .{
            // Captured SrConverter has an empty base-sr table. Script variants
            // transliterate; only separately authenticated base identity may run.
            .variants = &.{ "sr", "sr-ec", "sr-el" },
            .fallbacks = &.{"sr-ec"},
            .separators = &.{ "sr", "sr-ec", "sr-el" },
            .converter_sha256 = "b3d89e7f4d4b6c32ad78ebdbf96d1be89aa664bef81bd53aeabfaad97bc952cc",

        } else if (std.mem.eql(u8, self.content_language, "zh")) .{
            // Exact captured site-info exposes only these three variants.
            // ZhConverter's ordered base fallback checks hans then hant before
            // its disabled regional variants. This is manual choice only;
            // no automatic conversion-table identity is granted here.
            .variants = &.{ "zh", "zh-hans", "zh-hant" },
            .fallbacks = &.{ "zh-hans", "zh-hant" },
            .separators = &.{ "zh", "zh-hans", "zh-Hans", "zh-hant", "zh-Hant" },
            .converter_sha256 = "6b8e52d8d9b415c91c6a70d34e51f18ef34a34d04551a2fd62e1318f34740558",
        } else return;
        const selected = self.language_conversion.?;
        if (selected.len != source_profile.variants.len) return;
        for (source_profile.variants) |required| {
            var found = false;
            for (selected) |code| if (std.mem.eql(u8, code, required)) { found = true; break; };
            if (!found) return;
        }
        var site_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &site_digest, .{});
        self.manual_conversion_context = .{
            .base = self.content_language, .fallbacks = source_profile.fallbacks,
            // The exact four converter profiles above all map to their main
            // code in this core's languagesWithStaticDefaultVariant table.
            .static_default_variant = self.content_language,
            .separator_variants = source_profile.separators,
            // Defaults alone do not prove the effective table: ordinary
            // Conversiontable/<base> overrides must be authenticated separately.
            .automatic_identity = false,
            .source_core = "79b81ba96674efc8a803fc956bc501d347d440d2",
            .source_converter_sha256 = source_profile.converter_sha256,
            .source_citation_ascii_numbers = source_profile.citation_ascii_numbers,
            .siteinfo_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(site_digest, .lower)),
        };
    }

    /// Attach the selected edition's captured map; legacy six-column rows
    /// retain unknown magic and no inferred language-prefix metadata.
    /// Ordinary namespace callers remain unchanged until this is explicitly called.
    pub fn attachInterwikiMap(self: *Registry, raw: []const u8) !void {
        if (raw.len > 4 * 1024 * 1024 or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidInterwikiSnapshot;
        const a = self.arena.allocator();
        var rows: std.ArrayList(InterwikiRow) = .empty;
        var magic: ?bool = null;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "# interwiki-magic")) {
                if (!std.mem.startsWith(u8, line, "# interwiki-magic\t")) return error.InvalidInterwikiSnapshot;
                if (magic != null) return error.InvalidInterwikiSnapshot;
                magic = try interwikiBoolean(line["# interwiki-magic\t".len..]);
                continue;
            }
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const prefix = try interwikiField(a, fields.next() orelse return error.InvalidInterwikiSnapshot);
            _ = try interwikiBoolean(fields.next() orelse return error.InvalidInterwikiSnapshot);
            const current = try interwikiBoolean(fields.next() orelse return error.InvalidInterwikiSnapshot);
            _ = try interwikiBoolean(fields.next() orelse return error.InvalidInterwikiSnapshot);
            _ = try interwikiBoolean(fields.next() orelse return error.InvalidInterwikiSnapshot);
            const url = try interwikiField(a, fields.next() orelse return error.InvalidInterwikiSnapshot);
            const language = if (fields.next()) |value| try interwikiBoolean(value) else false;
            if (fields.next() != null or prefix.len == 0 or std.mem.indexOfAny(u8, prefix, ": \t\r\n") != null) return error.InvalidInterwikiSnapshot;
            for (rows.items) |row| if (std.ascii.eqlIgnoreCase(row.prefix, prefix)) return error.InvalidInterwikiSnapshot;
            try rows.append(a, .{ .prefix = prefix, .url = url, .is_current_wiki = current, .is_interlanguage = language });
        }
        self.interwiki_rows = try rows.toOwnedSlice(a);
        self.interwiki_magic = magic;
    }
    pub fn deinit(self: *Registry) void {
        self.mapper.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn byId(self: *const Registry, id: i32) ?Spec {
        var lo: usize = 0;
        var hi = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const spec = self.entries[mid];
            if (spec.id < id) lo = mid + 1 else if (spec.id > id) hi = mid else return spec;
        }
        return null;
    }
    pub fn byName(self: *const Registry, raw: []const u8) ?Spec {
        var lo: usize = 0;
        var hi = self.exact_names.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const alias = self.exact_names[mid];
            switch (std.mem.order(u8, alias.key, raw)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return self.entries[alias.index],
            }
        }
        return self.byNameNormalized(raw);
    }

    fn byNameNormalized(self: *const Registry, raw: []const u8) ?Spec {
        var normalized: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&normalized);
        normalizeSpacing(&w, raw) catch return null;
        var lowered: [8192]u8 = undefined;
        var lw: std.Io.Writer = .fixed(&lowered);
        var nfc_storage: [4097]i32 = undefined;
        const normalized_prefix = self.mapper.nfcInto(w.buffered(), &nfc_storage) catch return null;
        lower.writeLower(&lw, normalized_prefix) catch return null;
        const key = lw.buffered();
        var lo: usize = 0;
        var hi = self.names.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const alias = self.names[mid];
            switch (std.mem.order(u8, alias.key, key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return self.entries[alias.index],
            }
        }
        return null;
    }
    pub fn subjectSpec(self: *const Registry, id: i32) ?Spec {
        const spec = self.byId(id) orelse return null;
        return if (id > 0 and @mod(id, 2) == 1) self.byId(id - 1) orelse spec else spec;
    }
    pub fn talkSpec(self: *const Registry, id: i32) ?Spec {
        if (id < 0 or self.byId(id) == null) return null;
        return self.byId(if (@mod(id, 2) == 1) id else id + 1);
    }
    pub fn ofTitle(self: *const Registry, title: []const u8) struct { id: i32, name: []const u8, text: []const u8 } {
        if (std.mem.indexOfScalar(u8, title, ':')) |colon| {
            if (self.byName(title[0..colon])) |spec| return .{ .id = spec.id, .name = spec.name, .text = title[colon + 1 ..] };
        }
        return .{ .id = 0, .name = "", .text = title };
    }
    pub fn storedPageSpec(self: *const Registry, title: []const u8, namespace: i32) !Spec {
        const spec = self.byId(namespace) orelse return error.InvalidNamespace;
        // XML namespace zero can retain a title whose prefix became a namespace.
        // Non-main stored rows still require their declared namespace prefix.
        if (namespace != 0 and self.ofTitle(title).id != namespace) return error.NamespaceTitleMismatch;
        return spec;
    }

    pub fn normalizeTransclusion(self: *const Registry, a: std.mem.Allocator, raw: []const u8, host_title: ?[]const u8) ![]u8 {
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (name.len == 0) return error.InvalidPageTitle;
        if (name[0] == '/') if (host_title) |host| {
            const base = try self.normalizeTitle(a, host, 0, .any);
            defer a.free(base);
            const spec = self.byId(self.ofTitle(base).id) orelse return error.UnknownNamespace;
            if (spec.has_subpages) {
                const combined = try std.mem.concat(a, u8, &.{ base, name });
                defer a.free(combined);
                return self.normalizeTitle(a, combined, 0, .any);
            }
        };
        return self.normalizeTitle(a, name, 10, .any);
    }

    /// Lua require/loadData are full module titles, unlike bare #invoke names.
    pub fn normalizeModuleLoader(self: *const Registry, a: std.mem.Allocator, raw: []const u8) !?[]u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return null;
        const spec = self.byName(trimmed[0..colon]) orelse return null;
        if (spec.id != 828) return null;
        return self.normalizeTitle(a, trimmed, 828, .only_default) catch |err| switch (err) {
            error.InvalidPageTitle, error.InvalidUtf8 => null,
            else => return err,
        };
    }
    pub const PrefixPolicy = enum { any, only_default, literal };
    /// Template transclusions use default=10/any; invoke/loader uses 828/only_default.
    /// A recognized prefix is removed exactly once. Unknown colons stay in suffix.
    pub fn normalizeTitle(self: *const Registry, a: std.mem.Allocator, raw: []const u8, default_id: i32, policy: PrefixPolicy) ![]u8 {
        var w: std.Io.Writer.Allocating = .init(a);
        defer w.deinit();
        const nfc = try self.mapper.nfcAlloc(a, raw);
        defer a.free(nfc);
        normalizeSpacing(&w.writer, nfc) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
        var suffix: []const u8 = w.written();
        var spec = self.byId(default_id) orelse return error.UnknownNamespace;
        if (policy == .any and std.mem.startsWith(u8, suffix, ":")) {
            spec = self.byId(0).?;
            suffix = std.mem.trim(u8, suffix[1..], " ");
        }
        if (policy != .literal) {
            if (std.mem.indexOfScalar(u8, suffix, ':')) |colon| {
                if (self.byName(suffix[0..colon])) |found| {
                    if (policy == .any or found.id == default_id) {
                        spec = found;
                        suffix = std.mem.trim(u8, suffix[colon + 1 ..], " ");
                    }
                }
            }
        }
        if (suffix.len == 0) return error.InvalidPageTitle;
        const text = if (spec.is_capitalized) try self.mapper.firstAlloc(a, suffix) else try a.dupe(u8, suffix);
        defer a.free(text);
        return if (spec.id == 0) a.dupe(u8, text) else std.fmt.allocPrint(a, "{s}:{s}", .{ spec.name, text });
    }
};

fn header(lines: *std.mem.SplitIterator(u8, .scalar), prefix: []const u8) ![]const u8 {
    const line = lines.next() orelse return error.InvalidNamespaceRegistry;
    if (!std.mem.startsWith(u8, line, prefix)) return error.InvalidNamespaceRegistry;
    const value = line[prefix.len..];
    try validateField(value);
    if (value.len == 0) return error.InvalidNamespaceRegistry;
    return value;
}
fn validateField(value: []const u8) !void {
    if (value.len > 1024 or std.mem.indexOfAny(u8, value, "\t\r\n\x00") != null) return error.InvalidNamespaceRegistry;
}
fn column(columns: *std.mem.SplitIterator(u8, .scalar)) ![]const u8 {
    const value = columns.next() orelse return error.InvalidNamespaceRegistry;
    try validateField(value);
    return value;
}
fn boolean(columns: *std.mem.SplitIterator(u8, .scalar)) !bool {
    const value = try column(columns);
    if (std.mem.eql(u8, value, "1")) return true;
    if (std.mem.eql(u8, value, "0")) return false;
    return error.InvalidNamespaceRegistry;
}
fn addName(a: std.mem.Allocator, mapper: *const title_case.Mapper, names: *std.ArrayList(Alias), raw: []const u8, index: usize) !void {
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    normalizeSpacing(&w.writer, raw) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    if (raw.len != 0 and w.written().len == 0) return error.InvalidNamespaceRegistry;
    const normalized = try mapper.nfcAlloc(a, w.written());
    defer a.free(normalized);
    try names.append(a, .{ .key = try lower.lowerAlloc(a, normalized), .index = index });
}
pub fn normalizeSpacing(w: *std.Io.Writer, raw: []const u8) !void {
    var it = (std.unicode.Utf8View.init(raw) catch return error.InvalidPageTitle).iterator();
    var present = false;
    var pending = false;
    while (it.nextCodepointSlice()) |bytes| {
        const cp = try std.unicode.utf8Decode(bytes);
        if (cp == 0x200e or cp == 0x200f or (cp >= 0x202a and cp <= 0x202e)) continue;
        const space = cp == ' ' or cp == '_' or cp == '\t' or cp == '\r' or cp == '\n' or cp == 0xa0 or cp == 0x1680 or cp == 0x180e or (cp >= 0x2000 and cp <= 0x200a) or cp == 0x2028 or cp == 0x2029 or cp == 0x202f or cp == 0x205f or cp == 0x3000;
        if (space) {
            pending = present;
            continue;
        }
        if (pending) try w.writeByte(' ');
        pending = false;
        present = true;
        try w.writeAll(bytes);
    }
}

const fixture = "# wikidict-namespace-registry-v1\n# wiki\tdewiktionary\n# dump-date\t20261001\n# content-language\tde\n" ++
    "0\t\t\tcase-sensitive\t0\t1\t0\twikitext\tmain\tentries\n" ++
    "2\tBenutzer\tUser\tfirst-letter\t1\t0\t0\twikitext\tcompile_only\tinput\n" ++
    "10\tVorlage\tTemplate\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\tinput\tV\n" ++
    "14\tKategorie\tCategory\tcase-sensitive\t0\t0\t0\twikitext\tcompile_only\tinput\n" ++
    "106\tReim\tReim\tcase-sensitive\t1\t0\t0\twikitext\trhymes\tverified\n" ++
    "828\tModul\tModule\tcase-sensitive\t1\t0\t0\twikitext\tcompile_only\tinput\tMÓD\n";

test "edition namespace aliases and title identity" {
    var registry = try Registry.init(std.testing.allocator, fixture);
    defer registry.deinit();
    try std.testing.expectEqual(@as(i32, 828), registry.byName("mód").?.id);
    try std.testing.expectEqual(@as(i32, 106), registry.byName("REIM").?.id);
    try std.testing.expect(registry.byName("Rhymes") == null);
    const cases = .{ .{ "Vorlage:Foo", "Template:Foo", 10, Registry.PrefixPolicy.any }, .{ "Vorlage:foo", "foo", 10, Registry.PrefixPolicy.any }, .{ "Vorlage:Template:nested", "Template:Template:nested", 10, Registry.PrefixPolicy.any }, .{ "Modul:foo", "MÓD:foo", 828, Registry.PrefixPolicy.only_default }, .{ "Vorlage:unknown:name", "unknown:name", 10, Registry.PrefixPolicy.any }, .{ "Kategorie:x", "Category:x", 10, Registry.PrefixPolicy.any }, .{ "plain", ":plain", 10, Registry.PrefixPolicy.any }, .{ "Benutzer:École", "User:école", 0, Registry.PrefixPolicy.any } };
    inline for (cases) |c| {
        const actual = try registry.normalizeTitle(std.testing.allocator, c[1], c[2], c[3]);
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(c[0], actual);
    }
}
test "registered namespace spellings retain Unicode and spacing identity" {
    const source = fixture ++ "830\tE\u{301}cole Wiki\tSchool Wiki\tcase-sensitive\t0\t0\t0\twikitext\tsupplemental\tinput\t\u{200e}E\u{301}cole_Wiki  \n";
    var registry = try Registry.init(std.testing.allocator, source);
    defer registry.deinit();
    for ([_][]const u8{ "E\u{301}cole Wiki", "School Wiki", "\u{200e}E\u{301}cole_Wiki  ", "\u{c9}COLE_WIKI", "  \u{e9}cole\u{a0}wiki  ", "school_wiki" }) |name| {
        const spec = registry.byName(name) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(i32, 830), spec.id);
        try std.testing.expectEqualStrings("E\u{301}cole Wiki", spec.name);
        try std.testing.expectEqual(Role.supplemental, spec.role);
    }
    for ([_][]const u8{ "School", "School Wikis", "School Wiki:x", "Invalid\xffWiki" }) |name|
        try std.testing.expect(registry.byName(name) == null);
    try std.testing.expectEqual(@as(i32, 830), registry.ofTitle("School Wiki:Item").id);
    try std.testing.expectEqual(@as(i32, 0), registry.ofTitle("School Wikis:Item").id);
}

test "namespace fast lookup owns its spellings and keeps bounded fallback" {
    const a = std.testing.allocator;
    const input = try a.dupe(u8, fixture);
    defer a.free(input);
    var registry = try Registry.init(a, input);
    defer registry.deinit();
    @memset(input, 'x');
    try std.testing.expectEqual(@as(i32, 10), registry.byName("Vorlage").?.id);
    try std.testing.expectEqual(@as(i32, 828), registry.byName("M\u{d3}D").?.id);
    try std.testing.expectEqual(@as(i32, 828), registry.byName("mo\u{301}d").?.id);
    const long_name: [4097]u8 = @splat('x');
    try std.testing.expect(registry.byName(&long_name) == null);
}

test "ambiguous aliases and malformed records fail closed" {
    try std.testing.expectError(error.AmbiguousNamespaceAlias, Registry.init(std.testing.allocator, fixture ++ "830\tOther\tOther\tcase-sensitive\t0\t0\t0\twikitext\tsupplemental\tunknown\tTemplate\n"));
    try std.testing.expectError(error.InvalidNamespaceRegistry, Registry.init(std.testing.allocator, ""));
    try std.testing.expectError(error.InvalidNamespaceRegistry, Registry.init(std.testing.allocator, fixture ++ "1\tBad\tBad\tcase-sensitive\t0\t0\t0\twikitext\tcompile_only\tinput\n"));
}
test "registry allocation failures are cleaned up" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var registry = try Registry.init(a, fixture);
            defer registry.deinit();
        }
    }.run, .{});
}

// Explicit fixture for synthetic compiler tests; never an edition fallback.
pub const english_test_fixture = @embedFile("fixtures/en-namespace-registry.tsv");

/// Process-lifetime immutable fixture for synthetic unit-test Contexts only.
/// Production Contexts must receive their owning Program's verified registry.
pub fn englishTestRegistry() !*const Registry {
    if (!@import("builtin").is_test) @compileError("test registry is not a production fallback");
    const State = struct {
        var registry: Registry = undefined;
        var failure: ?anyerror = null;
        var status = std.atomic.Value(u8).init(0);
        fn initialize() void {
            registry = Registry.init(std.heap.page_allocator, english_test_fixture) catch |err| {
                failure = err;
                return;
            };
        }
    };
    if (State.status.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        State.initialize();
        State.status.store(2, .release);
    } else while (State.status.load(.acquire) != 2) std.atomic.spinLoopHint();
    if (State.failure) |err| return err;
    return &State.registry;
}

pub const french_test_fixture = @embedFile("fixtures/fr-namespace-registry.tsv");

test "NFC leading colons and relative transclusion names share one identity" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, fixture);
    defer registry.deinit();
    const full = try registry.normalizeTitle(a, ":Template:cafe\u{301}", 10, .any);
    defer a.free(full);
    try std.testing.expectEqualStrings("Vorlage:café", full);
    const child = try registry.normalizeTransclusion(a, "/Child", "Vorlage:Parent");
    defer a.free(child);
    try std.testing.expectEqualStrings("Vorlage:Parent/Child", child);
    const literal = try registry.normalizeTransclusion(a, "/Child", "word");
    defer a.free(literal);
    try std.testing.expectEqualStrings("Vorlage:/Child", literal);
}

test "qualified loaders never shadow bare builtins or other namespaces" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, fixture);
    defer registry.deinit();
    for ([_][]const u8{ "math", "strict", "foo", ":Module:foo", "User:foo", "Unknown:foo", "Module:", "" }) |raw|
        try std.testing.expect((try registry.normalizeModuleLoader(a, raw)) == null);
    const actual = (try registry.normalizeModuleLoader(a, "  mód:cafe\u{301}_small  ")).?;
    defer a.free(actual);
    try std.testing.expectEqualStrings("Modul:café small", actual);
    const nested = (try registry.normalizeModuleLoader(a, "Module:User:foo")).?;
    defer a.free(nested);
    try std.testing.expectEqualStrings("Modul:User:foo", nested);
}

test "Chinese module case policy applies only to the first codepoint" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("fixtures/zh-namespace-registry.tsv"));
    defer registry.deinit();
    try std.testing.expect(registry.byId(828).?.is_capitalized);
    const title = try registry.normalizeTitle(a, "Module:fooBar", 828, .only_default);
    defer a.free(title);
    const parsed = registry.ofTitle(title);
    try std.testing.expectEqual(@as(i32, 828), parsed.id);
    try std.testing.expectEqualStrings("FooBar", parsed.text);
    const main = try registry.normalizeTitle(a, "fooBar", 0, .any);
    defer a.free(main);
    try std.testing.expectEqualStrings("fooBar", main);
}

pub const german_test_fixture = @embedFile("fixtures/de-namespace-registry.tsv");

fn interwikiBoolean(raw: []const u8) !bool {
    if (std.mem.eql(u8, raw, "1")) return true;
    if (std.mem.eql(u8, raw, "0")) return false;
    return error.InvalidInterwikiSnapshot;
}
fn interwikiField(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        var ch = raw[i];
        if (ch == '\\') {
            i += 1;
            if (i == raw.len) return error.InvalidInterwikiSnapshot;
            ch = switch (raw[i]) {
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                '\\' => '\\',
                else => return error.InvalidInterwikiSnapshot,
            };
        }
        try out.append(a, ch);
    }
    return out.toOwnedSlice(a);
}

test "captured interwiki attachment owns rows and refuses ambiguous or malformed maps" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, english_test_fixture);
    defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 0), registry.interwiki_rows.len);
    const raw = try a.dupe(u8, "w\t1\t0\t0\t0\thttps://af.wikipedia.org/wiki/$1\nself\t1\t1\t0\t0\thttps://af.wiktionary.org/wiki/$1\n");
    defer a.free(raw);
    try registry.attachInterwikiMap(raw);
    @memset(raw, 'x');
    try std.testing.expectEqualStrings("w", registry.interwiki_rows[0].prefix);
    try std.testing.expectEqualStrings("https://af.wikipedia.org/wiki/$1", registry.interwiki_rows[0].url);
    try std.testing.expect(!registry.interwiki_rows[0].is_current_wiki and registry.interwiki_rows[1].is_current_wiki);
    try std.testing.expectError(error.InvalidInterwikiSnapshot, registry.attachInterwikiMap("w\t1\t0\t0\t0\thttps://one/$1\nW\t1\t0\t0\t0\thttps://two/$1\n"));
    try std.testing.expectError(error.InvalidInterwikiSnapshot, registry.attachInterwikiMap("w\t1\tbad\t0\t0\thttps://one/$1\n"));
    try std.testing.expectError(error.InvalidInterwikiSnapshot, registry.attachInterwikiMap("w\t1\t0\t0\thttps://one/$1\n"));
    try std.testing.expectEqual(@as(usize, 2), registry.interwiki_rows.len);
}

test "captured interlanguage fields preserve legacy unknown and validate atomic replacement" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, english_test_fixture);
    defer registry.deinit();
    try registry.attachInterwikiMap("# interwiki-magic\t1\nen\t1\t0\t0\t0\thttps://en.example/$1\t1\nw\t1\t0\t0\t0\thttps://w.example/$1\t0\n");
    try std.testing.expectEqual(@as(?bool, true), registry.interwiki_magic);
    try std.testing.expect(registry.interwiki_rows[0].is_interlanguage);
    try std.testing.expect(!registry.interwiki_rows[1].is_interlanguage);
    for ([_][]const u8{
        "# interwiki-magic\ttrue\n",
        "# interwiki-magic\t0\n# interwiki-magic\t1\n",
        "# interwiki-magic\t1\nen\t1\t0\t0\t0\thttps://e/$1\t2\n",
        "# interwiki-magic\t1\nen\t1\t0\t0\t0\thttps://e/$1\t1\t0\n",
    }) |bad| try std.testing.expectError(error.InvalidInterwikiSnapshot, registry.attachInterwikiMap(bad));
    try std.testing.expectEqual(@as(?bool, true), registry.interwiki_magic);
    try std.testing.expectEqual(@as(usize, 2), registry.interwiki_rows.len);
    try registry.attachInterwikiMap("# interwiki-magic\t0\nen\t1\t0\t0\t0\thttps://en.example/$1\t1\n");
    try std.testing.expectEqual(@as(?bool, false), registry.interwiki_magic);
    try registry.attachInterwikiMap("en\t1\t0\t0\t0\thttps://en.example/$1\n");
    try std.testing.expectEqual(@as(?bool, null), registry.interwiki_magic);
    try std.testing.expect(!registry.interwiki_rows[0].is_interlanguage);
}


test "stored namespace zero keeps recognized prefix while true mismatches fail" {
    var registry = try Registry.init(std.testing.allocator, english_test_fixture);
    defer registry.deinit();
    const title = "Event:Stored page";
    try std.testing.expectEqual(@as(i32, 0), (try registry.storedPageSpec(title, 0)).id);
    try std.testing.expectEqual(@as(i32, 1728), registry.ofTitle(title).id);
    try std.testing.expectEqual(@as(i32, 1728), (try registry.storedPageSpec(title, 1728)).id);
    try std.testing.expectError(error.NamespaceTitleMismatch, registry.storedPageSpec(title, 10));
    try std.testing.expectError(error.NamespaceTitleMismatch, registry.storedPageSpec("Plain", 1728));
    try std.testing.expectError(error.InvalidNamespace, registry.storedPageSpec(title, 9999));
}


test "figure defaults require the matching normal site capture explicit direction and reviewed core without changing conversion" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, english_test_fixture);
    defer registry.deinit();
    try std.testing.expect(registry.figure_source_defaults == null);
    const digest = std.fmt.bytesToHex(registry.source_sha256, .lower);
    const Case = struct { revision: []const u8, rtl: ?bool, expected: ?bool };
    for ([_]Case{
        .{ .revision = "79b81ba96674efc8a803fc956bc501d347d440d2", .rtl = false, .expected = false },
        .{ .revision = "79b81ba96674efc8a803fc956bc501d347d440d2", .rtl = true, .expected = true },
        .{ .revision = "0470f6c99a6456a366635bf25a517a1f951de6f5", .rtl = false, .expected = false },
        .{ .revision = "ead780177c5a02aa63ac6fd3a50977df9719fe63", .rtl = false, .expected = false },
        .{ .revision = "f45897451256aa3799aecc5d7ee320ade22beaec", .rtl = false, .expected = false },
        .{ .revision = "unknown", .rtl = false, .expected = null },
        .{ .revision = "79b81ba96674efc8a803fc956bc501d347d440d2", .rtl = null, .expected = null },
    }) |case| {
        const raw = try std.json.Stringify.valueAlloc(a, .{
            .schema = "wikidict.site-info.v2", .wiki = registry.wiki, .date = registry.dump_date,
            .content_language = registry.content_language, .namespace_registry_sha256 = digest[0..],
            .query = .{ .general = .{ .wikiid = registry.wiki, .lang = registry.content_language,
                .@"git-hash" = case.revision, .rtl = case.rtl, .langconversion = false } },
        }, .{});
        defer a.free(raw);
        try registry.attachLanguageConversion(raw);
        try std.testing.expectEqual(case.rtl, registry.site_rtl);
        try std.testing.expectEqual(case.expected, if (registry.figure_source_defaults) |value| value.rtl else @as(?bool, null));
        try std.testing.expect(registry.language_conversion == null);
        const bad = try std.mem.replaceOwned(u8, a, raw, digest[0..], "wrong-registry");
        defer a.free(bad);
        try std.testing.expectError(error.InvalidLanguageConversionProfile, registry.attachLanguageConversion(bad));
        try std.testing.expect(registry.site_rtl == null);
        try std.testing.expect(registry.figure_source_defaults == null);
    }
}

test "Tigrinya thumbnail defaults require the captured namespace and Figure snapshot" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("testdata/ti-figure-defaults/namespace-registry.tsv"));
    defer registry.deinit();
    const raw = @embedFile("testdata/ti-figure-defaults/figure-siteinfo.raw.json");
    const defaults = (try registry.loadCurrentFigureDefaults(raw, true)).?;
    try std.testing.expectEqual(@as(?u32, 250), defaults.default_thumbnail_width);
    try std.testing.expect(!defaults.rtl);
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, false) == null);
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw[0 .. raw.len - 1], true) == null);
    registry.source_sha256[0] ^= 1;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
}

test "Indonesian Figure defaults require exact edition namespace date and digest" {
    var original = try Registry.init(std.testing.allocator, english_test_fixture);
    defer original.deinit();
    var registry = original;
    registry.wiki = "idwiktionary";
    registry.content_language = "id";
    registry.dump_date = "20261001";
    _ = try std.fmt.hexToBytes(&registry.source_sha256, "cffb635401039a36753b9e11d7c101631f238460578c5d6ca6bcabda8c54e082");
    var digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&digest, "9c6c1c15ab73bdc67d818e1d6f6c0d8572518b7cd3e08f6d34f33f7dcde33254");
    try std.testing.expectEqualStrings(Registry.id_current_figure_core, registry.currentFigureDefaultsCore(digest, true).?);
    try std.testing.expect(registry.currentFigureDefaultsCore(digest, false) == null);
    try std.testing.expect(registry.currentFigureDefaultsCore(@as([32]u8, @splat(0)), true) == null);
    registry.dump_date = "20260901";
    try std.testing.expect(registry.currentFigureDefaultsCore(digest, true) == null);
    registry.dump_date = "20261001";
    registry.wiki = "gomwiktionary";
    registry.content_language = "gom";
    try std.testing.expect(registry.currentFigureDefaultsCore(digest, true) == null);
}

test "figure thumbnail defaults consume compact same-response API indices without installation guesses" {
    const a = std.testing.allocator;
    const Case = struct { source: []const u8, expected: ?u32 };
    for ([_]Case{
        .{ .source = "{\"general\":{\"thumblimits\":{\"2\":410,\"0\":135,\"1\":275}},\"defaultoptions\":{\"thumbsize\":2}}", .expected = 410 },
        .{ .source = "{\"general\":{\"thumblimits\":[135,275,410]},\"defaultoptions\":{\"thumbsize\":1}}", .expected = 275 },
        .{ .source = "{\"general\":{\"thumblimits\":[135,275,410]}}", .expected = null },
        .{ .source = "{\"general\":{\"thumblimits\":{\"1\":135,\"4\":275}},\"defaultoptions\":{\"thumbsize\":1}}", .expected = null },
        .{ .source = "{\"general\":{\"thumblimits\":[135,275,410]},\"defaultoptions\":{\"thumbsize\":5}}", .expected = null },
        .{ .source = "{\"general\":{\"thumblimits\":[135,275,410]},\"defaultoptions\":{\"thumbsize\":false}}", .expected = null },
        .{ .source = "{\"general\":{\"thumblimits\":[135,0,410]},\"defaultoptions\":{\"thumbsize\":0}}", .expected = null },
        .{ .source = "{\"general\":{\"thumblimits\":[4294967296]},\"defaultoptions\":{\"thumbsize\":0}}", .expected = null },
    }) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, case.source, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, figureThumbnailWidth(parsed.value));
    }
}

test "figure default capability is cleared on rejected attachment including errors after source direction" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, english_test_fixture); defer registry.deinit();
    const digest = std.fmt.bytesToHex(registry.source_sha256, .lower);
    const good = try std.json.Stringify.valueAlloc(a, .{
        .schema = "wikidict.site-info.v2", .wiki = registry.wiki, .date = registry.dump_date,
        .profile = "general-statistics-and-figure-default-options",
        .content_language = registry.content_language, .namespace_registry_sha256 = digest[0..],
        .query = .{ .general = .{ .wikiid = registry.wiki, .lang = registry.content_language,
            .@"git-hash" = "79b81ba96674efc8a803fc956bc501d347d440d2", .rtl = false,
            .langconversion = false, .thumblimits = [_]u32{ 135, 275, 410 } },
            .defaultoptions = .{ .thumbsize = 1 } },
    }, .{}); defer a.free(good);
    try registry.attachLanguageConversion(good);
    try std.testing.expectEqual(@as(?u32, 275), registry.figure_source_defaults.?.default_thumbnail_width);
    const late_bad = try std.mem.replaceOwned(u8, a, good, "\"langconversion\":false", "\"langconversion\":42"); defer a.free(late_bad);
    try std.testing.expectError(error.InvalidLanguageConversionProfile, registry.attachLanguageConversion(late_bad));
    try std.testing.expect(registry.figure_source_defaults == null);
    try registry.attachLanguageConversion(good);
    const bad_schema = try std.mem.replaceOwned(u8, a, good, "wikidict.site-info.v2", "unreviewed"); defer a.free(bad_schema);
    try std.testing.expectError(error.InvalidLanguageConversionProfile, registry.attachLanguageConversion(bad_schema));
    try std.testing.expect(registry.figure_source_defaults == null);
    try registry.attachLanguageConversion(good);
    const oversized = try a.alloc(u8, 1024 * 1024 + 1); defer a.free(oversized); @memset(oversized, ' ');
    try std.testing.expectError(error.InvalidLanguageConversionProfile, registry.attachLanguageConversion(oversized));
    try std.testing.expect(registry.figure_source_defaults == null);
    const old_profile = try std.mem.replaceOwned(u8, a, good, "general-statistics-and-figure-default-options", "general-and-seven-scribunto-statistics"); defer a.free(old_profile);
    try registry.attachLanguageConversion(old_profile);
    try std.testing.expect(registry.figure_source_defaults != null);
    try std.testing.expect(registry.figure_source_defaults.?.default_thumbnail_width == null);
}

test "captured SR base conversion profile keeps automatic identity unearned and variant core fences strict" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("testdata/sr-sampa-tt/namespace-registry.tsv")); defer registry.deinit();
    const raw = @embedFile("testdata/sr-sampa-tt/namespace-siteinfo.raw.json");
    try registry.attachLanguageConversion(raw);
    const profile = registry.manual_conversion_context orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bundle-base-content-v1", profile.policy);
    try std.testing.expectEqualStrings("sr", profile.base);
    try std.testing.expectEqualStrings("79b81ba96674efc8a803fc956bc501d347d440d2", profile.source_core);
    try std.testing.expectEqualStrings("b3d89e7f4d4b6c32ad78ebdbf96d1be89aa664bef81bd53aeabfaad97bc952cc", profile.source_converter_sha256);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"sr-ec"}), profile.fallbacks);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "sr", "sr-ec", "sr-el" }), profile.separator_variants);
    try std.testing.expect(!profile.automatic_identity and profile.effective_override == null);
    for ([_]struct { before: []const u8, after: []const u8 }{
        .{ .before = "79b81ba96674efc8a803fc956bc501d347d440d2", .after = "0000000000000000000000000000000000000000" },
        .{ .before = "\"code\": \"sr-el\"", .after = "\"code\": \"sr-other\"" },
    }) |edit| {
        const changed = try std.mem.replaceOwned(u8, a, raw, edit.before, edit.after); defer a.free(changed);
        try std.testing.expect(!std.mem.eql(u8, changed, raw));
        try registry.attachLanguageConversion(changed);
        try std.testing.expect(registry.manual_conversion_context == null);
    }
    try registry.attachLanguageConversion(raw);
    const off = try std.mem.replaceOwned(u8, a, raw, "\"langconversion\": true", "\"langconversion\": false"); defer a.free(off);
    try registry.attachLanguageConversion(off); try std.testing.expect(registry.manual_conversion_context == null);
    registry.content_language = "sr-ec";
    try std.testing.expectError(error.InvalidLanguageConversionProfile, registry.attachLanguageConversion(raw));
    try std.testing.expect(registry.manual_conversion_context == null);
}

test "captured ZH manual choices bind exact base variants without automatic conversion authority" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("testdata/zh-manual-choices/namespace-registry.tsv")); defer registry.deinit();
    const raw = @embedFile("testdata/zh-manual-choices/namespace-siteinfo.raw.json");
    try registry.attachLanguageConversion(raw);
    const profile = registry.manual_conversion_context orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bundle-base-content-v1", profile.policy);
    try std.testing.expectEqualStrings("zh", profile.base);
    try std.testing.expectEqualStrings("79b81ba96674efc8a803fc956bc501d347d440d2", profile.source_core);
    try std.testing.expectEqualStrings("6b8e52d8d9b415c91c6a70d34e51f18ef34a34d04551a2fd62e1318f34740558", profile.source_converter_sha256);
    try std.testing.expectEqualStrings("cd13407c3bdb469c51cc5f745a14c5c3b26ba294498b8e3c7d97e10db228959e", profile.siteinfo_sha256);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "zh-hans", "zh-hant" }), profile.fallbacks);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "zh", "zh-hans", "zh-Hans", "zh-hant", "zh-Hant" }), profile.separator_variants);
    try std.testing.expect(!profile.automatic_identity and profile.effective_override == null and !profile.source_citation_ascii_numbers);
    for ([_]struct { before: []const u8, after: []const u8 }{
        .{ .before = "79b81ba96674efc8a803fc956bc501d347d440d2", .after = "0000000000000000000000000000000000000000" },
        .{ .before = "\"code\": \"zh-hant\"", .after = "\"code\": \"zh-tw\"" },
        .{ .before = "\"langconversion\": true", .after = "\"langconversion\": false" },
    }) |edit| {
        const changed = try std.mem.replaceOwned(u8, a, raw, edit.before, edit.after); defer a.free(changed);
        try std.testing.expect(!std.mem.eql(u8, changed, raw));
        try registry.attachLanguageConversion(changed);
        try std.testing.expect(registry.manual_conversion_context == null);
    }
}

test "static title default is a pinned converter source capability distinct from body fallback" {
    const a = std.testing.allocator;
    for ([_]struct { namespace: []const u8, site: []const u8, base: []const u8 }{
        .{ .namespace = @embedFile("testdata/sr-sampa-tt/namespace-registry.tsv"), .site = @embedFile("testdata/sr-sampa-tt/namespace-siteinfo.raw.json"), .base = "sr" },
        .{ .namespace = @embedFile("testdata/zh-manual-choices/namespace-registry.tsv"), .site = @embedFile("testdata/zh-manual-choices/namespace-siteinfo.raw.json"), .base = "zh" },
    }) |title_case_data| {
        var ns = try Registry.init(a, title_case_data.namespace); defer ns.deinit();
        try ns.attachLanguageConversion(title_case_data.site);
        const profile = ns.manual_conversion_context orelse return error.TestUnexpectedResult;
        const selected = profile.static_default_variant orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(title_case_data.base, selected);
        try std.testing.expect(profile.fallbacks.len > 0 and !std.mem.eql(u8, profile.fallbacks[0], selected));
        try std.testing.expect(!profile.automatic_identity and profile.effective_override == null);
        const foreign = try std.mem.replaceOwned(u8, a, title_case_data.site, "79b81ba96674efc8a803fc956bc501d347d440d2", "0000000000000000000000000000000000000000"); defer a.free(foreign);
        try ns.attachLanguageConversion(foreign);
        try std.testing.expect(ns.manual_conversion_context == null);
    }
}

test "caption disclosure registry identity preserves exact dated BEW and MK scope" {
    var registry = try Registry.init(std.testing.allocator, french_test_fixture);
    defer registry.deinit();
    registry.wiki = "bewwiktionary";
    registry.dump_date = "20261001";
    registry.content_language = "bew";
    _ = try std.fmt.hexToBytes(&registry.source_sha256,
        "5f5568e8f33905dfaf58a1c3dcc8692d7b73e65d9d0240f4333f0ebb60193d48");
    try std.testing.expect(registry.datedBewCaptionDisclosure());
    try std.testing.expect(!registry.datedMkCaptionDisclosure());
    registry.source_sha256[0] ^= 1;
    try std.testing.expect(!registry.datedBewCaptionDisclosure());
    registry.source_sha256[0] ^= 1;
    registry.dump_date = "20261002";
    try std.testing.expect(!registry.datedBewCaptionDisclosure());
    registry.dump_date = "20261001"; registry.content_language = "fr";
    try std.testing.expect(!registry.datedBewCaptionDisclosure());
    registry.content_language = "bew"; registry.wiki = "mkwiktionary";
    try std.testing.expect(!registry.datedBewCaptionDisclosure());
    try std.testing.expect(!registry.datedMkCaptionDisclosure());
    registry.content_language = "mk";
    try std.testing.expect(registry.datedMkCaptionDisclosure());
}


test "Aromanian Figure defaults bind rup language dated namespace and exact observation" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("testdata/roa-figure-defaults/namespace-registry.tsv"));
    defer registry.deinit();
    const raw = @embedFile("testdata/roa-figure-defaults/figure-siteinfo.raw.json");
    const defaults = (try registry.loadCurrentFigureDefaults(raw, true)).?;
    try std.testing.expectEqual(@as(?u32, 250), defaults.default_thumbnail_width);
    try std.testing.expect(!defaults.rtl);
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, false) == null);
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw[0 .. raw.len - 1], true) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    registry.content_language = "roa_rup";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.content_language = "rup";
    registry.dump_date = "20260901";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.dump_date = "20261001";
    registry.wiki = "tiwiktionary";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.wiki = "roa_rupwiktionary";
    registry.source_sha256[0] ^= 1;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
}


test "Fijian Figure defaults retain exact current core and authenticated preference" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("testdata/fj-figure-defaults/namespace-registry.tsv"));
    defer registry.deinit();
    const raw = @embedFile("testdata/fj-figure-defaults/figure-siteinfo.raw.json");
    try registry.attachLanguageConversion(raw);
    const conversion_before = registry.literal_link_titles;
    const manual_before = registry.manual_conversion_context;
    try std.testing.expect(registry.figure_source_defaults == null);
    const actual = try registry.loadCurrentFigureDefaults(raw, true);
    std.debug.print("FJ_DEFAULTS_OBSERVED selected={any} namespace={s} defaults_bytes={d}\n", .{
        actual != null, std.fmt.bytesToHex(registry.source_sha256, .lower), raw.len });
    try std.testing.expect(actual != null);
    const defaults = actual.?;
    try std.testing.expect(!defaults.rtl);
    try std.testing.expectEqual(@as(?u32, 250), defaults.default_thumbnail_width);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const core = registry.currentFigureDefaultsCore(digest, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("d982e4b2e593940227678d8197e09fd708ef09b4", core);
    try std.testing.expect(!std.mem.eql(u8, core, Registry.id_current_figure_core));
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, false) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    try std.testing.expectEqual(conversion_before, registry.literal_link_titles);
    try std.testing.expectEqual(manual_before, registry.manual_conversion_context);
}

test "Fijian Figure defaults refuse changed source namespace edition date and core" {
    const a = std.testing.allocator;
    var registry = try Registry.init(a, @embedFile("testdata/fj-figure-defaults/namespace-registry.tsv"));
    defer registry.deinit();
    const raw = @embedFile("testdata/fj-figure-defaults/figure-siteinfo.raw.json");
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw[0 .. raw.len - 1], true) == null);
    const changed_core = try std.mem.replaceOwned(u8, a, raw,
        "d982e4b2e593940227678d8197e09fd708ef09b4", Registry.id_current_figure_core);
    defer a.free(changed_core);
    try std.testing.expect(!std.mem.eql(u8, raw, changed_core));
    try std.testing.expect(try registry.loadCurrentFigureDefaults(changed_core, true) == null);
    registry.wiki = "idwiktionary";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.wiki = "fjwiktionary"; registry.content_language = "id";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.content_language = "fj"; registry.dump_date = "20260901";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.dump_date = "20261001"; registry.source_sha256[0] ^= 1;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    try std.testing.expect(registry.manual_conversion_context == null);
}

test "Manx current Figure defaults bind exact role and refuse cross-source inputs" {
    const a = std.testing.allocator;
    const raw = @embedFile("testdata/gv-figure-defaults/figure-siteinfo.raw.json");
    var registry = try Registry.init(a, @embedFile("testdata/gv-figure-defaults/namespace-registry.tsv"));
    defer registry.deinit();

    try registry.attachLanguageConversion(raw);
    const literal_before = registry.literal_link_titles;
    try std.testing.expect(registry.manual_conversion_context == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    const loaded = (try registry.loadCurrentFigureDefaults(raw, true)) orelse return error.MissingManxFigureDefaults;
    try std.testing.expectEqual(@as(?u32, 250), loaded.default_thumbnail_width);
    try std.testing.expect(!loaded.rtl);
    try std.testing.expectEqual(literal_before, registry.literal_link_titles);
    try std.testing.expect(registry.figure_source_defaults == null);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    try std.testing.expectEqualStrings(Registry.gv_current_figure_core,
        registry.currentFigureDefaultsCore(digest, true) orelse return error.MissingManxFigureDefaults);

    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, false) == null);
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw[0 .. raw.len - 1], true) == null);
    try std.testing.expect(try registry.loadCurrentFigureDefaults(
        @embedFile("testdata/fj-figure-defaults/figure-siteinfo.raw.json"), true) == null);
    var other = try Registry.init(a, @embedFile("testdata/fj-figure-defaults/namespace-registry.tsv"));
    defer other.deinit();
    try std.testing.expect(try other.loadCurrentFigureDefaults(raw, true) == null);
    registry.wiki = "fjwiktionary";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.wiki = "gvwiktionary";
    registry.content_language = "ga";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.content_language = "gv";
    registry.dump_date = "20260901";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.dump_date = "20261001";
    registry.source_sha256[0] ^= 1;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
}

test "WMF9 admits only Figure defaults from the matching site and profile" {
    const a = std.testing.allocator;
    var ns = try Registry.init(a, english_test_fixture);
    defer ns.deinit();
    const digest = std.fmt.bytesToHex(ns.source_sha256, .lower);
    const raw = try std.json.Stringify.valueAlloc(a, .{
        .schema = "wikidict.site-info.v2", .wiki = ns.wiki, .date = ns.dump_date,
        .content_language = ns.content_language, .namespace_registry_sha256 = digest[0..],
        .raw_response_sha256 = "d48b3f583a1962a2dbf4537db29ec4f4659ffc43d3ca61ae204d83934432a26b",
        .profile = "general-statistics-and-figure-default-options",
        .query = .{
            .general = .{ .wikiid = ns.wiki, .lang = ns.content_language, .@"git-hash" = Registry.wmf9_siteinfo_core,
                .generator = Registry.wmf9_generator, .server = "//en.wiktionary.org", .case = "case-sensitive",
                .rtl = false, .thumblimits = .{ 180, 250, 400 } },
            .statistics = .{ .pages = 1 }, .defaultoptions = .{ .thumbsize = 1 },
        },
    }, .{});
    defer a.free(raw);
    try ns.attachLanguageConversion(raw);
    try std.testing.expectEqual(@as(?u32, 250), ns.figure_source_defaults.?.default_thumbnail_width);
    for ([_][2][]const u8{
        .{ "general-statistics-and-figure-default-options", "general-and-seven-scribunto-statistics" },
        .{ "en.wiktionary.org", "pi.wiktionary.org" },
        .{ "wmf.9", "wmf.8" },
        .{ "defaultoptions", "other" },
        .{ "statistics\"", "extra\"" },
    }) |change| {
        const changed = try std.mem.replaceOwned(u8, a, raw, change[0], change[1]);
        defer a.free(changed);
        try ns.attachLanguageConversion(changed);
        try std.testing.expect(ns.figure_source_defaults == null);
    }
}
