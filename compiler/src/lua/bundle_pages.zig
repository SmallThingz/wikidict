//! Raw page/template/module source provider for the build-only LLVM bundle worker.
const std = @import("std");
const A = std.mem.Allocator;
const lua_program = @import("lua_program");
const protocol = @import("bundle_protocol.zig");
const xml_decode = @import("shared_xml_decode");
const preprocess = @import("lua_wikitext_preprocess");
const wikimedia_dump = @import("wikimedia_dump");
const magic_words = lua_program.namespace_registry.magic_words;
const language_names_lib = @import("language_names.zig");
const date_numbering_lib = @import("date_numbering.zig");
const site_info_lib = @import("site_info.zig");
const parser_function_facts = @import("parser_function_facts.zig");
const page_language = @import("page_language");
const page_redirects_lib = lua_program.namespace_registry.page_redirects;
const ExternalData = lua_program.WikitextProvider.ExternalData;
const CategoryStats = lua_program.WikitextProvider.CategoryStats;
const InterfaceMessage = lua_program.WikitextProvider.InterfaceMessage;
const FileMetadata = lua_program.WikitextProvider.FileMetadata;
const InterwikiRow = lua_program.WikitextProvider.InterwikiRow;
const WikibaseEntityText = lua_program.WikitextProvider.WikibaseEntityText;
const WikibaseEntity = lua_program.WikitextProvider.WikibaseEntity;
const WikibaseEntityCache = lua_program.WikibaseEntityCache;
const WikibaseTerm = lua_program.WikitextProvider.WikibaseTerm;
const WikibaseEntityTerms = lua_program.WikitextProvider.WikibaseEntityTerms;
const TransclusionBody = lua_program.WikitextProvider.TransclusionBody;
const PackedCategoryTree = @import("packed_category_tree.zig");
const CategoryTreeScope = lua_program.WikitextProvider.CategoryTreeScope;

const InterfaceMessageEntry = lua_program.namespace_registry.interface_messages.Entry;
const StructuredEntityRow = struct { requested_id: []const u8, canonical_id: []const u8, source: ?[]const u8 };
const WikibasePageLinks = std.AutoHashMapUnmanaged(u64, ?[]const u8);

fn parseWikibasePageLinks(a: A, source: []const u8) !WikibasePageLinks {
    var lines = std.mem.splitScalar(u8, source, '\n');
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidWikibasePageLinkSnapshot, "# wikidict-wikibase-page-links-v1\tpartial")) return error.InvalidWikibasePageLinkSnapshot;
    var entries: WikibasePageLinks = .empty;
    errdefer entries.deinit(a);
    var previous: u64 = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# end\t")) {
            const raw_count = line[6..];
            if (raw_count.len == 0 or (raw_count.len > 1 and raw_count[0] == '0')) return error.InvalidWikibasePageLinkSnapshot;
            for (raw_count) |c| if (!std.ascii.isDigit(c)) return error.InvalidWikibasePageLinkSnapshot;
            const count = std.fmt.parseInt(usize, raw_count, 10) catch return error.InvalidWikibasePageLinkSnapshot;
            if (count != entries.count() or !std.mem.eql(u8, lines.next() orelse return error.InvalidWikibasePageLinkSnapshot, "") or lines.next() != null) return error.InvalidWikibasePageLinkSnapshot;
            return entries;
        }
        var fields = std.mem.splitScalar(u8, line, '\t');
        const raw_page_id = fields.next() orelse return error.InvalidWikibasePageLinkSnapshot;
        const entity_id = fields.next() orelse return error.InvalidWikibasePageLinkSnapshot;
        if (fields.next() != null or !validEntityDigits(raw_page_id)) return error.InvalidWikibasePageLinkSnapshot;
        const page_id = std.fmt.parseInt(u64, raw_page_id, 10) catch return error.InvalidWikibasePageLinkSnapshot;
        if (page_id <= previous) return error.InvalidWikibasePageLinkSnapshot;
        const absent = std.mem.eql(u8, entity_id, "-");
        if (!absent) {
            if (!validEntityId(entity_id) or entity_id[0] != 'Q') return error.InvalidWikibasePageLinkSnapshot;
            const number = std.fmt.parseInt(u32, entity_id[1..], 10) catch return error.InvalidWikibasePageLinkSnapshot;
            if (number > 2_147_483_647) return error.InvalidWikibasePageLinkSnapshot;
        }
        try entries.put(a, page_id, if (absent) null else entity_id);
        previous = page_id;
    }
    return error.InvalidWikibasePageLinkSnapshot;
}

fn validLanguageCode(code: []const u8) bool {
    if (code.len == 0) return false;
    for (code) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

fn validEntityDigits(digits: []const u8) bool {
    if (digits.len == 0 or digits[0] == '0') return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn validEntityId(id: []const u8) bool {
    if (id.len < 2) return false;
    if (id[0] != 'Q' and id[0] != 'P' and id[0] != 'L') return false;
    if (std.mem.indexOfScalar(u8, id, '-')) |dash| {
        return id[0] == 'L' and dash + 2 < id.len and validEntityDigits(id[1..dash]) and
            (id[dash + 1] == 'F' or id[dash + 1] == 'S') and validEntityDigits(id[dash + 2 ..]);
    }
    return validEntityDigits(id[1..]);
}

fn structuredEntityRow(line: []const u8) !StructuredEntityRow {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const id = fields.next() orelse return error.InvalidWikibaseEntitySnapshot;
    const state = fields.next() orelse return error.InvalidWikibaseEntitySnapshot;
    const canonical = fields.next() orelse return error.InvalidWikibaseEntitySnapshot;
    const source = fields.next() orelse return error.InvalidWikibaseEntitySnapshot;
    if (fields.next() != null or !validEntityId(id) or source.len > 16 * 1024 * 1024) return error.InvalidWikibaseEntitySnapshot;
    if (std.mem.eql(u8, state, "M")) {
        if (canonical.len != 0 or source.len != 0) return error.InvalidWikibaseEntitySnapshot;
        return .{ .requested_id = id, .canonical_id = canonical, .source = null };
    }
    if (!std.mem.eql(u8, state, "E") or !validEntityId(canonical) or source.len == 0) return error.InvalidWikibaseEntitySnapshot;
    return .{ .requested_id = id, .canonical_id = canonical, .source = source };
}

fn validateEntityPayload(value: std.json.Value, canonical: []const u8) !void {
    if (value != .object) return error.InvalidWikibaseEntitySnapshot;
    const id = value.object.get("id") orelse return error.InvalidWikibaseEntitySnapshot;
    const version = value.object.get("schemaVersion") orelse return error.InvalidWikibaseEntitySnapshot;
    const kind = value.object.get("type") orelse return error.InvalidWikibaseEntitySnapshot;
    if (id != .string or !std.mem.eql(u8, id.string, canonical) or version != .integer or version.integer != 2 or kind != .string) return error.InvalidWikibaseEntitySnapshot;
    const expected_kind: []const u8 = if (std.mem.indexOfScalar(u8, canonical, '-')) |dash|
        (if (canonical[dash + 1] == 'F') "form" else "sense")
    else switch (canonical[0]) {
        'Q' => "item",
        'P' => "property",
        else => "lexeme",
    };
    if (!std.mem.eql(u8, kind.string, expected_kind)) return error.InvalidWikibaseEntitySnapshot;
    inline for (.{ "claims", "lemmas", "labels", "descriptions", "sitelinks", "representations", "glosses" }) |name| {
        if (value.object.get(name)) |field| if (field != .object) return error.InvalidWikibaseEntitySnapshot;
    }
    inline for (.{ "forms", "senses", "grammaticalFeatures" }) |name| {
        if (value.object.get(name)) |field| if (field != .array) return error.InvalidWikibaseEntitySnapshot;
    }
    if (value.object.get("claims")) |claims| {
        var properties = claims.object.iterator();
        while (properties.next()) |entry| {
            if (entry.value_ptr.* != .array) return error.InvalidWikibaseEntitySnapshot;
            for (entry.value_ptr.array.items) |statement| if (statement != .object) return error.InvalidWikibaseEntitySnapshot;
        }
    }
}

fn capturedTerm(a: A, value: std.json.Value) !?WikibaseTerm {
    if (value == .null) return null;
    if (value != .object or value.object.count() < 2 or value.object.count() > 3) return error.InvalidWikibaseEntityTermSnapshot;
    const text = value.object.get("value") orelse return error.InvalidWikibaseEntityTermSnapshot;
    const language = value.object.get("language") orelse return error.InvalidWikibaseEntityTermSnapshot;
    const source_language = value.object.get("source-language");
    if (text != .string or language != .string or !validLanguageCode(language.string)) return error.InvalidWikibaseEntityTermSnapshot;
    if (value.object.count() == 3 and source_language == null) return error.InvalidWikibaseEntityTermSnapshot;
    if (source_language) |source| if (source != .string or !validLanguageCode(source.string)) return error.InvalidWikibaseEntityTermSnapshot;
    return .{ .value = try a.dupe(u8, text.string), .language = try a.dupe(u8, language.string), .source_language = if (source_language) |source| try a.dupe(u8, source.string) else null };
}

fn messageLookupKey(a: A, language: []const u8, raw: []const u8) ![]u8 {
    return lua_program.namespace_registry.interface_messages.lookupKeyAlloc(a, language, raw);
}
pub const CorpusPage = struct { title: []const u8, source: wikimedia_dump.PageSource, page_id: u64, revision_id: u64, revision_timestamp: []const u8, revision_user: []const u8, content_model: []const u8, ns: u32, ordinal: usize, source_needs_decode: bool, redirect: ?[]const u8 = null, revision_size: ?u64 = null };
fn packCorpusPageRef(line_offset: usize, ordinal: usize) !u64 {
    return wikimedia_dump.packPageRowRef(line_offset, ordinal);
}

fn corpusPageRefOffset(value: u64) usize {
    return wikimedia_dump.pageRowRefOffset(value);
}

fn corpusPageRefOrdinal(value: u64) usize {
    return wikimedia_dump.pageRowRefOrdinal(value);
}

const max_transclusion_cache_bytes: usize = 64 * 1024 * 1024;
const max_transclusion_cache_entries: usize = 65_536;
const max_transclusion_cache_entry_bytes: usize = 1024 * 1024;
const max_source_cache_bytes: usize = 64 * 1024 * 1024;
const max_source_cache_entries: usize = 4096;
const max_source_cache_entry_bytes: usize = 1024 * 1024;

const SourceCacheEntry = struct {
    page_id: u64,
    revision_id: u64,
    bytes: []u8,
    stamp: u64,
};

const Mapped = struct {
    bytes: []align(std.heap.page_size_min) const u8,

    fn deinit(self: *Mapped) void {
        if (self.bytes.len != 0) std.posix.munmap(self.bytes);
        self.bytes = &.{};
    }
};

pub const Provider = struct {
    io: std.Io,
    a: A,
    root: []const u8,
    namespace_catalog: *const lua_program.namespace_registry.Registry,
    // Keep only title -> page-index row references resident. The TSV mmap owns
    // all strings and full metadata is parsed lazily on lookup.
    corpus_pages: std.StringHashMapUnmanaged(u64) = .empty,
    corpus_pages_storage: ?Mapped = null,
    corpus_title_index_storage: ?Mapped = null,
    corpus_title_index: ?wikimedia_dump.PageTitleIndex = null,
    corpus_page_index_kind: wikimedia_dump.PageIndexKind = .raw_xml,
    dump_reader: ?wikimedia_dump.SourceReader = null,
    template_source: ?wikimedia_dump.TemplateSource = null,
    // The ordinal identifies an immutable index row for this Provider lifetime.
    source_cache: std.AutoHashMapUnmanaged(u64, SourceCacheEntry) = .empty,
    source_cache_limit_bytes: usize = max_source_cache_bytes,
    source_cache_bytes: usize = 0,
    source_cache_clock: u64 = 0,
    source_cache_hits: u64 = 0,
    source_cache_misses: u64 = 0,
    source_cache_admits: u64 = 0,
    source_cache_evicts: u64 = 0,
    member_cache_hits: u64 = 0,
    member_cache_misses: u64 = 0,
    member_decoded_bytes: u64 = 0,
    transclusion_body_cache: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    transclusion_body_cache_bytes: usize = 0,
    transclusion_seen: []usize = &.{},
    transclusion_redirects: std.StringHashMapUnmanaged([]const u8) = .empty,
    transclusion_redirects_storage: ?Mapped = null,
    page_redirects_storage: ?Mapped = null,
    page_redirects: ?page_redirects_lib.Snapshot = null,
    external_data: std.StringHashMapUnmanaged(?ExternalData) = .empty,
    external_data_storage: ?Mapped = null,
    external_data_available: bool = false,
    site_info: ?site_info_lib.Snapshot = null,
    site_statistics_format: ?site_info_lib.FormattedStatistics = null,
    category_stats: std.StringHashMapUnmanaged(CategoryStats) = .empty,
    category_stats_storage: ?Mapped = null,
    category_stats_available: bool = false,
    packed_category_keys: ?std.heap.ArenaAllocator = null,
    category_statistics_format: ?site_info_lib.CategoryFormattedStatistics = null,
    interface_messages: std.StringHashMapUnmanaged(InterfaceMessageEntry) = .empty,
    interface_messages_storage: ?Mapped = null,
    interface_messages_available: bool = false,
    packed_tree: ?PackedCategoryTree = null,
    category_tree_ranges: std.StringHashMapUnmanaged([]const u8) = .empty,
    category_tree_storage: ?Mapped = null,
    category_tree_available: bool = false,
    file_metadata: std.StringHashMapUnmanaged(FileMetadata) = .empty,
    file_metadata_available: bool = false,
    interwiki_rows: std.ArrayList(InterwikiRow) = .empty,
    interwiki_available: bool = false,
    wikibase_sitelinks: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .empty,
    wikibase_sitelinks_storage: ?Mapped = null,
    wikibase_sitelinks_available: bool = false,
    wikibase_entity_text: std.StringHashMapUnmanaged(WikibaseEntityText) = .empty,
    wikibase_entity_text_storage: ?Mapped = null,
    wikibase_entity_text_available: bool = false,
    wikibase_page_links: WikibasePageLinks = .empty,
    wikibase_page_links_storage: ?Mapped = null,
    wikibase_entities: std.StringHashMapUnmanaged(StructuredEntityRow) = .empty,
    wikibase_entities_storage: ?Mapped = null,
    wikibase_entities_arena: ?std.heap.ArenaAllocator = null,
    wikibase_entity_cache: ?*WikibaseEntityCache = null,
    wikibase_entity_cache_disabled: bool = false,
    wikibase_entity_terms: std.StringHashMapUnmanaged(WikibaseEntityTerms) = .empty,
    wikibase_entity_terms_storage: ?Mapped = null,
    wikibase_entity_terms_arena: ?std.heap.ArenaAllocator = null,
    language_fallbacks: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    language_fallbacks_storage: ?Mapped = null,
    language_names: ?language_names_lib.Registry = null,
    date_numbering: ?date_numbering_lib.Registry = null,
    language_registry: std.StringHashMapUnmanaged([]const u8) = .empty,
    language_registry_storage: ?Mapped = null,
    language_registry_available: bool = false,
    title_magic_words: ?magic_words.Registry = null,
    parser_function_facts_snapshot: ?parser_function_facts.Snapshot = null,
    page_language_registry: ?page_language.Registry = null,

    pub fn init(io: std.Io, a: A, root: []const u8, namespace_catalog: *const lua_program.namespace_registry.Registry, dump_path: []const u8) !Provider {
        const owned_root = try a.dupe(u8, root);
        var self: Provider = .{ .io = io, .a = a, .root = owned_root, .namespace_catalog = namespace_catalog };
        errdefer self.deinit();
        try self.loadCorpusPages(dump_path);
        try self.loadTransclusionRedirects();
        try self.loadPageRedirects();
        try self.loadExternalData();
        try self.loadSiteInfo();
        try self.loadCategoryStats();
        try self.loadCategoryStatisticsFormat();
        try self.loadInterfaceMessages();
        try self.loadCategoryTree();
        try self.loadFileMetadata();
        try self.loadInterwikiMap();
        try self.loadWikibaseSitelinks();
        try self.loadWikibaseEntityText();
        try self.loadWikibasePageLinks();
        try self.loadWikibaseEntities();
        try self.loadWikibaseEntityTerms();
        try self.loadLanguageFallbacks();
        try self.loadLanguageNames();
        try self.loadDateNumbering();
        try self.loadLanguageRegistry();
        try self.loadTitleMagicWords();
        try self.loadParserFunctionFacts();
        return self;
    }

    pub fn deinit(self: *Provider) void {
        lua_program.work_stats.logLine("provider source cache: hits={d} misses={d} admits={d} evicts={d} bytes={d} member_hits={d} member_misses={d} decompressed_bytes={d}\n", .{
            self.source_cache_hits,  self.source_cache_misses, self.source_cache_admits, self.source_cache_evicts,
            self.source_cache_bytes, self.member_cache_hits,   self.member_cache_misses, self.member_decoded_bytes,
        });
        var cached_sources = self.source_cache.valueIterator();
        while (cached_sources.next()) |entry| std.heap.smp_allocator.free(entry.bytes);
        self.source_cache.deinit(std.heap.smp_allocator);
        self.corpus_pages.deinit(self.a);
        if (self.corpus_pages_storage) |*mapped| mapped.deinit();
        if (self.corpus_title_index_storage) |*mapped| mapped.deinit();
        if (self.dump_reader) |*reader| reader.deinit();
        if (self.template_source) |*source| source.deinit();
        var cached = self.transclusion_body_cache.valueIterator();
        while (cached.next()) |body| self.a.free(body.*);
        self.transclusion_body_cache.deinit(self.a);
        self.a.free(self.transclusion_seen);
        var redirect_it = self.transclusion_redirects.iterator();
        while (redirect_it.next()) |entry| {
            self.a.free(entry.key_ptr.*);
            self.a.free(entry.value_ptr.*);
        }
        self.transclusion_redirects.deinit(self.a);
        if (self.transclusion_redirects_storage) |*mapped| mapped.deinit();
        if (self.page_redirects) |*snapshot| snapshot.deinit();
        if (self.page_redirects_storage) |*mapped| mapped.deinit();
        self.external_data.deinit(self.a);
        if (self.external_data_storage) |*mapped| mapped.deinit();
        if (self.site_info) |*snapshot| snapshot.deinit();
        if (self.site_statistics_format) |*snapshot| snapshot.deinit();
        if (self.category_statistics_format) |*snapshot| snapshot.deinit();
        self.category_stats.deinit(self.a);
        if (self.packed_category_keys) |*arena| arena.deinit();
        if (self.category_stats_storage) |*mapped| mapped.deinit();
        var message_keys = self.interface_messages.keyIterator();
        while (message_keys.next()) |key| self.a.free(key.*);
        self.interface_messages.deinit(self.a);
        if (self.interface_messages_storage) |*mapped| mapped.deinit();
        if (self.packed_tree) |*tree| tree.deinit();
        self.category_tree_ranges.deinit(self.a);
        if (self.category_tree_storage) |*mapped| mapped.deinit();
        var files = self.file_metadata.iterator();
        while (files.next()) |entry| {
            self.a.free(entry.key_ptr.*);
            if (entry.value_ptr.canonical_title) |title| self.a.free(title);
        }
        self.file_metadata.deinit(self.a);
        for (self.interwiki_rows.items) |row| {
            self.a.free((row.prefix));
            self.a.free((row.url));
        }
        self.interwiki_rows.deinit(self.a);
        var sitelinks = self.wikibase_sitelinks.valueIterator();
        while (sitelinks.next()) |site_map| site_map.deinit(self.a);
        self.wikibase_sitelinks.deinit(self.a);
        if (self.wikibase_sitelinks_storage) |*mapped| mapped.deinit();
        self.wikibase_entity_text.deinit(self.a);
        self.wikibase_page_links.deinit(self.a);
        if (self.wikibase_page_links_storage) |*mapped| mapped.deinit();
        if (self.wikibase_entity_text_storage) |*mapped| mapped.deinit();
        if (self.wikibase_entity_cache) |cache| {
            lua_program.work_stats.logLine("wikibase parsed cache: entries={d} requested_bytes={d} peak_requested_bytes={d} budget={d} hits={d} misses={d} capacity_bypasses={d} allocation_bypasses={d} parse_bypasses={d} validation_bypasses={d}\n", .{
                cache.entry_count,    cache.budget.used,         cache.budget.peak,       cache.budget.limit,
                cache.hits,           cache.misses,              cache.capacity_bypasses, cache.allocation_bypasses,
                cache.parse_bypasses, cache.validation_bypasses,
            });
            cache.destroy();
        }
        self.wikibase_entities.deinit(self.a);
        if (self.wikibase_entities_storage) |*mapped| mapped.deinit();
        if (self.wikibase_entities_arena) |*arena| arena.deinit();
        self.wikibase_entity_terms.deinit(self.a);
        if (self.wikibase_entity_terms_storage) |*mapped| mapped.deinit();
        if (self.wikibase_entity_terms_arena) |*arena| arena.deinit();
        var fallback_lists = self.language_fallbacks.valueIterator();
        while (fallback_lists.next()) |list| self.a.free(list.*);
        self.language_fallbacks.deinit(self.a);
        if (self.language_fallbacks_storage) |*mapped| mapped.deinit();
        if (self.language_names) |*registry| registry.deinit();
        if (self.date_numbering) |*registry| registry.deinit();
        self.language_registry.deinit(self.a);
        if (self.language_registry_storage) |*mapped| mapped.deinit();
        if (self.title_magic_words) |*registry| registry.deinit();
        if (self.parser_function_facts_snapshot) |*facts| facts.deinit();
        if (self.page_language_registry) |*languages| languages.deinit();
        self.a.free(self.root);
        self.root = "";
    }

    pub fn api(self: *Provider) lua_program.WikitextProvider {
        return .{
            .ctx = self,
            .get = get,
            .get_transclusion = getTransclusion,
            .get_transclusion_body = getTransclusionBody,
            .redirect_target = redirectTarget,
            .page_metadata = pageMetadata,
            .stable_page_reads = true,
            .authoritative_page_source = true,
            .exists = exists,
            .external_data = if (self.external_data_available) externalData else null,
            .site_server = if (self.site_info) |snapshot| snapshot.server else null,
            .site_statistics = if (self.site_info) |snapshot| snapshot.statistics else null,
            .site_statistics_formatted = if (self.site_statistics_format) |snapshot| snapshot.values else null,
            .site_script = if (self.site_info) |snapshot| snapshot.script else null,
            .site_article_path = if (self.site_info) |snapshot| snapshot.article_path else null,
            .language_conversion_enabled = if (self.site_info) |snapshot| snapshot.language_conversion_enabled else null,
            .category_stats = if (self.category_stats_available) categoryStats else null,
            .category_statistics_formatted = if (self.category_statistics_format != null) categoryStatisticsFormatted else null,
            .interface_message = if (self.interface_messages_available) interfaceMessage else null,
            .category_tree = if (self.category_tree_available) categoryTree else null,
            .category_tree_scoped = if (self.packed_tree != null) categoryTreeScoped else null,
            .file_metadata = if (self.file_metadata_available) fileMetadata else null,
            .file_path = if (self.parser_function_facts_snapshot != null) filePath else null,
            .page_size = pageSize,
            .page_size_formatted = if (self.parser_function_facts_snapshot != null) pageSizeFormatted else null,
            .interwiki_map = if (self.interwiki_available) interwikiMap else null,
            .stable_interwiki_map = self.interwiki_available,
            .resolve_title_magic = if (self.title_magic_words != null) resolveTitleMagic else null,
            .raw_suffix_profile = if (self.title_magic_words) |words| words.raw_suffix_available else false,
            .resolve_parser_function = if (self.title_magic_words != null and self.title_magic_words.?.expanded_functions) resolveParserFunction else null,
            .wikibase_sitelink = if (self.wikibase_sitelinks_available) wikibaseSitelink else null,
            .wikibase_entity_text = if (self.wikibase_entity_text_available) wikibaseEntityText else null,
            .wikibase_entity = if (self.wikibase_entities_storage != null) wikibaseEntity else null,
            .wikibase_page_entity_id = if (self.wikibase_page_links_storage != null) wikibasePageEntityId else null,
            .wikibase_entity_terms = if (self.wikibase_entity_terms_storage != null) wikibaseEntityTerms else null,
            .language_fallbacks = if (self.language_fallbacks_storage != null) languageFallbacks else null,
            .date_numbering = if (self.date_numbering != null) dateNumbering else null,
            .language_names = if (self.language_names != null) languageNames else null,
            .parser_language_name = if (self.language_names != null) parserLanguageName else null,
            .language_name = if (self.language_names != null) languageName else null,
            .language_direction = if (self.language_names != null) languageDirection else null,
            .language_supported = if (self.language_names != null) languageSupported else null,
            .language_known_tag = if (self.language_registry_available) languageKnownTag else null,
        };
    }

    fn loadSiteInfo(self: *Provider) !void {
        var mapped = (try self.mapOptional("namespace-siteinfo.raw.json")) orelse return;
        defer mapped.deinit();
        self.site_info = try site_info_lib.Snapshot.init(self.a, mapped.bytes, self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language);
        var formatted = (try self.mapOptional("site-statistics-format.json")) orelse return;
        defer formatted.deinit();
        self.site_statistics_format = try site_info_lib.FormattedStatistics.init(self.a, formatted.bytes, mapped.bytes, self.namespace_catalog.source_sha256, self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language);
    }

    fn mapOptional(self: *Provider, name: []const u8) !?Mapped {
        return self.mapOptionalHoldingFile(name, null);
    }

    fn mapOptionalHoldingFile(self: *Provider, name: []const u8, held: ?*?std.Io.File) !?Mapped {
        const path = try std.fs.path.join(self.a, &.{ self.root, name });
        defer self.a.free(path);
        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer if (held == null or held.?.* == null) file.close(self.io);
        const len = std.math.cast(usize, (try file.stat(self.io)).size) orelse return error.FileTooBig;
        if (len == 0) return .{ .bytes = &.{} };
        const bytes = try std.posix.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (held) |slot| slot.* = file;
        return .{ .bytes = bytes };
    }

    fn unescapeFieldAlloc(a: A, raw: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] != '\\' or i + 1 >= raw.len) {
                try out.append(a, raw[i]);
                continue;
            }
            i += 1;
            try out.append(a, switch (raw[i]) {
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                '\\' => '\\',
                else => raw[i],
            });
        }
        return out.toOwnedSlice(a);
    }

    fn loadTransclusionRedirects(self: *Provider) !void {
        var mapped = (try self.mapOptional("transclusion-redirects.tsv")) orelse return;
        errdefer mapped.deinit();
        var entries: std.StringHashMapUnmanaged([]const u8) = .empty;
        errdefer {
            var it = entries.iterator();
            while (it.next()) |entry| {
                self.a.free(entry.key_ptr.*);
                self.a.free(entry.value_ptr.*);
            }
            entries.deinit(self.a);
        }
        const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse
            return error.TransclusionRedirectSnapshotTooLarge;
        try entries.ensureTotalCapacity(self.a, capacity);

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidTransclusionRedirectSnapshot;
            if (tab == 0 or tab + 1 >= line.len or std.mem.indexOfScalarPos(u8, line, tab + 1, '\t') != null)
                return error.InvalidTransclusionRedirectSnapshot;
            const title = try self.namespace_catalog.normalizeTitle(self.a, line[0..tab], 0, .any);
            errdefer self.a.free(title);
            const target = try self.namespace_catalog.normalizeTitle(self.a, line[tab + 1 ..], 0, .any);
            errdefer self.a.free(target);
            const result = try entries.getOrPut(self.a, title);
            if (result.found_existing) return error.DuplicateTransclusionRedirect;
            result.value_ptr.* = target;
        }
        self.transclusion_redirects = entries;
        self.transclusion_redirects_storage = mapped;
    }

    fn transclusionRedirectTarget(self: *const Provider, raw_title: []const u8) !?[]const u8 {
        if (raw_title.len > 4096) return error.InvalidPageTitle;
        const title = try self.namespace_catalog.normalizeTitle(std.heap.smp_allocator, raw_title, 0, .any);
        defer std.heap.smp_allocator.free(title);
        return self.transclusion_redirects.get(title);
    }

    fn loadExternalData(self: *Provider) !void {
        var mapped = (try self.mapOptional("commons-data.tsv")) orelse return;
        errdefer mapped.deinit();
        var entries: std.StringHashMapUnmanaged(?ExternalData) = .empty;
        errdefer entries.deinit(self.a);
        const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse return error.ExternalDataSnapshotTooLarge;
        try entries.ensureTotalCapacity(self.a, capacity);

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        const header = lines.next() orelse return error.InvalidExternalDataSnapshot;
        const explicit_state = std.mem.eql(u8, header, "# wikidict-commons-data-v2");
        if (!explicit_state and !std.mem.eql(u8, header, "# wikidict-commons-data-v1"))
            return error.InvalidExternalDataSnapshot;
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const name = fields.next() orelse return error.InvalidExternalDataSnapshot;
            const state = if (explicit_state) fields.next() orelse return error.InvalidExternalDataSnapshot else "present";
            const content_model = fields.next() orelse return error.InvalidExternalDataSnapshot;
            const source = fields.next() orelse return error.InvalidExternalDataSnapshot;
            if (name.len == 0 or fields.next() != null) return error.InvalidExternalDataSnapshot;
            const entry: ?ExternalData = if (std.mem.eql(u8, state, "missing")) missing: {
                if (content_model.len != 0 or source.len != 0) return error.InvalidExternalDataSnapshot;
                break :missing null;
            } else present: {
                if (!std.mem.eql(u8, state, "present") or content_model.len == 0 or source.len == 0)
                    return error.InvalidExternalDataSnapshot;
                break :present .{ .content_model = content_model, .source = source };
            };
            const result = try entries.getOrPut(self.a, name);
            if (result.found_existing) return error.DuplicateExternalData;
            result.value_ptr.* = entry;
        }
        self.external_data = entries;
        self.external_data_storage = mapped;
        self.external_data_available = true;
    }

    fn loadCategoryStats(self: *Provider) !void {
        var mapped = (try self.mapOptional("category-stats.tsv")) orelse return;
        errdefer mapped.deinit();
        if (std.mem.startsWith(u8, mapped.bytes, "\x1f\x8b")) {
            try self.loadPackedCategoryStats(mapped.bytes);
            mapped.deinit();
            return;
        }
        var entries: std.StringHashMapUnmanaged(CategoryStats) = .empty;
        errdefer entries.deinit(self.a);
        const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse return error.CategoryStatsSnapshotTooLarge;
        try entries.ensureTotalCapacity(self.a, capacity);

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const key = fields.next() orelse return error.InvalidCategoryStatsSnapshot;
            const all = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidCategoryStatsSnapshot, 10);
            const subcats = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidCategoryStatsSnapshot, 10);
            const files = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidCategoryStatsSnapshot, 10);
            if (key.len == 0 or fields.next() != null or subcats > all or files > all - subcats)
                return error.InvalidCategoryStatsSnapshot;
            const result = try entries.getOrPut(self.a, key);
            if (result.found_existing) return error.DuplicateCategoryStats;
            result.value_ptr.* = .{ .all = all, .subcats = subcats, .files = files };
        }
        self.category_stats = entries;
        self.category_stats_storage = mapped;
        self.category_stats_available = true;
    }

    const PackedCategoryStats = struct {
        provider: *Provider,
        keys: std.heap.ArenaAllocator,
        strict: bool,
        domain: std.AutoHashMapUnmanaged(u32, void) = .empty,
        hash: std.crypto.hash.sha2.Sha256 = .init(.{}),

        fn row(ctx: *PackedCategoryStats, line: []const u8, terminated: bool) !void {
            const provider = ctx.provider;
            if (ctx.strict) {
                ctx.hash.update(line);
                if (terminated) ctx.hash.update("\n");
                if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidCategoryStatisticsFormatSnapshot;
            }
            if (line.len == 0 or line[0] == '#') return;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const key = fields.next().?;
            var counts: [3]u32 = undefined;
            for (&counts) |*count| {
                const text = fields.next() orelse return error.InvalidCategoryStatsSnapshot;
                count.* = try std.fmt.parseInt(u32, text, 10);
                if (ctx.strict) _ = try site_info_lib.CategoryFormattedStatistics.decimal(text);
            }
            const all, const subcats, const files = counts;
            if (key.len == 0 or fields.next() != null or subcats > all or files > all - subcats)
                return error.InvalidCategoryStatsSnapshot;
            const entry = try provider.category_stats.getOrPut(provider.a, key);
            if (entry.found_existing) return error.DuplicateCategoryStats;
            entry.key_ptr.* = try ctx.keys.allocator().dupe(u8, key);
            entry.value_ptr.* = .{ .all = all, .subcats = subcats, .files = files };
            if (ctx.strict) {
                for ([_]u32{ all, all - subcats - files, subcats, files }) |count|
                    try ctx.domain.put(provider.a, count, {});
                if (ctx.domain.count() > site_info_lib.max_category_formatted_values)
                    return error.CategoryStatisticsFormatDomainTooLarge;
            }
        }
    };

    fn loadPackedCategoryStats(self: *Provider, bytes: []const u8) !void {
        var formatted = try self.mapOptional("category-statistics-format.json");
        defer if (formatted) |*m| m.deinit();
        var ctx: PackedCategoryStats = .{ .provider = self, .keys = .init(self.a), .strict = formatted != null };
        errdefer ctx.keys.deinit();
        defer ctx.domain.deinit(self.a);
        if (ctx.strict) try ctx.domain.put(self.a, 0, {});
        try self.readPackedRows(bytes, if (ctx.strict) 64 * 1024 * 1024 else 8 * 1024 * 1024 * 1024, 64 * 1024, &ctx);
        if (formatted) |format| {
            var site = (try self.mapOptional("namespace-siteinfo.raw.json")) orelse return error.CategoryStatisticsFormatInputsMissing;
            defer site.deinit();
            self.category_statistics_format = try site_info_lib.CategoryFormattedStatistics.initFromVerifiedDomain(
                self.a, format.bytes, site.bytes, ctx.hash.finalResult(), ctx.domain, self.namespace_catalog.source_sha256,
                self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language,
            );
        }
        self.packed_category_keys = ctx.keys;
        self.category_stats_available = true;
    }

    fn loadCategoryStatisticsFormat(self: *Provider) !void {
        if (self.packed_category_keys != null) return;
        var formatted = (try self.mapOptional("category-statistics-format.json")) orelse return;
        defer formatted.deinit();
        const categories = self.category_stats_storage orelse return error.CategoryStatisticsFormatInputsMissing;
        var site = (try self.mapOptional("namespace-siteinfo.raw.json")) orelse return error.CategoryStatisticsFormatInputsMissing;
        defer site.deinit();
        self.category_statistics_format = try site_info_lib.CategoryFormattedStatistics.init(self.a, formatted.bytes, site.bytes, categories.bytes, self.namespace_catalog.source_sha256, self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language);
    }

    fn loadInterfaceMessages(self: *Provider) !void {
        var mapped = (try self.mapOptional("interface-messages.tsv")) orelse return;
        errdefer mapped.deinit();
        const entries = try lua_program.namespace_registry.interface_messages.parseAlloc(self.a, mapped.bytes, .{
            .wiki = self.namespace_catalog.wiki, .dump_date = self.namespace_catalog.dump_date,
            .content_language = self.namespace_catalog.content_language,
        }, false);
        self.interface_messages = entries;
        self.interface_messages_storage = mapped;
        self.interface_messages_available = true;
    }

    fn loadCategoryTree(self: *Provider) !void {
        var held: ?std.Io.File = null;
        var mapped = (try self.mapOptionalHoldingFile("category-tree.tsv", &held)) orelse return;
        defer if (held) |file| file.close(self.io);
        errdefer mapped.deinit();
        if (std.mem.startsWith(u8, mapped.bytes, "\x1f\x8b")) {
            const path = try std.fs.path.join(self.a, &.{ self.root, "category-tree.tsv" });
            errdefer self.a.free(path);
            self.packed_tree = try PackedCategoryTree.init(self.a, self.io, held.?, path, mapped.bytes);
            held = null;
            self.category_tree_storage = mapped;
            self.category_tree_available = true;
            return;
        }
        var ranges: std.StringHashMapUnmanaged([]const u8) = .empty;
        errdefer ranges.deinit(self.a);
        const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse
            return error.CategoryTreeSnapshotTooLarge;
        try ranges.ensureTotalCapacity(self.a, capacity);

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const row = try PackedCategoryTree.Row.parse(line);
            const result = try ranges.getOrPut(self.a, row.key);
            if (result.found_existing) return error.DuplicateCategoryTree;
            result.value_ptr.* = row.members;
        }
        self.category_tree_ranges = ranges;
        self.category_tree_storage = mapped;
        self.category_tree_available = true;
    }

    fn loadFileMetadata(self: *Provider) !void {
        var mapped = (try self.mapOptional("file-metadata.tsv")) orelse return;
        defer mapped.deinit();
        var entries: std.StringHashMapUnmanaged(FileMetadata) = .empty;
        errdefer {
            var it = entries.iterator();
            while (it.next()) |entry| {
                self.a.free(entry.key_ptr.*);
                if (entry.value_ptr.canonical_title) |title| self.a.free(title);
            }
            entries.deinit(self.a);
        }
        if (std.mem.startsWith(u8, mapped.bytes, "\x1f\x8b")) {
            try self.loadPackedFileMetadata(mapped.bytes, &entries);
        } else {
            const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse
                return error.FileMetadataSnapshotTooLarge;
            try entries.ensureTotalCapacity(self.a, capacity);
            const v2 = std.mem.startsWith(u8, mapped.bytes, "# wikidict-file-metadata-v2\n");
            var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
            while (lines.next()) |line| try self.parseFileMetadataRow(&entries, line, v2);
        }
        self.file_metadata = entries;
        self.file_metadata_available = true;
    }

    fn loadPackedFileMetadata(self: *Provider, bytes: []const u8, entries: *std.StringHashMapUnmanaged(FileMetadata)) !void {
        var ctx: PackedFileMetadata = .{ .provider = self, .entries = entries };
        try self.readPackedRows(bytes, 8 * 1024 * 1024 * 1024, 64 * 1024, &ctx);
    }

    const PackedFileMetadata = struct {
        provider: *Provider,
        entries: *std.StringHashMapUnmanaged(FileMetadata),
        first: bool = true,
        v2: bool = false,

        fn row(ctx: *PackedFileMetadata, line: []const u8, terminated: bool) !void {
            if (ctx.first and terminated) ctx.v2 = std.mem.eql(u8, line, "# wikidict-file-metadata-v2");
            ctx.first = false;
            try ctx.provider.parseFileMetadataRow(ctx.entries, line, ctx.v2);
        }
    };

    fn readPackedRows(self: *Provider, bytes: []const u8, ceiling: u64, row_limit: usize, ctx: anytype) !void {
        const Gzip = @import("figure_raw_gzip");
        var input: std.Io.Reader = .fixed(bytes);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decoder = Gzip.initBounded(&input, &window, ceiling);
        var buffer: [32 * 1024]u8 = undefined;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(self.a);
        while (!decoder.done) {
            const n = try Gzip.readAt(&decoder, &buffer, decoder.offset);
            var rest = buffer[0..n];
            while (rest.len != 0) {
                const newline = std.mem.indexOfScalar(u8, rest, '\n');
                const fragment = rest[0 .. newline orelse rest.len];
                // Packed Figure facts are bounded, including the transient unfinished row.
                if (pending.items.len + fragment.len > row_limit) return error.FileMetadataSnapshotTooLarge;
                if (newline == null or pending.items.len != 0) try pending.appendSlice(self.a, fragment);
                if (newline == null) break;
                const line = if (pending.items.len == 0) fragment else pending.items;
                try ctx.row(line, true);
                pending.clearRetainingCapacity();
                rest = rest[fragment.len + 1 ..];
            }
        }
        if (pending.items.len != 0) try ctx.row(pending.items, false);
    }

    fn parseFileMetadataRow(self: *Provider, entries: *std.StringHashMapUnmanaged(FileMetadata), line: []const u8, v2: bool) !void {
        if (line.len == 0 or line[0] == '#') return;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const title = fields.next() orelse return error.InvalidFileMetadataSnapshot;
        const exists_raw = fields.next() orelse return error.InvalidFileMetadataSnapshot;
        const width = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidFileMetadataSnapshot, 10);
        const height = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidFileMetadataSnapshot, 10);
        if (title.len == 0) return error.InvalidFileMetadataSnapshot;
        const exists_flag = if (std.mem.eql(u8, exists_raw, "1"))
            true
        else if (std.mem.eql(u8, exists_raw, "0"))
            false
        else
            return error.InvalidFileMetadataSnapshot;
        if (!exists_flag and (width != 0 or height != 0)) return error.InvalidFileMetadataSnapshot;
        var media_type: ?FileMetadata.MediaType = null;
        var canonical_title: ?[]const u8 = null;
        errdefer if (canonical_title) |owned| self.a.free(owned);
        if (v2) {
            const media_raw = fields.next() orelse return error.InvalidFileMetadataSnapshot;
            const canonical_raw = fields.next() orelse return error.InvalidFileMetadataSnapshot;
            if (exists_flag) {
                media_type = std.meta.stringToEnum(FileMetadata.MediaType, media_raw) orelse
                    return error.InvalidFileMetadataSnapshot;
                if (canonical_raw.len == 0 or std.mem.eql(u8, canonical_raw, "-"))
                    return error.InvalidFileMetadataSnapshot;
                canonical_title = try self.normalizeFileTitle(self.a, canonical_raw);
                if (!std.mem.eql(u8, canonical_title.?, canonical_raw))
                    return error.InvalidFileMetadataSnapshot;
            } else if (!std.mem.eql(u8, media_raw, "-") or !std.mem.eql(u8, canonical_raw, "-"))
                return error.InvalidFileMetadataSnapshot;
        }
        if (fields.next() != null) return error.InvalidFileMetadataSnapshot;
        const canonical = try self.normalizeFileTitle(self.a, title);
        errdefer self.a.free(canonical);
        const result = try entries.getOrPut(self.a, canonical);
        if (result.found_existing) return error.DuplicateFileMetadata;
        result.value_ptr.* = .{
            .exists = exists_flag,
            .width = width,
            .height = height,
            .media_type = media_type,
            .canonical_title = canonical_title,
        };
    }

    fn loadInterwikiMap(self: *Provider) !void {
        var mapped = (try self.mapOptional("interwiki-map.tsv")) orelse return;
        defer mapped.deinit();
        self.interwiki_available = true;
        try self.interwiki_rows.ensureTotalCapacity(self.a, std.mem.count(u8, mapped.bytes, "\n"));
        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const prefix_raw = fields.next() orelse continue;
            const local_raw = fields.next() orelse continue;
            const current_raw = fields.next() orelse continue;
            const protocol_raw = fields.next() orelse continue;
            const transcludable_raw = fields.next() orelse continue;
            const url_raw = fields.next() orelse continue;
            // Presentation metadata may append one interlanguage identity bit.
            // Lua's public InterwikiRow fields remain the original six-column API.
            const interlanguage_raw = fields.next();
            if (fields.next() != null) return error.InvalidInterwikiSnapshot;
            if (interlanguage_raw) |value| {
                if (!std.mem.eql(u8, value, "0") and !std.mem.eql(u8, value, "1")) return error.InvalidInterwikiSnapshot;
            }
            const prefix = try unescapeFieldAlloc(self.a, prefix_raw);
            errdefer self.a.free(prefix);
            const url = try unescapeFieldAlloc(self.a, url_raw);
            errdefer self.a.free(url);
            try self.interwiki_rows.append(self.a, .{
                .prefix = prefix,
                .url = url,
                .is_local = std.mem.eql(u8, local_raw, "1"),
                .is_current_wiki = std.mem.eql(u8, current_raw, "1"),
                .is_protocol_relative = std.mem.eql(u8, protocol_raw, "1"),
                .is_transcludable = std.mem.eql(u8, transcludable_raw, "1"),
            });
        }
    }

    fn loadWikibaseSitelinks(self: *Provider) !void {
        var mapped = (try self.mapOptional("wikibase-sitelinks.tsv")) orelse return;
        errdefer mapped.deinit();
        var entities: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .empty;
        errdefer {
            var values = entities.valueIterator();
            while (values.next()) |site_map| site_map.deinit(self.a);
            entities.deinit(self.a);
        }

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const first_tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidWikibaseSitelinkSnapshot;
            const second_tab = std.mem.indexOfScalarPos(u8, line, first_tab + 1, '\t') orelse return error.InvalidWikibaseSitelinkSnapshot;
            if (std.mem.indexOfScalarPos(u8, line, second_tab + 1, '\t') != null)
                return error.InvalidWikibaseSitelinkSnapshot;
            const entity_id = line[0..first_tab];
            const global_site_id = line[first_tab + 1 .. second_tab];
            const title = line[second_tab + 1 ..];
            if (entity_id.len == 0 or global_site_id.len == 0) return error.InvalidWikibaseSitelinkSnapshot;
            if (std.mem.eql(u8, global_site_id, "*") and title.len != 0)
                return error.InvalidWikibaseSitelinkSnapshot;

            const entity = try entities.getOrPut(self.a, entity_id);
            if (!entity.found_existing) entity.value_ptr.* = .empty;
            const site = try entity.value_ptr.getOrPut(self.a, global_site_id);
            if (site.found_existing) return error.DuplicateWikibaseSitelink;
            site.value_ptr.* = title;
        }
        self.wikibase_sitelinks = entities;
        self.wikibase_sitelinks_storage = mapped;
        self.wikibase_sitelinks_available = true;
    }

    fn loadWikibaseEntityText(self: *Provider) !void {
        var mapped = (try self.mapOptional("wikibase-entity-text.tsv")) orelse return;
        errdefer mapped.deinit();
        var entries: std.StringHashMapUnmanaged(WikibaseEntityText) = .empty;
        errdefer entries.deinit(self.a);
        const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse
            return error.WikibaseEntityTextSnapshotTooLarge;
        try entries.ensureTotalCapacity(self.a, capacity);

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            const first_tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidWikibaseEntityTextSnapshot;
            const second_tab = std.mem.indexOfScalarPos(u8, line, first_tab + 1, '\t') orelse
                return error.InvalidWikibaseEntityTextSnapshot;
            if (std.mem.indexOfScalarPos(u8, line, second_tab + 1, '\t') != null)
                return error.InvalidWikibaseEntityTextSnapshot;
            const entity_id = line[0..first_tab];
            const label = line[first_tab + 1 .. second_tab];
            const description = line[second_tab + 1 ..];
            if (entity_id.len == 0) return error.InvalidWikibaseEntityTextSnapshot;
            const result = try entries.getOrPut(self.a, entity_id);
            if (result.found_existing) return error.DuplicateWikibaseEntityText;
            result.value_ptr.* = .{
                .label = if (label.len == 0) null else label,
                .description = if (description.len == 0) null else description,
            };
        }
        self.wikibase_entity_text = entries;
        self.wikibase_entity_text_storage = mapped;
        self.wikibase_entity_text_available = true;
    }

    const structured_snapshot_records = 32_768;
    const structured_snapshot_bytes = 512 * 1024 * 1024;
    const structured_snapshot_row_bytes = 16 * 1024 * 1024 + 256;

    fn structuredHeader(self: *const Provider, index: usize, line: []const u8, terms: bool) !void {
        const prefix = [_][]const u8{ "", "# wiki=", "# date=", "# content-language=", "# repository=", "# profile=" };
        const expected = [_][]const u8{
            if (terms) "# wikidict-wikibase-entity-terms-v1" else "# wikidict-wikibase-entities-v1",
            self.namespace_catalog.wiki,
            self.namespace_catalog.dump_date,
            self.namespace_catalog.content_language,
            "https://www.wikidata.org",
            if (terms) "resolved-default-terms-v1" else "complete-entities-v1",
        };
        if (!std.mem.startsWith(u8, line, prefix[index]) or
            !std.mem.eql(u8, line[prefix[index].len..], expected[index]))
            return error.InvalidSnapshotIdentity;
    }

    fn loadStructuredRows(self: *Provider, bytes: []const u8, is_packed: bool, ctx: anytype) !void {
        if (is_packed) {
            try self.readPackedRows(bytes, structured_snapshot_bytes, structured_snapshot_row_bytes, ctx);
        } else {
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                if (line.len == 0 and lines.peek() == null) break;
                try ctx.row(line, lines.peek() != null);
            }
        }
        if (ctx.header != 6) return error.InvalidSnapshotIdentity;
    }

    const EntityRows = struct {
        provider: *Provider,
        entries: *std.StringHashMapUnmanaged(StructuredEntityRow),
        owned: ?A,
        header: usize = 0,

        fn row(ctx: *EntityRows, line: []const u8, _: bool) !void {
            if (ctx.header < 6) {
                try ctx.provider.structuredHeader(ctx.header, line, false);
                ctx.header += 1;
                return;
            }
            if (ctx.owned != null and (ctx.entries.count() == structured_snapshot_records or
                !std.unicode.utf8ValidateSlice(line))) return error.InvalidWikibaseEntitySnapshot;
            var data = try structuredEntityRow(line);
            if (data.source) |source| {
                var parsed = try std.json.parseFromSlice(std.json.Value, ctx.provider.a, source, .{});
                defer parsed.deinit();
                try validateEntityPayload(parsed.value, data.canonical_id);
            }
            if (ctx.entries.contains(data.requested_id)) return error.DuplicateWikibaseEntity;
            if (ctx.owned) |allocator| {
                // Packed input has transient line storage. Retain just this
                // validated row's strings for exact, lazy JSON lookups.
                data = try structuredEntityRow(try allocator.dupe(u8, line));
            }
            try ctx.entries.put(ctx.provider.a, data.requested_id, data);
        }
    };

    const EntityTermRows = struct {
        provider: *Provider,
        entries: *std.StringHashMapUnmanaged(WikibaseEntityTerms),
        arena: A,
        is_packed: bool,
        header: usize = 0,

        fn row(ctx: *EntityTermRows, line: []const u8, _: bool) !void {
            if (ctx.header < 6) {
                try ctx.provider.structuredHeader(ctx.header, line, true);
                ctx.header += 1;
                return;
            }
            if (ctx.is_packed and (ctx.entries.count() == structured_snapshot_records or
                !std.unicode.utf8ValidateSlice(line))) return error.InvalidWikibaseEntityTermSnapshot;
            const data = try structuredEntityRow(line);
            const entity = ctx.provider.wikibase_entities.get(data.requested_id) orelse return error.InvalidWikibaseEntityTermSnapshot;
            if ((data.source == null) != (entity.source == null) or !std.mem.eql(u8, data.canonical_id, entity.canonical_id))
                return error.InvalidWikibaseEntityTermSnapshot;
            if (ctx.entries.contains(data.requested_id)) return error.DuplicateWikibaseEntityTerm;
            var value: WikibaseEntityTerms = .{ .label = null, .description = null };
            if (data.source) |source| {
                var parsed = try std.json.parseFromSlice(std.json.Value, ctx.provider.a, source, .{});
                defer parsed.deinit();
                if (parsed.value != .object or parsed.value.object.count() != 2) return error.InvalidWikibaseEntityTermSnapshot;
                value.label = try capturedTerm(ctx.arena, parsed.value.object.get("label") orelse return error.InvalidWikibaseEntityTermSnapshot);
                value.description = try capturedTerm(ctx.arena, parsed.value.object.get("description") orelse return error.InvalidWikibaseEntityTermSnapshot);
            }
            const key = if (ctx.is_packed) try ctx.arena.dupe(u8, data.requested_id) else data.requested_id;
            try ctx.entries.put(ctx.provider.a, key, value);
        }
    };

    fn loadWikibasePageLinks(self: *Provider) !void {
        var mapped = (try self.mapOptional("wikibase-page-links.tsv")) orelse return;
        errdefer mapped.deinit();
        self.wikibase_page_links = try parseWikibasePageLinks(self.a, mapped.bytes);
        self.wikibase_page_links_storage = mapped;
    }

    fn loadWikibaseEntities(self: *Provider) !void {
        var mapped = (try self.mapOptional("wikibase-entities.tsv")) orelse return;
        errdefer mapped.deinit();
        const is_packed = std.mem.startsWith(u8, mapped.bytes, "\x1f\x8b");
        if (!is_packed and !std.unicode.utf8ValidateSlice(mapped.bytes)) return error.InvalidWikibaseEntitySnapshot;
        var entries: std.StringHashMapUnmanaged(StructuredEntityRow) = .empty;
        errdefer entries.deinit(self.a);
        var arena = std.heap.ArenaAllocator.init(self.a);
        errdefer arena.deinit();
        var ctx: EntityRows = .{ .provider = self, .entries = &entries, .owned = if (is_packed) arena.allocator() else null };
        try self.loadStructuredRows(mapped.bytes, is_packed, &ctx);
        self.wikibase_entities = entries;
        self.wikibase_entities_storage = mapped;
        if (is_packed) self.wikibase_entities_arena = arena;
    }

    fn loadWikibaseEntityTerms(self: *Provider) !void {
        var mapped = (try self.mapOptional("wikibase-entity-terms.tsv")) orelse return;
        errdefer mapped.deinit();
        const is_packed = std.mem.startsWith(u8, mapped.bytes, "\x1f\x8b");
        if (self.wikibase_entities_storage == null or (!is_packed and !std.unicode.utf8ValidateSlice(mapped.bytes)))
            return error.InvalidWikibaseEntityTermSnapshot;
        var entries: std.StringHashMapUnmanaged(WikibaseEntityTerms) = .empty;
        errdefer entries.deinit(self.a);
        var arena = std.heap.ArenaAllocator.init(self.a);
        errdefer arena.deinit();
        var ctx: EntityTermRows = .{ .provider = self, .entries = &entries, .arena = arena.allocator(), .is_packed = is_packed };
        try self.loadStructuredRows(mapped.bytes, is_packed, &ctx);
        self.wikibase_entity_terms = entries;
        self.wikibase_entity_terms_storage = mapped;
        self.wikibase_entity_terms_arena = arena;
    }

    fn loadDateNumbering(self: *Provider) !void {
        var mapped = (try self.mapOptional("date-numbering.tsv")) orelse return;
        defer mapped.deinit();
        self.date_numbering = try date_numbering_lib.Registry.init(self.a, mapped.bytes, self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language);
    }

    fn loadLanguageNames(self: *Provider) !void {
        var mapped = (try self.mapOptional("language-names.tsv")) orelse return;
        defer mapped.deinit();
        self.language_names = try language_names_lib.Registry.init(self.a, mapped.bytes, self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language);
    }

    fn loadLanguageFallbacks(self: *Provider) !void {
        var mapped = (try self.mapOptional("language-fallbacks.tsv")) orelse return;
        errdefer mapped.deinit();
        const entries = try lua_program.namespace_registry.interface_messages.parseFallbacksAlloc(self.a, mapped.bytes, .{
            .wiki = self.namespace_catalog.wiki, .dump_date = self.namespace_catalog.dump_date,
            .content_language = self.namespace_catalog.content_language,
        });
        self.language_fallbacks = entries;
        self.language_fallbacks_storage = mapped;
    }

    fn loadLanguageRegistry(self: *Provider) !void {
        var mapped = (try self.mapOptional("language-registry.tsv")) orelse return;
        errdefer mapped.deinit();
        var entries: std.StringHashMapUnmanaged([]const u8) = .empty;
        errdefer entries.deinit(self.a);
        const capacity = std.math.cast(u32, std.mem.count(u8, mapped.bytes, "\n") + 1) orelse
            return error.LanguageRegistrySnapshotTooLarge;
        try entries.ensureTotalCapacity(self.a, capacity);

        var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
        var mediawiki_rows = true;
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "# iso-639-3")) {
                mediawiki_rows = false;
                continue;
            }
            if (line.len == 0 or line[0] == '#' or !mediawiki_rows) continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidLanguageRegistrySnapshot;
            const code = line[0..tab];
            const aliases = line[tab + 1 ..];
            const next_tab = std.mem.indexOfScalar(u8, aliases, '\t') orelse aliases.len;
            const name = aliases[0..next_tab];
            if (code.len == 0 or name.len == 0) return error.InvalidLanguageRegistrySnapshot;
            var alias_it = std.mem.splitScalar(u8, aliases, '\t');
            while (alias_it.next()) |alias| if (alias.len == 0) return error.InvalidLanguageRegistrySnapshot;
            const result = try entries.getOrPut(self.a, code);
            if (result.found_existing) return error.DuplicateLanguageRegistryCode;
            result.value_ptr.* = name;
        }
        self.language_registry = entries;
        self.language_registry_storage = mapped;
        self.language_registry_available = true;
    }

    fn loadParserFunctionFacts(self: *Provider) !void {
        var mapped = (try self.mapOptional("parser-function-facts.json")) orelse return;
        defer mapped.deinit();
        var site = (try self.mapOptional("namespace-siteinfo.raw.json")) orelse return error.ParserFunctionFactsInputsMissing;
        defer site.deinit();
        var facts = try parser_function_facts.Snapshot.init(self.a, mapped.bytes, site.bytes, self.namespace_catalog.source_sha256, self.namespace_catalog.wiki, self.namespace_catalog.dump_date, self.namespace_catalog.content_language);
        errdefer facts.deinit();
        for (facts.document.files) |file| {
            const title = try self.namespace_catalog.normalizeTitle(self.a, file.title, 0, .any);
            defer self.a.free(title);
            if (!std.mem.eql(u8, title, file.title) or self.namespace_catalog.ofTitle(title).id != 6) return error.InvalidParserFunctionFactsTitle;
            if (file.exists) {
                const canonical = try self.namespace_catalog.normalizeTitle(self.a, file.canonical_title, 0, .any);
                defer self.a.free(canonical);
                if (!std.mem.eql(u8, canonical, file.canonical_title) or self.namespace_catalog.ofTitle(canonical).id != 6) return error.InvalidParserFunctionFactsTitle;
            }
        }
        for (facts.document.pages) |page| {
            const title = try self.namespace_catalog.normalizeTitle(self.a, page.title, 0, .any);
            defer self.a.free(title);
            if (!std.mem.eql(u8, title, page.title) or self.namespace_catalog.ofTitle(title).id != page.namespace) return error.InvalidParserFunctionFactsTitle;
        }
        // Only the optional derived formatter needs host-language metadata.
        // The ordinary page-language role and its existing validator are reused.
        if (facts.number_format_core != null) {
            var inputs: [3]?Mapped = .{ null, null, null };
            defer for (&inputs) |*item| if (item.*) |*mapped_input| mapped_input.deinit();
            inline for (.{ "page-language.json", "page-language.raw.json", "page-language.html" }, 0..) |name, i| {
                inputs[i] = try self.mapOptional(name);
                if (inputs[i]) |mapped_input| {
                    const limit = if (i == 0) page_language.max_index_bytes else page_language.max_payload_bytes;
                    if (mapped_input.bytes.len > limit) return error.InvalidPageLanguageSource;
                }
            }
            self.page_language_registry = try page_language.Registry.init(self.a,
                if (inputs[0]) |v| v.bytes else null, if (inputs[1]) |v| v.bytes else null,
                if (inputs[2]) |v| v.bytes else null, self.namespace_catalog);
            // Explicit amlang in the independently verified message witness
            // establishes the formatter mode. Its title is provenance only.
            // Every production call still needs its own exact host observation.
        }
        self.parser_function_facts_snapshot = facts;
    }

    fn filePath(ctx: ?*anyopaque, title: []const u8, size_argument: []const u8) anyerror![]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const facts = if (self.parser_function_facts_snapshot) |*value| value else return error.FilePathSnapshotMissing;
        const value = facts.file(title, size_argument) orelse return error.FilePathSnapshotMissing;
        if (!self.file_metadata_available) return error.FileMetadataSnapshotMissing;
        const metadata = self.file_metadata.get(title) orelse return error.FileMetadataSnapshotMissing;
        if (metadata.exists != value.exists) return error.FilePathIdentityMismatch;
        if (!value.exists) return "";
        const canonical = metadata.canonical_title orelse return error.FileMetadataCanonicalTitleMissing;
        if (!std.mem.eql(u8, canonical, value.canonical_title)) return error.FilePathIdentityMismatch;
        return value.url;
    }

    fn pageSize(ctx: ?*anyopaque, title: []const u8) anyerror!u64 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        if (self.corpus_pages_storage == null) return error.MissingPageIndex;
        const page = (try self.findPage(title)) orelse return 0;
        if (self.parser_function_facts_snapshot) |*facts| {
            if (facts.page(title)) |value| {
                if (value.page_id != page.page_id or value.revision_id != page.revision_id or value.namespace != page.ns) return error.PageSizeIdentityMismatch;
                if (page.revision_size) |local| if (local != value.size) return error.PageSizeAuthorityConflict;
                return value.size;
            }
        }
        const size = page.revision_size orelse return error.PageSizeSnapshotMissing;
        // Older v1 indexes can claim any size within an escaped extent. For
        // an uncorroborated PAGESIZE lookup, check just the requested span.
        // Literal proofs already matched their byte length in the row parser.
        if (page.source_needs_decode) {
            const raw = try self.readCorpusRaw(std.heap.smp_allocator, page);
            defer std.heap.smp_allocator.free(raw);
            if ((try wikimedia_dump.xmlTextByteCount(raw)) != size) return error.PageSizeAuthorityConflict;
        }
        return size;
    }

    fn pageSizeFormatted(ctx: ?*anyopaque, page_allocator: A, raw: u64, host: lua_program.WikitextProvider.PageSizeFormatContext) anyerror![]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const facts = if (self.parser_function_facts_snapshot) |*value| value else return error.PageSizeFormatSnapshotMissing;
        const effective_language: ?[]const u8 = language: {
            const format_core = facts.number_format_core orelse break :language null;
            const current = host.current orelse break :language null;
            if (!std.mem.eql(u8, current.metadata.content_model, "wikitext")) break :language null;
            const languages = if (self.page_language_registry) |*value| value else break :language null;
            const selected = languages.lookup(current.metadata.page_id, current.metadata.revision_id,
                current.namespace, host.title, host.source, .{
                    .source_core_revision = format_core,
                    .normal_no_target = host.normal_no_target,
                    .interface_message = host.interface_message,
                    .target_language_override = host.target_language_override,
                    .variant_override = host.variant_override,
                }) orelse break :language null;
            break :language selected.language;
        };
        return try facts.formatPageSize(page_allocator, raw, effective_language);
    }

    fn loadTitleMagicWords(self: *Provider) !void {
        var mapped = (try self.mapOptional("magic-words.tsv")) orelse return;
        defer mapped.deinit();
        self.title_magic_words = try magic_words.Registry.init(
            self.a,
            mapped.bytes,
            self.namespace_catalog.wiki,
            self.namespace_catalog.dump_date,
            self.namespace_catalog.content_language,
        );
    }

    fn loadCorpusPages(self: *Provider, dump_path: []const u8) !void {
        var mapped = (try self.mapOptional("page-index.tsv")) orelse return;
        errdefer mapped.deinit();
        const kind = wikimedia_dump.pageIndexKind(mapped.bytes);
        const stream_index_path = if (wikimedia_dump.isMultistream(kind))
            try std.fs.path.join(self.a, &.{ self.root, "dump-streams.tsv" })
        else
            null;
        defer if (stream_index_path) |path| self.a.free(path);
        var reader = try wikimedia_dump.SourceReader.openForRoot(self.io, self.a, std.heap.smp_allocator, self.root, dump_path, kind, mapped.bytes, stream_index_path, .root_receipt);
        errdefer reader.deinit();

        var title_index_storage = try self.mapOptional(wikimedia_dump.page_title_index_filename);
        errdefer if (title_index_storage) |*title_mapped| title_mapped.deinit();
        const title_index: ?wikimedia_dump.PageTitleIndex = if (title_index_storage) |title_mapped| blk: {
            const index = try wikimedia_dump.PageTitleIndex.init(title_mapped.bytes);
            if (index.kind != kind or index.page_index_size != mapped.bytes.len) return error.PageTitleIndexMismatch;
            break :blk index;
        } else null;

        var pages: std.StringHashMapUnmanaged(u64) = .empty;
        errdefer pages.deinit(self.a);
        const page_count = if (title_index) |index|
            index.row_count
        else blk: {
            const line_count = std.mem.count(u8, mapped.bytes, "\n") + @intFromBool(mapped.bytes.len != 0 and mapped.bytes[mapped.bytes.len - 1] != '\n');
            break :blk line_count -| @intFromBool(wikimedia_dump.isMultistream(kind));
        };
        if (title_index == null) {
            try pages.ensureTotalCapacity(self.a, @intCast(page_count));
            var lines = std.mem.splitScalar(u8, mapped.bytes, '\n');
            var ordinal: usize = 0;
            while (lines.next()) |line| {
                if (line.len == 0 or line[0] == '#') continue;
                const indexed = try wikimedia_dump.parsePageIndexLine(kind, line);
                const base = @intFromPtr(mapped.bytes.ptr);
                const line_ptr = @intFromPtr(line.ptr);
                if (line_ptr < base) return error.InvalidPageIndex;
                const line_offset = line_ptr - base;
                defer ordinal += 1;
                const result = try pages.getOrPut(self.a, indexed.title);
                // Wikimedia dump jobs can observe a title before and after a delete/recreate
                // while walking page IDs. The later row is the state seen later in the dump.
                result.key_ptr.* = indexed.title;
                result.value_ptr.* = try packCorpusPageRef(line_offset, ordinal);
            }
        }
        const bits_per_word = @bitSizeOf(usize);
        const seen_words = self.a.alloc(usize, (page_count + bits_per_word - 1) / bits_per_word) catch null;
        errdefer if (seen_words) |words| self.a.free(words);
        if (seen_words) |words| @memset(words, 0);
        var template_source = try wikimedia_dump.TemplateSource.open(self.io, self.a, self.root, mapped.bytes);
        errdefer if (template_source) |*source| source.deinit();

        self.corpus_pages = pages;
        self.corpus_pages_storage = mapped;
        self.corpus_title_index_storage = title_index_storage;
        self.corpus_title_index = title_index;
        self.corpus_page_index_kind = kind;
        self.dump_reader = reader;
        self.template_source = template_source;
        self.transclusion_seen = seen_words orelse &.{};
    }
    fn corpusPageRef(self: *const Provider, title: []const u8) !?u64 {
        if (self.corpus_title_index) |index| {
            const mapped = self.corpus_pages_storage orelse return error.MissingPageIndex;
            return try index.lookup(mapped.bytes, title);
        }
        return self.corpus_pages.get(title);
    }

    fn corpusPageFromRef(self: *const Provider, ref: u64) !CorpusPage {
        const mapped = self.corpus_pages_storage orelse return error.MissingPageIndex;
        const start = corpusPageRefOffset(ref);
        if (start >= mapped.bytes.len) return error.InvalidPageIndex;
        const end = std.mem.indexOfScalarPos(u8, mapped.bytes, start, '\n') orelse mapped.bytes.len;
        const indexed = try wikimedia_dump.parsePageIndexLine(self.corpus_page_index_kind, mapped.bytes[start..end]);
        return .{
            .title = indexed.title,
            .source = indexed.source,
            .page_id = indexed.page_id,
            .revision_id = indexed.revision_id,
            .revision_timestamp = indexed.revision_timestamp,
            .revision_user = indexed.revision_user,
            .content_model = indexed.content_model,
            .ns = indexed.ns,
            .ordinal = corpusPageRefOrdinal(ref),
            .revision_size = indexed.revision_size,
            .source_needs_decode = indexed.source_needs_decode,
            .redirect = indexed.redirect,
        };
    }

    pub fn resolveCurrentPage(self: *const Provider, identity: protocol.PageIdentity, title: []const u8, ordinal: u64) !CorpusPage {
        const mapped = self.corpus_pages_storage orelse return error.MissingPageIndex;
        const start = std.math.cast(usize, identity.index_offset) orelse return error.InvalidPageIndex;
        if (start >= mapped.bytes.len or (start != 0 and mapped.bytes[start - 1] != '\n')) return error.InvalidPageIndex;
        if (mapped.bytes[start] == '#' or mapped.bytes[start] == '\n') return error.InvalidPageIndex;
        const end = std.mem.indexOfScalarPos(u8, mapped.bytes, start, '\n') orelse mapped.bytes.len;
        const indexed = try wikimedia_dump.parsePageIndexLine(self.corpus_page_index_kind, mapped.bytes[start..end]);
        if (!std.mem.eql(u8, indexed.title, title) or indexed.page_id != identity.page_id or
            indexed.revision_id != identity.revision_id or indexed.ns != identity.namespace)
            return error.InvalidPageIndex;
        _ = try self.namespace_catalog.storedPageSpec(indexed.title, std.math.cast(i32, indexed.ns) orelse return error.InvalidNamespace);
        return .{
            .title = indexed.title, .source = indexed.source, .page_id = indexed.page_id,
            .revision_id = indexed.revision_id, .revision_timestamp = indexed.revision_timestamp,
            .revision_user = indexed.revision_user, .content_model = indexed.content_model,
            .ns = indexed.ns, .ordinal = std.math.cast(usize, ordinal) orelse return error.InvalidPageIndex,
            .revision_size = indexed.revision_size,
            .source_needs_decode = indexed.source_needs_decode, .redirect = indexed.redirect,
        };
    }

    pub fn isCanonicalCurrentPage(self: *const Provider, identity: protocol.PageIdentity, page: CorpusPage) !bool {
        const ref = (try self.corpusPageRef(page.title)) orelse return error.InvalidPageIndex;
        const winner = try self.corpusPageFromRef(ref);
        // A title-only index cannot select between different stored namespaces.
        // Reject this limitation explicitly instead of silently skipping a row.
        if (winner.ns != page.ns) return error.NamespaceTitleCollision;
        if (corpusPageRefOffset(ref) != identity.index_offset) return false;
        if (winner.ordinal != page.ordinal) return error.InvalidPageIndex;
        return true;
    }

    const CurrentSource = struct { provider: *Provider, page: CorpusPage };

    fn readCurrentSource(raw: ?*anyopaque, a: A) anyerror![]const u8 {
        const current: *CurrentSource = @ptrCast(@alignCast(raw orelse return error.MissingPageIndex));
        return current.provider.readCorpusSource(a, current.page);
    }

    pub fn currentPageContext(self: *Provider, a: A, page: CorpusPage) !lua_program.WikitextProvider.CurrentPage {
        const current = try a.create(CurrentSource);
        errdefer a.destroy(current);
        current.* = .{ .provider = self, .page = page };
        return .{
            .namespace = std.math.cast(i32, page.ns) orelse return error.InvalidNamespace,
            .metadata = .{ .page_id = page.page_id, .revision_id = page.revision_id,
                .revision_timestamp = page.revision_timestamp, .revision_user = page.revision_user,
                .content_model = page.content_model },
            .redirect = try self.storedRedirectIdentity(a, page), .source_ctx = current, .read_source = readCurrentSource,
        };
    }

    pub fn isCanonicalPage(self: *const Provider, title: []const u8, ordinal: u64) bool {
        const ref = (self.corpusPageRef(title) catch return false) orelse return false;
        const wanted = std.math.cast(usize, ordinal) orelse return false;
        return corpusPageRefOrdinal(ref) == wanted;
    }

    fn nextSourceCacheStamp(self: *Provider) u64 {
        self.source_cache_clock +%= 1;
        if (self.source_cache_clock == 0) {
            var entries = self.source_cache.valueIterator();
            while (entries.next()) |entry| entry.stamp = 0;
            self.source_cache_clock = 1;
        }
        return self.source_cache_clock;
    }

    fn evictSource(self: *Provider, ordinal: u64) void {
        const old = self.source_cache.fetchRemove(ordinal) orelse return;
        self.source_cache_bytes -= old.value.bytes.len;
        std.heap.smp_allocator.free(old.value.bytes);
        self.source_cache_evicts +|= 1;
    }

    fn cachedSource(self: *Provider, a: A, page: CorpusPage) !?[]const u8 {
        const ordinal: u64 = @intCast(page.ordinal);
        if (self.source_cache.getPtr(ordinal)) |entry| {
            if (entry.page_id == page.page_id and entry.revision_id == page.revision_id) {
                entry.stamp = self.nextSourceCacheStamp();
                self.source_cache_hits +|= 1;
                return try a.dupe(u8, entry.bytes);
            }
            self.evictSource(ordinal);
        }
        self.source_cache_misses +|= 1;
        return null;
    }

    fn admitSource(self: *Provider, page: CorpusPage, source: []const u8) void {
        if (source.len == 0 or source.len > max_source_cache_entry_bytes or source.len > self.source_cache_limit_bytes) return;
        const ordinal: u64 = @intCast(page.ordinal);
        if (self.source_cache.contains(ordinal)) self.evictSource(ordinal);
        const owned = std.heap.smp_allocator.dupe(u8, source) catch return;
        while (self.source_cache.count() >= max_source_cache_entries or
            self.source_cache_bytes > self.source_cache_limit_bytes - owned.len)
        {
            var it = self.source_cache.iterator();
            const first = it.next() orelse break;
            var oldest_ordinal = first.key_ptr.*;
            var oldest_stamp = first.value_ptr.stamp;
            while (it.next()) |entry| if (entry.value_ptr.stamp < oldest_stamp) {
                oldest_ordinal = entry.key_ptr.*;
                oldest_stamp = entry.value_ptr.stamp;
            };
            self.evictSource(oldest_ordinal);
        }
        self.source_cache.put(std.heap.smp_allocator, ordinal, .{
            .page_id = page.page_id,
            .revision_id = page.revision_id,
            .bytes = owned,
            .stamp = self.nextSourceCacheStamp(),
        }) catch {
            std.heap.smp_allocator.free(owned);
            return;
        };
        self.source_cache_bytes += owned.len;
        self.source_cache_admits +|= 1;
    }

    fn readCorpusRaw(self: *Provider, a: A, page: CorpusPage) ![]const u8 {
        const reader = if (self.dump_reader) |*value| value else return error.MissingDump;
        var sidecar_raw: ?[]const u8 = null;
        if (page.ns == 10) {
            if (self.template_source) |*source| {
                sidecar_raw = try source.lookup(@intCast(page.ordinal), page.page_id, page.revision_id);
            }
        }
        return if (sidecar_raw) |stored| blk: {
            if (stored.len != wikimedia_dump.sourceLen(page.source)) return error.TemplateSourceLengthMismatch;
            break :blk if (stored.len == 0) "" else try a.dupe(u8, stored);
        } else blk: {
            const stream_id: ?u32 = switch (page.source) {
                .raw_xml => null,
                .multistream_bz2, .multistream_zstd => |loc| if (loc.len == 0) null else loc.stream_id,
            };
            const was_cached = if (stream_id) |id| reader.cache.contains(id) else false;
            const bytes = try reader.readAlloc(a, page.source);
            if (stream_id) |id| {
                if (was_cached) {
                    self.member_cache_hits +|= 1;
                } else {
                    self.member_cache_misses +|= 1;
                    if (reader.cache.get(id)) |entry| self.member_decoded_bytes +|= entry.bytes.len;
                }
            }
            break :blk bytes;
        };
    }

    fn readCorpusSource(self: *Provider, a: A, page: CorpusPage) ![]const u8 {
        if (page.ns != 10) if (try self.cachedSource(a, page)) |cached| return cached;
        const raw = try self.readCorpusRaw(a, page);
        if (!page.source_needs_decode) {
            if (page.ns != 10) self.admitSource(page, raw);
            return raw;
        }
        errdefer if (raw.len != 0) a.free(raw);
        const decoded = try xml_decode.decodeSinglePassAlloc(a, raw);
        if (raw.len != 0) a.free(raw);
        if (page.ns != 10) self.admitSource(page, decoded);
        return decoded;
    }

    fn findPage(self: *Provider, raw_title: []const u8) !?CorpusPage {
        if (raw_title.len > 4096) return error.InvalidPageTitle;
        const title = try self.namespace_catalog.normalizeTitle(std.heap.smp_allocator, raw_title, 0, .any);
        defer std.heap.smp_allocator.free(title);
        const ref = (try self.corpusPageRef(title)) orelse return null;
        const page = try self.corpusPageFromRef(ref);
        const expected = self.namespace_catalog.ofTitle(title).id;
        if (std.math.cast(i32, page.ns) != expected) return error.NamespaceTitleCollision;
        return page;
    }

    fn lookup(self: *Provider, a: A, raw_title: []const u8, content: bool) !?[]const u8 {
        const page = (try self.findPage(raw_title)) orelse return null;
        return if (content) try self.readCorpusSource(a, page) else "";
    }

    fn finalTransclusionPage(self: *Provider, raw_title: []const u8) !?CorpusPage {
        if (raw_title.len > 4096) return error.InvalidPageTitle;
        var current = raw_title;
        var redirects: usize = 0;
        while (true) {
            if (try self.transclusionRedirectTarget(current)) |target| {
                redirects += 1;
                if (redirects > 32) return error.PageRedirectLoop;
                current = target;
                continue;
            }
            const page = (try self.findPage(current)) orelse return null;
            if (page.redirect) |target| {
                redirects += 1;
                if (redirects > 32) return error.PageRedirectLoop;
                current = target;
                continue;
            }
            return page;
        }
    }

    fn transclusionSource(self: *Provider, a: A, raw_title: []const u8) !?[]const u8 {
        const page = (try self.finalTransclusionPage(raw_title)) orelse return null;
        return try self.readCorpusSource(a, page);
    }

    fn transclusionBody(self: *Provider, a: A, raw_title: []const u8) !?TransclusionBody {
        const page = (try self.finalTransclusionPage(raw_title)) orelse return null;
        if (self.transclusion_body_cache.get(page.page_id)) |body| return .{ .text = body, .title = page.title, .borrowed = true };

        const raw = try self.readCorpusSource(a, page);
        defer if (wikimedia_dump.sourceLen(page.source) != 0) a.free(raw);
        const body = preprocess.transcludeDecodedForParsingAlloc(a, raw) catch |err| {
            lua_program.work_stats.logLine("warning: transclusion body failed: title={s} page_id={d} error={s}\n", .{ page.title, page.page_id, @errorName(err) });
            return err;
        };
        if (page.ns != 10 or wikimedia_dump.sourceLen(page.source) > max_transclusion_cache_entry_bytes) return .{ .text = body, .title = page.title, .borrowed = false };

        const bits_per_word = @bitSizeOf(usize);
        const word_index = page.ordinal / bits_per_word;
        const bit = @as(usize, 1) << @intCast(page.ordinal % bits_per_word);
        if (word_index >= self.transclusion_seen.len) return .{ .text = body, .title = page.title, .borrowed = false };
        if (self.transclusion_seen[word_index] & bit == 0) {
            self.transclusion_seen[word_index] |= bit;
            return .{ .text = body, .title = page.title, .borrowed = false };
        }
        if (self.transclusion_body_cache.count() >= max_transclusion_cache_entries or
            body.len > max_transclusion_cache_entry_bytes or
            self.transclusion_body_cache_bytes > max_transclusion_cache_bytes -| body.len)
            return .{ .text = body, .title = page.title, .borrowed = false };

        const owned = self.a.dupe(u8, body) catch return .{ .text = body, .title = page.title, .borrowed = false };
        const result = self.transclusion_body_cache.getOrPut(self.a, page.page_id) catch {
            self.a.free(owned);
            return .{ .text = body, .title = page.title, .borrowed = false };
        };
        if (result.found_existing) {
            self.a.free(owned);
            a.free(body);
            return .{ .text = result.value_ptr.*, .title = page.title, .borrowed = true };
        }
        a.free(body);
        result.value_ptr.* = owned;
        self.transclusion_body_cache_bytes += owned.len;
        return .{ .text = owned, .title = page.title, .borrowed = true };
    }
    fn getTransclusion(ctx: ?*anyopaque, a: A, title: []const u8) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.transclusionSource(a, title);
    }

    fn getTransclusionBody(ctx: ?*anyopaque, a: A, title: []const u8) anyerror!?TransclusionBody {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.transclusionBody(a, title);
    }

    fn loadPageRedirects(self: *Provider) !void {
        var mapped = (try self.mapOptional("page-redirects.tsv")) orelse return;
        errdefer mapped.deinit();
        self.page_redirects = try page_redirects_lib.Snapshot.init(self.a, mapped.bytes, self.namespace_catalog);
        self.page_redirects_storage = mapped;
    }

    fn storedRedirectIdentity(self: *Provider, a: A, page: CorpusPage) !?lua_program.WikitextProvider.RedirectTarget {
        const xml_target = page.redirect orelse return null;
        const snapshot = if (self.page_redirects) |*value| value else return error.PageRedirectSnapshotMissing;
        const target = try snapshot.lookup(a, page.page_id, xml_target);
        return .{ .namespace = target.namespace, .title = target.title,
            .fragment = target.fragment, .interwiki = target.interwiki };
    }

    fn storedRedirectTarget(self: *Provider, a: A, page: CorpusPage) !?[]const u8 {
        const target = (try self.storedRedirectIdentity(a, page)) orelse return null;
        // The legacy arbitrary-title callback keeps its existing string contract.
        defer a.free(target.interwiki);
        defer a.free(target.fragment);
        if (target.fragment.len == 0) return target.title;
        defer a.free(target.title);
        return try std.fmt.allocPrint(a, "{s}#{s}", .{ target.title, target.fragment });
    }

    fn redirectTarget(ctx: ?*anyopaque, a: A, title: []const u8) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        if (try self.findPage(title)) |page| return self.storedRedirectTarget(a, page);
        // Supplemental redirects absent from the selected XML have explicit
        // captured targets. Ordinary transclusion routing remains title-only.
        return try self.transclusionRedirectTarget(title);
    }

    fn pageMetadata(ctx: ?*anyopaque, title: []const u8) anyerror!?lua_program.WikitextProvider.PageMetadata {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const page = (try self.findPage(title)) orelse return null;
        return .{ .page_id = page.page_id, .revision_id = page.revision_id, .revision_timestamp = page.revision_timestamp, .revision_user = page.revision_user, .content_model = page.content_model };
    }

    fn externalData(ctx: ?*anyopaque, title: []const u8) anyerror!?ExternalData {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        if (self.external_data.getPtr(title)) |entry| return entry.*;
        // JsonConfig normalizes ASCII spaces and underscores to the same title
        // key. Captured Commons titles use spaces (and are bounded to 512 bytes).
        // Keep the original query in diagnostics and borrow only snapshot data.
        if (title.len <= 512 and std.mem.indexOfScalar(u8, title, '_') != null) {
            var spaced: [512]u8 = undefined;
            @memcpy(spaced[0..title.len], title);
            std.mem.replaceScalar(u8, spaced[0..title.len], '_', ' ');
            if (self.external_data.getPtr(spaced[0..title.len])) |entry| return entry.*;
        }
        lua_program.work_stats.logLine("warning: Commons data snapshot missing: title={s}\n", .{title});
        return error.CommonsDataSnapshotMissing;
    }

    fn categoryStats(ctx: ?*anyopaque, db_key: []const u8) anyerror!?CategoryStats {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.category_stats.get(db_key);
    }

    fn categoryStatisticsFormatted(ctx: ?*anyopaque, raw: u32) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const snapshot = if (self.category_statistics_format) |*value| value else return error.CategoryStatisticsFormatSnapshotMissing;
        return snapshot.get(raw) orelse error.CategoryStatisticsFormatValueMissing;
    }

    fn interfaceMessage(ctx: ?*anyopaque, a: A, language: []const u8, key: []const u8) anyerror!?InterfaceMessage {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const lookup_key = try messageLookupKey(a, language, key);
        defer a.free(lookup_key);
        const entry = self.interface_messages.get(lookup_key) orelse {
            const normalized = lookup_key[language.len + 1 ..];
            lua_program.work_stats.logLine("interface message missing: language={s} key={s}\n", .{ language[0..@min(language.len, 128)], normalized[0..@min(normalized.len, 256)] });
            return error.InterfaceMessageSnapshotMissing;
        };
        return .{ .source = if (entry.source_raw) |raw| try unescapeFieldAlloc(a, raw) else null };
    }

    fn categoryTree(ctx: ?*anyopaque, a: A, db_key: []const u8, scope: CategoryTreeScope) anyerror![]const []const u8 {
        return categoryTreeMembers(ctx, a, db_key, scope, null);
    }

    fn categoryTreeScoped(ctx: ?*anyopaque, a: A, db_key: []const u8, scope: CategoryTreeScope) anyerror![]const []const u8 {
        return categoryTreeMembers(ctx, a, db_key, scope, a);
    }

    fn categoryTreeMembers(ctx: ?*anyopaque, a: A, db_key: []const u8, scope: CategoryTreeScope, scoped: ?A) anyerror![]const []const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const key = try std.fmt.allocPrint(a, "{s}\t{s}", .{ db_key, @tagName(scope) });
        defer a.free(key);
        const raw = if (self.packed_tree) |*tree| try tree.lookup(key, scoped) else self.category_tree_ranges.get(key) orelse return error.CategoryTreeSnapshotMissing;
        if (raw.len == 0) return &.{};
        const members = try a.alloc([]const u8, std.mem.count(u8, raw, "\t") + 1);
        var fields = std.mem.splitScalar(u8, raw, '\t');
        for (members) |*member| member.* = fields.next().?;
        return members;
    }

    fn normalizeFileTitle(self: *const Provider, a: A, raw_title: []const u8) ![]u8 {
        const title = try self.namespace_catalog.normalizeTitle(a, raw_title, 0, .any);
        const ns = self.namespace_catalog.ofTitle(title);
        if (ns.id == 6) return title;
        defer a.free(title);
        if (ns.id != -2) return error.InvalidFileMetadataTitle;
        return self.namespace_catalog.normalizeTitle(a, ns.text, 6, .literal);
    }

    fn fileMetadata(ctx: ?*anyopaque, raw_title: []const u8) anyerror!FileMetadata {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const title = try self.normalizeFileTitle(std.heap.smp_allocator, raw_title);
        defer std.heap.smp_allocator.free(title);
        return self.file_metadata.get(title) orelse {
            lua_program.work_stats.logLine("warning: file metadata missing: title={s}\n", .{title});
            return error.FileMetadataSnapshotMissing;
        };
    }

    fn interwikiMap(ctx: ?*anyopaque) anyerror![]const InterwikiRow {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.interwiki_rows.items;
    }

    fn wikibaseSitelink(ctx: ?*anyopaque, entity_id: []const u8, global_site_id: []const u8) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const sites = self.wikibase_sitelinks.get(entity_id) orelse return error.WikibaseSitelinkSnapshotMissing;
        const title = sites.get(global_site_id) orelse {
            if (sites.contains("*")) return null;
            return error.WikibaseSitelinkSnapshotMissing;
        };
        return if (title.len == 0) null else title;
    }

    fn wikibaseEntityText(ctx: ?*anyopaque, entity_id: []const u8) anyerror!WikibaseEntityText {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.wikibase_entity_text.get(entity_id) orelse error.WikibaseEntityTextSnapshotMissing;
    }

    fn wikibasePageEntityId(ctx: ?*anyopaque, title: []const u8) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const page = (try self.findPage(title)) orelse return error.WikibasePageLinkSnapshotMissing;
        // Sparse SQL proves positive links only. Nil requires an explicit
        // captured repository-negative row, never an uncovered map entry.
        return (self.wikibase_page_links.getPtr(page.page_id) orelse return error.WikibasePageLinkSnapshotMissing).*;
    }

    fn wikibaseEntity(ctx: ?*anyopaque, entity_id: []const u8) anyerror!WikibaseEntity {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        const entry = self.wikibase_entities.get(entity_id) orelse return error.WikibaseEntitySnapshotMissing;
        var parsed: ?*const std.json.Value = null;
        if (entry.source) |source| if (entity_id[0] == 'Q' or entity_id[0] == 'P') {
            if (self.wikibase_entity_cache == null and !self.wikibase_entity_cache_disabled) {
                self.wikibase_entity_cache = WikibaseEntityCache.create(std.heap.smp_allocator, WikibaseEntityCache.max_bytes, WikibaseEntityCache.max_entries) catch blk: {
                    self.wikibase_entity_cache_disabled = true;
                    break :blk null;
                };
            }
            if (self.wikibase_entity_cache) |cache| parsed = cache.lookupOrAdmit(source);
        };
        return .{
            .source = entry.source,
            .parsed = parsed,
            .parsed_numbers_validated = parsed != null,
        };
    }

    fn wikibaseEntityTerms(ctx: ?*anyopaque, entity_id: []const u8) anyerror!WikibaseEntityTerms {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.wikibase_entity_terms.get(entity_id) orelse error.WikibaseEntityTermSnapshotMissing;
    }

    fn dateNumbering(ctx: ?*anyopaque, code: []const u8) anyerror!lua_program.WikitextProvider.DateNumbering {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.date_numbering orelse return error.DateNumberingSnapshotMissing).lookup(code);
    }

    fn languageNames(ctx: ?*anyopaque, display: ?[]const u8, scope: lua_program.WikitextProvider.LanguageNameScope) anyerror![]const lua_program.WikitextProvider.LanguageNameRow {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.language_names orelse return error.LanguageNameSnapshotMissing).names(display, scope);
    }
    fn parserLanguageName(ctx: ?*anyopaque, code: []const u8, display: ?[]const u8) anyerror![]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.language_names orelse return error.LanguageNameSnapshotMissing).parserName(code, display);
    }
    fn languageName(ctx: ?*anyopaque, code: []const u8, display: ?[]const u8) anyerror![]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.language_names orelse return error.LanguageNameSnapshotMissing).name(code, display);
    }
    fn languageSupported(ctx: ?*anyopaque, code: []const u8) anyerror!bool {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.language_names orelse return error.LanguageSupportSnapshotMissing).supported(code);
    }
    fn languageDirection(ctx: ?*anyopaque, code: []const u8) anyerror!lua_program.WikitextProvider.LanguageDirection {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.language_names orelse return error.LanguageDirectionSnapshotMissing).direction(code);
    }

    fn languageFallbacks(ctx: ?*anyopaque, code: []const u8) anyerror![]const []const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.language_fallbacks.get(code) orelse {
            lua_program.work_stats.logLine("language fallback missing: language={s}\n", .{code[0..@min(code.len, 128)]});
            return error.LanguageFallbackSnapshotMissing;
        };
    }

    fn languageKnownTag(ctx: ?*anyopaque, code: []const u8) anyerror!bool {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.language_registry.contains(code);
    }

    fn resolveTitleMagic(ctx: ?*anyopaque, alias: []const u8, form: magic_words.Form) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return (self.title_magic_words orelse return error.MissingMagicWordsSnapshot).resolve(alias, form);
    }

    fn resolveParserFunction(ctx: ?*anyopaque, alias: []const u8) anyerror!?[]const u8 {
        return resolveTitleMagic(ctx, alias, .parser_function);
    }

    fn get(ctx: ?*anyopaque, a: A, title: []const u8) anyerror!?[]const u8 {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        return self.lookup(a, title, true);
    }

    fn exists(ctx: ?*anyopaque, title: []const u8) anyerror!bool {
        const self: *Provider = @ptrCast(@alignCast(ctx orelse return error.MissingPageProvider));
        if (try self.transclusionRedirectTarget(title) != null) return true;
        if (self.namespace_catalog.ofTitle(title).id == -2) {
            if (!self.file_metadata_available) {
                lua_program.work_stats.logLine("warning: file metadata snapshot unavailable: title={s}\n", .{title});
                return error.FileMetadataSnapshotMissing;
            }
            return (try fileMetadata(ctx, title)).exists;
        }
        return (try self.lookup(self.a, title, false)) != null;
    }
};

test "Commons provider separates present captured missing and uncaptured titles" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    const tabular = "{\"schema\":{\"fields\":[{\"name\":\"key\",\"type\":\"string\"}]},\"data\":[[\"value\"]]}";
    const snapshots = [_][]const u8{
        "# wikidict-commons-data-v1\nPresent.tab\tTabular.JsonConfig\t" ++ tabular ++ "\n" ++
            "Unicode data/emoji images/000.tab\tTabular.JsonConfig\t" ++ tabular ++ "\n",
        "# wikidict-commons-data-v2\nPresent.tab\tpresent\tTabular.JsonConfig\t" ++ tabular ++ "\n" ++
            "Unicode data/emoji images/000.tab\tpresent\tTabular.JsonConfig\t" ++ tabular ++ "\n" ++
            "Unicode data/emoji images/00A.tab\tmissing\t\t\n",
    };
    for (snapshots, 0..) |bytes, index| {
        try tmp.dir.writeFile(io, .{ .sub_path = "commons-data.tsv", .data = bytes });
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        const get = provider.api().external_data orelse return error.TestExpectedEqual;
        const present = (try get(&provider, "Present.tab")) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings("Tabular.JsonConfig", present.content_model);
        try std.testing.expectEqualStrings(tabular, present.source);
        const canonical = (try get(&provider, "Unicode data/emoji images/000.tab")) orelse return error.TestExpectedEqual;
        const underscored = (try get(&provider, "Unicode data/emoji_images/000.tab")) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(canonical.content_model, underscored.content_model);
        try std.testing.expectEqualStrings(canonical.source, underscored.source);
        try std.testing.expect(canonical.source.ptr == underscored.source.ptr);
        const all_underscored = (try get(&provider, "Unicode_data/emoji_images/000.tab")) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(tabular, all_underscored.source);
        // A temporary lookup key must never replace the mapped payload bytes.
        try std.testing.expectEqualStrings(tabular, underscored.source);
        if (index == 1) {
            // Existing mw.ext.data.get maps this explicit provider null to false.
            try std.testing.expect((try get(&provider, "Unicode data/emoji images/00A.tab")) == null);
            try std.testing.expect((try get(&provider, "Unicode data/emoji_images/00A.tab")) == null);
        } else {
            try std.testing.expectError(error.CommonsDataSnapshotMissing, get(&provider, "Unicode data/emoji images/00A.tab"));
            try std.testing.expectError(error.CommonsDataSnapshotMissing, get(&provider, "Unicode data/emoji_images/00A.tab"));
        }
        try std.testing.expectError(error.CommonsDataSnapshotMissing, get(&provider, "Never queried.tab"));
        try std.testing.expectError(error.CommonsDataSnapshotMissing, get(&provider, "Never_queried.tab"));
        try std.testing.expectError(error.CommonsDataSnapshotMissing, get(&provider, "Unicode data/emoji_images/00b.tab"));
        try std.testing.expectError(error.CommonsDataSnapshotMissing, get(&provider, "Unicode data/Emoji_images/000.tab"));
    }
}

test "Commons provider rejects malformed or ambiguous negative records" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    const Case = struct { bytes: []const u8, expected_error: anyerror };
    const cases = [_]Case{
        .{ .bytes = "# wikidict-commons-data-v999\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "Missing.tab\tmissing\t\t\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v1\nMissing.tab\t\t\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nMissing.tab\tunknown\t\t\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nMissing.tab\tmissing\tTabular.JsonConfig\t{}\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nMissing.tab\tmissing\t\t{}\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nMissing.tab\tmissing\t\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nMissing.tab\tmissing\t\t\textra\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\n\tmissing\t\t\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nPresent.tab\tpresent\t\t{}\n", .expected_error = error.InvalidExternalDataSnapshot },
        .{ .bytes = "# wikidict-commons-data-v2\nBoth.tab\tpresent\tTabular.JsonConfig\t{}\nBoth.tab\tmissing\t\t\n", .expected_error = error.DuplicateExternalData },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "commons-data.tsv", .data = case.bytes });
        try std.testing.expectError(case.expected_error, Provider.init(io, a, root, catalog, "unused-dump.xml"));
    }
}

test "title magic provider loads optional snapshots and enforces edition identity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const namespaces = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, namespaces, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expect(provider.api().resolve_title_magic == null);
    }
    const snapshot = try std.fs.path.join(a, &.{ root, "magic-words.tsv" });
    defer a.free(snapshot);
    const bytes = try std.fmt.allocPrint(a, "{s}\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\npagename\t1\tPAGENAME\n", .{ magic_words.header, namespaces.wiki, namespaces.dump_date, namespaces.content_language });
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snapshot, .data = bytes });
    {
        var provider = try Provider.init(io, a, root, namespaces, "unused-dump.xml");
        defer provider.deinit();
        const resolve = provider.api().resolve_title_magic orelse return error.TestExpectedEqual;
        try std.testing.expect(provider.api().resolve_parser_function == null);
        try std.testing.expectEqualStrings("pagename", (try resolve(&provider, "PAGENAME", .variable)).?);
        try std.testing.expect(try resolve(&provider, "pagename", .variable) == null);
    }
    const expanded = try std.fmt.allocPrint(a, "{s}\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\npagename\t1\tPAGENAME\ninvoke\t0\tاستدعاء\n", .{ magic_words.parser_header, namespaces.wiki, namespaces.dump_date, namespaces.content_language });
    defer a.free(expanded);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snapshot, .data = expanded });
    {
        var provider = try Provider.init(io, a, root, namespaces, "unused-dump.xml");
        defer provider.deinit();
        const resolve = provider.api().resolve_parser_function orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings("#invoke", (try resolve(&provider, "#استدعاء")).?);
        try std.testing.expect(try resolve(&provider, "#invoke") == null);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snapshot, .data = magic_words.header ++ "\n# wiki\totherwiktionary\n# dump-date\t20261001\n# content-language\ten\npagename\t1\tPAGENAME\n" });
    try std.testing.expectError(error.MagicWordsIdentityMismatch, Provider.init(io, a, root, namespaces, "unused-dump.xml"));
}

test "supplemental transclusion redirects resolve omitted namespace pages" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "target body" });
    const page_index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(page_index_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = page_index_path, .data = "0\t11\tTemplate:Target\t\t1\t11\t2024-01-01T00:00:00Z\tEditor\twikitext\t10\t1\t0\n" });
    const redirects_path = try std.fs.path.join(a, &.{ root, "transclusion-redirects.tsv" });
    defer a.free(redirects_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = redirects_path, .data = "# title\ttarget\nUser:Example/helper\tTemplate:Target\n" });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), dump_path);
    defer provider.deinit();
    try std.testing.expect(try Provider.exists(&provider, "User:Example/helper"));
    try std.testing.expectEqualStrings("Template:Target", (try Provider.redirectTarget(&provider, a, "User:Example/helper")).?);
    var page_arena = std.heap.ArenaAllocator.init(a);
    defer page_arena.deinit();
    const body = (try Provider.getTransclusionBody(&provider, page_arena.allocator(), "User:Example/helper")).?;
    try std.testing.expectEqualStrings("target body", body.text);
    try std.testing.expectEqualStrings("Template:Target", body.title);
}

test "provider keeps the later duplicate page row as canonical" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "oldnew" });
    const page_index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(page_index_path);
    const page_index =
        "0\t3\tSame\t\t1\t11\t2024-01-01T00:00:00Z\tOld\twikitext\t0\t1\t0\n" ++
        "3\t3\tSame\t\t2\t22\t2024-01-02T00:00:00Z\tNew\twikitext\t0\t1\t0\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = page_index_path, .data = page_index });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), dump_path);
    defer provider.deinit();
    try std.testing.expect(!provider.isCanonicalPage("Same", 0));
    try std.testing.expect(provider.isCanonicalPage("Same", 1));
    try std.testing.expect(!provider.isCanonicalPage("Missing", 1));
    const first_identity: protocol.PageIdentity = .{ .index_offset = 0, .page_id = 1, .revision_id = 11, .namespace = 0 };
    const later_identity: protocol.PageIdentity = .{ .index_offset = std.mem.indexOfScalar(u8, page_index, '\n').? + 1, .page_id = 2, .revision_id = 22, .namespace = 0 };
    try std.testing.expect(!try provider.isCanonicalCurrentPage(first_identity, try provider.resolveCurrentPage(first_identity, "Same", 0)));
    try std.testing.expect(try provider.isCanonicalCurrentPage(later_identity, try provider.resolveCurrentPage(later_identity, "Same", 1)));
    try std.testing.expectError(error.InvalidPageIndex, provider.isCanonicalCurrentPage(later_identity, try provider.resolveCurrentPage(later_identity, "Same", 0)));

    var page_arena = std.heap.ArenaAllocator.init(a);
    defer page_arena.deinit();
    const content = (try provider.lookup(page_arena.allocator(), "Same", true)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("new", content);
    const metadata = (try Provider.pageMetadata(&provider, "Same")).?;
    try std.testing.expectEqual(@as(u64, 2), metadata.page_id);
    try std.testing.expectEqual(@as(u64, 22), metadata.revision_id);
    try std.testing.expectEqualStrings("2024-01-02T00:00:00Z", metadata.revision_timestamp);
}

test "partial Wikibase page links reject malformed coverage and free failed allocations" {
    const header = "# wikidict-wikibase-page-links-v1\tpartial\n";
    const ParseProbe = struct {
        fn run(a: A) !void {
            var links = try parseWikibasePageLinks(a, "# wikidict-wikibase-page-links-v1\tpartial\n1\tQ1\n2\t-\n# end\t2\n");
            defer links.deinit(a);
            try std.testing.expectEqualStrings("Q1", links.getPtr(1).?.*.?);
            try std.testing.expect(links.getPtr(2).?.* == null);
            try std.testing.expect(links.getPtr(3) == null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, ParseProbe.run, .{});
    inline for (.{
        "1\tQ1\n",
        "1\tQ1\n# end\t0\n",
        "1\tQ1\n# end\t1",
        "1\tQ1\n# end\t1\nextra\n",
        "1\tQ1\n1\tQ2\n# end\t2\n",
        "2\tQ1\n1\tQ2\n# end\t2\n",
        "01\tQ1\n# end\t1\n",
        "0\tQ1\n# end\t1\n",
        "1\tQ0\n# end\t1\n",
        "1\tL1\n# end\t1\n",
        "1\tq1\n# end\t1\n",
        "1\t\n# end\t1\n",
        "1\tQ1\textra\n# end\t1\n",
    }) |tail| try std.testing.expectError(error.InvalidWikibasePageLinkSnapshot, parseWikibasePageLinks(std.testing.allocator, header ++ tail));
    var empty = try parseWikibasePageLinks(std.testing.allocator, header ++ "# end\t0\n");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), empty.count());
}

test "provider page links resolve page IDs and preserve explicit negative versus uncovered" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump_path);
    const index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(index_path);
    const links_path = try std.fs.path.join(a, &.{ root, "wikibase-page-links.tsv" });
    defer a.free(links_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "abc" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = "0\t1\tLinked\t\t1\t11\t2024-01-01T00:00:00Z\tEditor\twikitext\t0\t1\t0\n" ++
        "1\t1\tUnlinked\t\t2\t22\t2024-01-01T00:00:00Z\tEditor\twikitext\t0\t1\t0\n" ++
        "2\t1\tUncovered\t\t3\t33\t2024-01-01T00:00:00Z\tEditor\twikitext\t0\t1\t0\n" });
    {
        var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), dump_path);
        defer provider.deinit();
        try std.testing.expect(provider.api().wikibase_page_entity_id == null);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = links_path, .data = "# wikidict-wikibase-page-links-v1\tpartial\n1\tQ1\n2\t-\n# end\t2\n" });
    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), dump_path);
    defer provider.deinit();
    const get = provider.api().wikibase_page_entity_id.?;
    try std.testing.expectEqualStrings("Q1", (try get(&provider, "Linked")).?);
    try std.testing.expect((try get(&provider, "Unlinked")) == null);
    try std.testing.expectError(error.WikibasePageLinkSnapshotMissing, get(&provider, "Uncovered"));
    try std.testing.expectError(error.WikibasePageLinkSnapshotMissing, get(&provider, "Unknown"));
}

const entity_test_headers = "# wikidict-wikibase-entities-v1\n# wiki=enwiktionary\n# date=20261001\n# content-language=en\n# repository=https://www.wikidata.org\n# profile=complete-entities-v1\n";
const terms_test_headers = "# wikidict-wikibase-entity-terms-v1\n# wiki=enwiktionary\n# date=20261001\n# content-language=en\n# repository=https://www.wikidata.org\n# profile=resolved-default-terms-v1\n";
const fallback_test_headers = "# wikidict-language-fallbacks-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\n# mode\tstrict\n";
const message_test_headers = "# wikidict-interface-messages-v1\n# wiki\tenwiktionary\n# dump-date\t20261001\n# content-language\ten\n";


test "packed structured Wikibase rows preserve redirects terms UTF8 and complete gzip framing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const ns = try lua_program.namespace_registry.englishTestRegistry();
    const entity_a = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xce\x3b\x4e\x03\x31\x10\x00\xd0\x3a\x9c\x02\x99\x96\xfc\xb6\xa0\x88\x94\x82\x82\x03\xa4\xa1\x37\x89\x09\x16\x9b\xdd\xd5\xae\x21\x8a\x72\x79\x1c\x3a\x0e\x40\xf7\x5e\x61\xcf\x8c\x67\x34\x7e\xb8\x3f\xe7\xcf\x7c\xc8\xfb\x32\xbf\x05\x6f\x71\x4a\xf3\xd4\x95\x5c\x72\x9a\xe6\xdf\xeb\xbb\x87\xdf\xf7\x6d\xea\xea\x55\x72\xdf\xc5\xf1\x52\x6b\x87\x58\xd2\xb6\x59\x35\x4f\xeb\xd5\xea\xd6\xb3\xef\xbb\x52\xa7\xe6\x6d\xec\x8e\x5f\xf1\x98\x6a\x7f\xad\x8e\x69\xe8\xa7\x5c\xfa\xf1\xb2\xfd\x28\x65\x98\x36\xcb\xe5\xf9\x7c\x5e\xfc\x2e\x8c\x25\x2e\xfa\xf1\x58\xbb\x86\xb1\x7f\xcf\x6d\xda\xee\xfb\xd3\xd0\xa6\xf2\x77\xfd\x6e\x3d\x7b\x99\xed\x9a\xd9\x35\xe4\x43\xd8\x84\x5d\x13\x1e\x43\xb9\x0c\xa9\xc6\xb9\xa4\x53\xcd\xa6\xfd\x47\x3a\xc5\xd7\x34\x4e\xf5\x77\x61\xd3\x3c\x86\x36\xbe\xa5\x76\x0a\x9b\x6b\x48\xdd\xed\xfc\x8e\xed\xd7\x6d\xe0\x19\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xf8\x57\x3f\xc8\x76\x6d\xc2\x57\x89\x00\x00";
    const entity_b = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\x31\x01\x00\x20\x0c\x03\xb0\x7b\x93\x81\x0b\xce\x09\xe0\x40\x50\xbd\x23\x84\x24\x33\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xc0\x8f\x56\x92\xbe\xbb\x4e\x55\x3f\x2a\x8e\x76\xcd\x10\x89\x00\x00";
    const terms = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x55\x8f\xc1\x6a\xc3\x30\x0c\x86\xcf\xce\x53\x0c\xf7\x5a\xb7\x49\x0e\x83\x05\x72\xdc\x71\x87\x3c\x82\x6a\x2b\x99\x99\x66\x07\x59\x4e\x08\xa5\x0f\xd4\xe7\xe8\x8b\xcd\x29\x8c\xb1\x93\xa4\x8f\x4f\xfc\xd2\xe1\x65\xf5\x5f\xde\x79\x2b\x66\x6f\x2e\x90\xd0\x60\x10\x2f\x9b\x11\xe4\xef\x64\x96\xa6\x3a\x3c\x9d\x1e\x43\x29\xe2\x63\x00\xde\x0a\x73\x20\xd8\xb7\x75\xfb\xda\xd4\xf5\xee\xd8\x18\xa4\x6c\x1a\x82\x30\x65\x98\xb0\xf8\x85\x32\xce\x31\x79\x89\xbc\xf5\x9f\x22\x73\xea\xce\xe7\x75\x5d\x4f\xcf\x50\x10\x38\x45\x9e\x8a\x35\x73\x1c\x3d\x61\xcf\x98\x22\x2d\xe8\x8c\xc3\x11\x32\xc9\xdf\x0d\x43\xa3\xde\xd5\xd0\xaa\xab\x26\xb8\x20\xe9\xee\xaa\x17\xa0\x8c\xba\xd3\x16\xc6\xc7\x5d\x1f\xf5\x6f\x70\x41\x23\x97\x39\xc5\xcc\x16\xcd\x7f\x7c\x3b\x6a\x87\xc9\xb2\x9f\xf7\x4f\x74\x17\x32\xd1\xad\x1a\xde\xd4\x87\x52\xd5\x0f\x38\xc2\x12\x1d\x0d\x01\x00\x00";
    const wrong_terms = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x55\x8f\xc1\x6a\xc3\x30\x0c\x86\xcf\xce\x53\x0c\xf5\x5a\xb7\x49\x07\x83\x05\x72\xdc\x71\x87\x3c\x82\x6a\x2b\x99\x99\x6b\x07\x59\x4e\x08\xa5\x0f\xd4\xe7\xe8\x8b\xcd\x29\x8c\xb1\x93\xa4\x8f\x4f\xfc\xd2\xee\x65\x71\xdf\xce\x3a\x23\x7a\x6b\xce\x98\x48\x53\x10\x27\xab\x16\xe2\x4b\xd2\x73\x53\xed\x9e\x4e\x47\xa1\x14\x71\x31\x20\xaf\x85\x59\x14\xea\x4e\xf5\xe9\xad\xa9\xeb\xcd\x31\x31\x48\xd9\xd4\x1e\xc3\x98\x71\xa4\xe2\x17\xca\x34\xc5\xe4\x24\xf2\xda\x7d\x89\x4c\xa9\x3d\x1e\x97\x65\x39\x3c\x43\x51\xf0\x10\x79\x2c\xd6\xc4\x71\x70\x9e\x3a\xa6\x14\xfd\x4c\x56\x5b\x1a\x30\x7b\xf9\xbb\xa1\x6f\xd4\x87\xea\x5f\xd5\x15\x3c\x9e\xc9\x43\x7b\x85\x19\x7d\x26\x68\xc1\xe0\xf0\xb8\xc3\x1e\x7e\x83\x0b\x1a\xb8\xcc\x29\x66\x36\xa4\xff\xe3\xdb\x1e\x2c\x25\xc3\x6e\xda\x3e\x81\x36\x64\xef\x6f\x55\xff\xae\x3e\x95\xaa\x7e\x00\x94\xc3\x70\x7b\x0d\x01\x00\x00";
    const invalid_utf8 = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x55\x8f\xc1\x6a\xc3\x30\x0c\x86\xcf\xce\x53\x0c\xf7\x5a\xb7\x49\x0e\x83\x05\x72\xec\x71\x87\x3c\x82\x6a\x2b\x99\x99\x66\x07\x59\x4e\x08\xa5\xcf\xbe\x3a\x85\x32\x76\x92\xf4\xf1\x89\x5f\x3a\xbc\xad\xfe\xdb\x3b\x6f\xc5\xec\xcd\x15\x12\x1a\x0c\xe2\x65\x33\x82\xfc\x93\xcc\xd2\x54\x87\xa7\xd3\x63\x28\x45\x7c\x0c\xc0\x5b\x61\x0e\x04\xfb\xb6\x6e\xdf\x9b\xba\xde\x1d\x1b\x83\x94\x4d\x43\x10\xa6\x0c\x13\x16\xbf\x50\xc6\x39\x26\x2f\x91\xb7\xfe\x4b\x64\x4e\xdd\xf9\xbc\xae\xeb\xe9\x19\x0a\x02\xa7\xc8\x53\xb1\x66\x8e\xa3\x27\xec\x19\x53\xa4\x05\x9d\x71\x38\x42\x26\xf9\xbb\x61\x68\xd4\x45\x0d\xad\xba\x69\x82\x2b\x92\xee\x6e\x7a\x01\xca\xa8\x3b\x6d\x61\xfc\xd5\x47\xfd\xca\x2d\x64\xe4\x32\xa7\x98\xd9\xa2\xf9\x8f\xef\x47\xed\x30\x59\xf6\xf3\xfe\x88\xee\x42\x26\xba\x57\xc3\x87\xfa\x54\xaa\x7a\x00\x34\xd6\x80\x9a\x0c\x01\x00\x00";
    const duplicate_entities = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xd0\xb1\x6e\xdb\x30\x10\x00\xd0\x59\xfe\x8a\x82\x59\xed\x24\xd6\x50\x20\x02\x3c\x64\xc8\x98\x41\x4b\x76\xc6\x66\x13\xa2\xb2\x64\x48\x74\x0c\xc3\xf0\xbf\x57\xce\xd6\x3d\xe3\x7b\x03\x79\x3c\xde\xe1\x08\xde\xfd\x3a\xe5\xbf\x79\x97\xb7\x65\x75\x0b\xde\xe3\x94\x56\xa9\x2f\xb9\xe4\x34\xad\xbe\xd6\x8b\xbb\xef\xfb\x4d\xea\xe7\xad\xe4\xa1\x8f\xe3\x79\xce\xed\x62\x49\x9b\xfa\xb1\xfe\xbd\x7e\x7c\xbc\xd5\x6c\x87\xbe\xcc\x5d\xab\x2e\xf6\x1f\xc7\xf8\x91\xe6\xfa\x39\x3b\xa6\xc3\x30\xe5\x32\x8c\xe7\xcd\x67\x29\x87\xa9\x79\x78\x38\x9d\x4e\xf7\xdf\x03\x63\x89\xf7\xc3\xf8\x31\x57\x1d\xc6\xe1\x4f\xee\xd2\x66\x3b\xec\x0f\x5d\x2a\xff\x8f\x6f\xd7\xd5\x4b\xd5\xd6\xd5\x25\xe4\x5d\x68\x42\x5b\x87\x65\x28\xe7\x43\x9a\xe3\x5c\xd2\x7e\x3e\x4d\xdb\xcf\xb4\x8f\x6f\x69\x9c\xe6\xd7\x85\xa6\x5e\x86\x2e\xbe\xa7\x6e\x0a\xcd\x25\xa4\xfe\xb6\x7e\xc5\xee\x78\x6b\x78\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x7e\x5c\xb8\x5e\xaf\x8b\xf6\xa9\x7a\xad\xaa\x45\xbb\xae\x5e\xaa\xb6\xae\x2e\x21\xef\x42\x13\xda\x3a\x2c\x43\x39\x1f\xd2\x1c\xe7\x92\xf6\xf3\x69\xda\x7e\xa6\x7d\x7c\x4b\xe3\x94\x87\x3e\x34\xf5\x32\x74\xf1\x3d\x75\x53\x68\x2e\x21\xf5\xb7\xf5\x2b\x76\xc7\x5b\x83\x9f\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x9f\x17\xae\xd7\xeb\xa2\x7d\xaa\x5e\xab\x6a\xf1\x0f\xb9\xba\xe2\x14\x2f\x24\x02\x00";

    const entities = entity_a ++ entity_b;
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = entities });
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entity-terms.tsv", .data = terms });
    {
        var provider = try Provider.init(io, a, root, ns, "unused-dump.xml");
        defer provider.deinit();
        const api = provider.api();
        const redirected = try api.wikibase_entity.?(&provider, "Q1");
        const prefix = "{\"id\":\"Q2\",\"type\":\"item\",\"schemaVersion\":2,\"labels\":{\"en\":{\"value\":\"";
        const suffix = "\"}}}";
        const source = redirected.source.?;
        try std.testing.expectEqual(prefix.len + 70000 + suffix.len, source.len);
        try std.testing.expect(std.mem.startsWith(u8, source, prefix));
        try std.testing.expect(std.mem.endsWith(u8, source, suffix));
        for (source[prefix.len .. source.len - suffix.len]) |value| try std.testing.expectEqual(@as(u8, 'A'), value);
        try std.testing.expect((try api.wikibase_entity.?(&provider, "Q9")).source == null);
        try std.testing.expectError(error.WikibaseEntitySnapshotMissing, api.wikibase_entity.?(&provider, "Q404"));
        const label = (try api.wikibase_entity_terms.?(&provider, "Q1")).label.?;
        try std.testing.expectEqualStrings("café", label.value);
        try std.testing.expectEqualStrings("fr", label.source_language.?);
        try std.testing.expect((try api.wikibase_entity_terms.?(&provider, "Q9")).label == null);
    }
    for ([_][]const u8{ wrong_terms, invalid_utf8 }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entity-terms.tsv", .data = bad });
        try std.testing.expectError(error.InvalidWikibaseEntityTermSnapshot, Provider.init(io, a, root, ns, "unused-dump.xml"));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entity-terms.tsv", .data = terms });
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = duplicate_entities });
    try std.testing.expectError(error.DuplicateWikibaseEntity, Provider.init(io, a, root, ns, "unused-dump.xml"));
    var corrupted = entities.*;
    for ([_]usize{ 4, 8 }) |trailer_offset| {
        corrupted[corrupted.len - trailer_offset] ^= 1;
        try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = &corrupted });
        try std.testing.expectError(error.InvalidFigureGzip, Provider.init(io, a, root, ns, "unused-dump.xml"));
        corrupted[corrupted.len - trailer_offset] ^= 1;
    }
    for ([_][]const u8{ entities[0 .. entities.len - 1], entities ++ "nonmember" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = bad });
        try std.testing.expectError(error.InvalidFigureGzip, Provider.init(io, a, root, ns, "unused-dump.xml"));
    }
}

test "provider structured entities preserve redirects missing records resolved terms and strict fallbacks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = entity_test_headers ++
        "L1\tE\tL1\t{\"id\":\"L1\",\"type\":\"lexeme\",\"schemaVersion\":2,\"lemmas\":{\"en\":{\"language\":\"en\",\"value\":\"word\"}}}\n" ++
        "L2\tE\tL1\t{\"id\":\"L1\",\"type\":\"lexeme\",\"schemaVersion\":2}\n" ++
        "Q1\tE\tQ1\t{\"id\":\"Q1\",\"type\":\"item\",\"schemaVersion\":2}\nL9\tM\t\t\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entity-terms.tsv", .data = terms_test_headers ++
        "Q1\tE\tQ1\t{\"label\":{\"value\":\"caf\\u00e9\",\"language\":\"fr\",\"source-language\":\"fr\"},\"description\":null}\nL9\tM\t\t\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "language-fallbacks.tsv", .data = fallback_test_headers ++ "en\t\nfr\tde\ten\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "interface-messages.tsv", .data = message_test_headers ++ "en\tComma-separator\tV\t, \\t\n" ++ "en\tmissing\tM\n" ++ "en\tempty\tV\t\n" });
    {
        var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
        defer provider.deinit();
        const api = provider.api();
        const get = api.wikibase_entity.?;
        try std.testing.expect(std.mem.indexOf(u8, (try get(&provider, "L2")).source.?, "\"id\":\"L1\"") != null);
        try std.testing.expect((try get(&provider, "L9")).source == null);
        try std.testing.expectError(error.WikibaseEntitySnapshotMissing, get(&provider, "L404"));
        const term = (try api.wikibase_entity_terms.?(&provider, "Q1")).label.?;
        try std.testing.expectEqualStrings("café", term.value);
        try std.testing.expectEqualStrings("fr", term.language);
        try std.testing.expectEqualStrings("fr", term.source_language.?);
        try std.testing.expect((try api.wikibase_entity_terms.?(&provider, "L9")).label == null);
        try std.testing.expectError(error.WikibaseEntityTermSnapshotMissing, api.wikibase_entity_terms.?(&provider, "L1"));
        try std.testing.expectEqual(@as(usize, 0), (try api.language_fallbacks.?(&provider, "en")).len);
        const fallbacks = try api.language_fallbacks.?(&provider, "fr");
        try std.testing.expectEqual(@as(usize, 2), fallbacks.len);
        try std.testing.expectEqualStrings("de", fallbacks[0]);
        try std.testing.expectEqualStrings("en", fallbacks[1]);
        try std.testing.expectError(error.LanguageFallbackSnapshotMissing, api.language_fallbacks.?(&provider, "ar"));
        const message = (try api.interface_message.?(&provider, a, "en", "Comma-separator")).?;
        defer a.free(message.source.?);
        try std.testing.expectEqualStrings(", \t", message.source.?);
        try std.testing.expect((try api.interface_message.?(&provider, a, "en", "Missing")).?.source == null);
        const empty_message = (try api.interface_message.?(&provider, a, "en", "Empty")).?;
        defer a.free(empty_message.source.?);
        try std.testing.expectEqualStrings("", empty_message.source.?);
        try std.testing.expectError(error.InterfaceMessageSnapshotMissing, api.interface_message.?(&provider, a, "en", "Unknown"));
    }
    try std.testing.checkAllAllocationFailures(a, struct {
        fn load(backing: A, directory: []const u8) !void {
            // JSON arenas can grow in place depending on the backing heap's
            // layout. Disable resizing so the exhaustive allocation sweep has
            // the same allocation points in its baseline and failing runs.
            var no_resize = std.testing.FailingAllocator.init(backing, .{ .resize_fail_index = 0 });
            var provider = try Provider.init(std.testing.io, no_resize.allocator(), directory, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
            defer provider.deinit();
        }
    }.load, .{root});
}

test "provider parsed backing survives relocation preserves Q redirects and bypasses capped admission" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = entity_test_headers ++
        "Q1\tE\tQ1\t{\"id\":\"Q1\",\"type\":\"item\",\"schemaVersion\":2,\"labels\":{\"en\":{\"value\":\"first\"}}}\n" ++
        "Q2\tE\tQ1\t{\"id\":\"Q1\",\"type\":\"item\",\"schemaVersion\":2,\"labels\":{\"en\":{\"value\":\"redirect row\"}}}\n" ++
        "P1\tE\tP1\t{\"id\":\"P1\",\"type\":\"property\",\"schemaVersion\":2}\n" ++
        "L1\tE\tL1\t{\"id\":\"L1\",\"type\":\"lexeme\",\"schemaVersion\":2}\nQ9\tM\t\t\n" });
    var provider = try struct {
        fn relocated(allocator: A, directory: []const u8) !Provider {
            var original = try Provider.init(std.testing.io, allocator, directory, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
            errdefer original.deinit();
            _ = try Provider.wikibaseEntity(&original, "Q1");
            return original;
        }
    }.relocated(a, root);
    defer provider.deinit();
    const first = try Provider.wikibaseEntity(&provider, "Q1");
    try std.testing.expect(first.parsed != null and first.parsed_numbers_validated);
    try std.testing.expect((try Provider.wikibaseEntity(&provider, "Q1")).parsed.? == first.parsed.?);
    const redirect = try Provider.wikibaseEntity(&provider, "Q2");
    try std.testing.expect(redirect.parsed.? != first.parsed.?);
    try std.testing.expectEqualStrings("redirect row", redirect.parsed.?.object.get("labels").?.object.get("en").?.object.get("value").?.string);
    try std.testing.expect((try Provider.wikibaseEntity(&provider, "P1")).parsed != null);
    const lexeme = try Provider.wikibaseEntity(&provider, "L1");
    try std.testing.expect(lexeme.parsed == null and !lexeme.parsed_numbers_validated);
    const missing = try Provider.wikibaseEntity(&provider, "Q9");
    try std.testing.expect(missing.source == null and missing.parsed == null and !missing.parsed_numbers_validated);
    try std.testing.expectError(error.WikibaseEntitySnapshotMissing, Provider.wikibaseEntity(&provider, "Q404"));
    provider.wikibase_entity_cache.?.destroy();
    provider.wikibase_entity_cache = null;
    provider.wikibase_entity_cache = try WikibaseEntityCache.create(a, @sizeOf(WikibaseEntityCache), WikibaseEntityCache.max_entries);
    const raw = try Provider.wikibaseEntity(&provider, "Q1");
    try std.testing.expect(raw.parsed == null and !raw.parsed_numbers_validated);
    try std.testing.expectEqualStrings(first.source.?, raw.source.?);
    try std.testing.expect((try Provider.wikibaseEntity(&provider, "Q1")).parsed == null);
    try std.testing.expectEqual(@as(u64, 1), provider.wikibase_entity_cache.?.allocation_bypasses);
}

test "structured entity provider rejects inconsistent identity duplicate rows and payloads" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const cases = .{
        .{ entity_test_headers ++ "Q1\tE\tQ1\t{\"id\":\"Q2\",\"type\":\"item\",\"schemaVersion\":2}\n", error.InvalidWikibaseEntitySnapshot },
        .{ entity_test_headers ++ "Q1\tM\tQ1\t\n", error.InvalidWikibaseEntitySnapshot },
        .{ entity_test_headers ++ "Q1\tM\t\t\nQ1\tM\t\t\n", error.DuplicateWikibaseEntity },
        .{ "# wikidict-wikibase-entities-v1\n# wiki=arwiktionary\n", error.InvalidSnapshotIdentity },
    };
    inline for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = case[0] });
        try std.testing.expectError(case[1], Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml"));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entities.tsv", .data = entity_test_headers ++ "Q1\tM\t\t\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wikibase-entity-terms.tsv", .data = terms_test_headers ++ "Q1\tE\tQ1\t{\"label\":null,\"description\":null}\n" });
    try std.testing.expectError(error.InvalidWikibaseEntityTermSnapshot, Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml"));
}

test "provider message key normalization preserves suffix case and rejects duplicate aliases" {
    const a = std.testing.allocator;
    const normalized = try messageLookupKey(a, "ar", "A mixedCase");
    defer a.free(normalized);
    try std.testing.expectEqualStrings("ar\ta_mixedCase", normalized);
    try std.testing.expectError(error.UnsupportedInterfaceMessageKey, messageLookupKey(a, "ar", "أ"));
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "interface-messages.tsv", .data = message_test_headers ++ "ar\tAnd\tV\tو\nar\tand\tV\tو\n" });
    try std.testing.expectError(error.DuplicateInterfaceMessage, Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml"));
}

test "provider loads exact Wikibase sitelinks and fails closed on unknown pairs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshot_path = try std.fs.path.join(a, &.{ root, "wikibase-sitelinks.tsv" });
    defer a.free(snapshot_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "# entity_id\tglobal_site_id\tpage_title\n" ++
            "Q42\tenwiki\tDouglas Adams\n" ++
            "Q42\t*\t\n" ++
            "Q1\tenwiktionary\t\n" ++
            "Q2\tenwiki\tExample\n",
    });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
    defer provider.deinit();
    const get = provider.api().wikibase_sitelink orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("Douglas Adams", (try get(&provider, "Q42", "enwiki")).?);
    try std.testing.expect((try get(&provider, "Q42", "dewiki")) == null);
    try std.testing.expect((try get(&provider, "Q1", "enwiktionary")) == null);
    try std.testing.expectError(error.WikibaseSitelinkSnapshotMissing, get(&provider, "Q1", "dewiki"));
    try std.testing.expectError(error.WikibaseSitelinkSnapshotMissing, get(&provider, "Q2", "dewiki"));
    try std.testing.expectError(error.WikibaseSitelinkSnapshotMissing, get(&provider, "Q3", "enwiki"));
}

test "provider loads pinned Wikibase entity text and fails closed on unknown entities" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshot_path = try std.fs.path.join(a, &.{ root, "wikibase-entity-text.tsv" });
    defer a.free(snapshot_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "# entity_id\tlabel\tdescription\n" ++
            "Q42\tDouglas Adams\tEnglish writer and humorist\n" ++
            "Q1\t\tuniverse\n" ++
            "Q2\tEarth\t\n",
    });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
    defer provider.deinit();
    const get = provider.api().wikibase_entity_text orelse return error.TestExpectedEqual;
    const q42 = try get(&provider, "Q42");
    try std.testing.expectEqualStrings("Douglas Adams", q42.label.?);
    try std.testing.expectEqualStrings("English writer and humorist", q42.description.?);
    const q1 = try get(&provider, "Q1");
    try std.testing.expect(q1.label == null);
    try std.testing.expectEqualStrings("universe", q1.description.?);
    const q2 = try get(&provider, "Q2");
    try std.testing.expectEqualStrings("Earth", q2.label.?);
    try std.testing.expect(q2.description == null);
    try std.testing.expectError(error.WikibaseEntityTextSnapshotMissing, get(&provider, "Q3"));
}

test "provider loads pinned category tree members and fails closed on unknown categories" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshot_path = try std.fs.path.join(a, &.{ root, "category-tree.tsv" });
    defer a.free(snapshot_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "# category_db_key\tpage_title_1...\n" ++
            "English_terms_prefixed_with_un-\tmain\tunable\tunclear\n" ++
            "English_terms_prefixed_with_un-\tpages\tCategory:Child\tTalk:unable\tunable\n" ++
            "Empty_category\tmain\n",
    });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
    defer provider.deinit();
    const get = provider.api().category_tree orelse return error.TestExpectedEqual;
    const members = try get(&provider, a, "English_terms_prefixed_with_un-", .main);
    defer a.free(members);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqualStrings("unable", members[0]);
    try std.testing.expectEqualStrings("unclear", members[1]);
    const all_pages = try get(&provider, a, "English_terms_prefixed_with_un-", .pages);
    defer a.free(all_pages);
    try std.testing.expectEqual(@as(usize, 3), all_pages.len);
    try std.testing.expectEqualStrings("Category:Child", all_pages[0]);
    try std.testing.expectEqualStrings("Talk:unable", all_pages[1]);
    try std.testing.expectError(error.CategoryTreeSnapshotMissing, get(&provider, a, "Empty_category", .pages));
    const empty = try get(&provider, a, "Empty_category", .main);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(error.CategoryTreeSnapshotMissing, get(&provider, a, "Missing_category", .pages));
}

test "packed category tree checkpoints retain borrowed answers and release scoped answers" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const archive = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\xb1\x0d\x83\x30\x10\x00\xc0\xfa\xbd\x06\x5b\xa4\x03\x26\xb1\x82\x43\x2c\x25\x80\xb0\x8b\xb0\x7d\xd6\xa0\xb8\xbb\xe1\x07\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xc0\x2d\xa5\x31\xbe\xb9\x6e\xf1\xaa\x67\xeb\xd1\xca\x73\xdf\x96\x34\x5c\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xdc\x52\x9a\xe2\xc8\x6b\x69\x31\xe7\x5e\xd6\xfd\xbc\x1e\xf3\xbb\x7e\x96\x98\x4a\xcf\xe9\x0f\x02\xf2\xba\x2b\xb4\x4f\x12\x00" ++ "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x73\xe6\xcc\x4d\xcc\xcc\xe3\x02\x00\x50\x9d\x15\x71\x07\x00\x00\x00";
    try tmp.dir.writeFile(io, .{ .sub_path="category-tree.tsv", .data=archive });
    const registry = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, registry, "unused-dump.xml");
        defer provider.deinit();
        const api = provider.api();
        const borrowed = try api.category_tree.?(api.ctx, a, "A", .main);
        defer a.free(borrowed);
        try std.testing.expectEqual(@as(usize,2), provider.packed_tree.?.checkpoints.items.len);
        for (0..2) |_| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const items = try api.category_tree_scoped.?(api.ctx, arena.allocator(), "B", .pages);
            try std.testing.expectEqualStrings("Category:Child", items[0]);
            try std.testing.expectEqualStrings("Beta", items[1]);
            try std.testing.expectEqual(@as(usize,0),(try api.category_tree_scoped.?(api.ctx, arena.allocator(), "C", .main)).len);
            try std.testing.expectError(error.CategoryTreeSnapshotMissing, api.category_tree_scoped.?(api.ctx, arena.allocator(), "C", .pages));
            try std.testing.expectEqual(@as(usize,1),provider.packed_tree.?.queried.count());
        }
        try std.testing.expectEqualStrings("first",borrowed[0]);
        try std.testing.expectEqualStrings("second",borrowed[1]);
        // Deliberately collapse the fingerprint bucket. Exact decoded keys must
        // still distinguish cached, uncached, and absent scopes.
        const entries = provider.packed_tree.?.rows.items;
        for (entries) |*entry| entry.hash = std.hash.Wyhash.hash(0,"B\tpages");
        var scoped = std.heap.ArenaAllocator.init(a);
        defer scoped.deinit();
        const collision = try api.category_tree_scoped.?(api.ctx, scoped.allocator(), "B", .pages);
        try std.testing.expectEqualStrings("Category:Child",collision[0]);
        try std.testing.expectEqualStrings("Beta",collision[1]);
        for (entries) |*entry| entry.hash = std.hash.Wyhash.hash(0,"missing\tmain");
        try std.testing.expectError(error.CategoryTreeSnapshotMissing,
            api.category_tree_scoped.?(api.ctx, scoped.allocator(), "missing", .main));
        try tmp.dir.writeFile(io,.{ .sub_path="replacement", .data=archive });
        try tmp.dir.rename("replacement", tmp.dir, "category-tree.tsv", io);
        try std.testing.expectError(error.CategoryTreeSourceChanged,api.category_tree.?(api.ctx,a,"A",.main));
    }
    try tmp.dir.writeFile(io, .{ .sub_path="category-tree.tsv", .data=archive ++ "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x73\xe6\xcc\x4d\xcc\xcc\xe3\x02\x00\x50\x9d\x15\x71\x07\x00\x00\x00" });
    try std.testing.expectError(error.DuplicateCategoryTree, Provider.init(io,a,root,registry,"unused-dump.xml"));
    for ([_][]const u8{ archive[0..archive.len-1],archive ++ "tail" }) |bad| {
        try tmp.dir.writeFile(io,.{ .sub_path="category-tree.tsv",.data=bad });
        try std.testing.expectError(error.InvalidFigureGzip,Provider.init(io,a,root,registry,"unused-dump.xml"));
    }
}

test "provider loads complete known-language registry" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshot_path = try std.fs.path.join(a, &.{ root, "language-registry.tsv" });
    defer a.free(snapshot_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "# wikidict-language-registry-v2\n" ++
            "# content-language\tes\n" ++
            "# mediawiki\n" ++
            "en\tEnglish\ten\teng\n" ++
            "es\tespañol\tEspañol\tes\tspa\n" ++
            "# iso-639-3\n" ++
            "aiw\tAari\taiw\n",
    });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
    defer provider.deinit();
    const known = provider.api().language_known_tag orelse return error.TestExpectedEqual;
    try std.testing.expect(try known(&provider, "en"));
    try std.testing.expect(try known(&provider, "es"));
    try std.testing.expect(!try known(&provider, "zz-invalid"));
    try std.testing.expect(!try known(&provider, "aiw"));
}

test "provider loads pinned file metadata and fails closed on unknown files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshot_path = try std.fs.path.join(a, &.{ root, "file-metadata.tsv" });
    defer a.free(snapshot_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "# title\texists\twidth\theight\n" ++
            "File:Example.svg\t1\t640\t480\n" ++
            "File:Missing.svg\t0\t0\t0\n",
    });

    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
    defer provider.deinit();
    const get = provider.api().file_metadata orelse return error.TestExpectedEqual;
    const existing = try get(&provider, "File:Example.svg");
    try std.testing.expect(existing.exists);
    try std.testing.expectEqual(@as(u32, 640), existing.width);
    try std.testing.expectEqual(@as(u32, 480), existing.height);
    const missing = try get(&provider, "File:Missing.svg");
    try std.testing.expect(!missing.exists);
    try std.testing.expectError(error.FileMetadataSnapshotMissing, get(&provider, "File:Unknown.svg"));
    try std.testing.expect(try Provider.exists(&provider, "Media:Example.svg"));
    try std.testing.expect(!try Provider.exists(&provider, "Media:Missing.svg"));
    try std.testing.expectError(error.FileMetadataSnapshotMissing, Provider.exists(&provider, "Media:Unknown.svg"));
}

test "file metadata normalizes edition aliases and frees owned keys on failure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshot_path = try std.fs.path.join(a, &.{ root, "file-metadata.tsv" });
    defer a.free(snapshot_path);
    var registry = try lua_program.namespace_registry.Registry.init(a, lua_program.namespace_registry.french_test_fixture);
    defer registry.deinit();
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "Image:Example.svg\t1\t640\t480\nFichier:Missing.svg\t0\t0\t0\n",
    });
    {
        var provider = try Provider.init(io, a, root, &registry, "unused-dump.xml");
        defer provider.deinit();
        const get = provider.api().file_metadata orelse return error.TestExpectedEqual;
        for ([_][]const u8{ "Fichier:Example.svg", "File:Example.svg", "Image:Example.svg", "Média:Example.svg", "Media:Example.svg" }) |title| {
            const metadata = try get(&provider, title);
            try std.testing.expect(metadata.exists);
            try std.testing.expectEqual(@as(u32, 640), metadata.width);
            try std.testing.expectEqual(@as(u32, 480), metadata.height);
        }
        try std.testing.expect(try Provider.exists(&provider, "Média:Example.svg"));
        try std.testing.expect(try Provider.exists(&provider, "Media:Example.svg"));
        try std.testing.expect(!try Provider.exists(&provider, "Média:Missing.svg"));
        try std.testing.expect(!try Provider.exists(&provider, "Media:Missing.svg"));
        try std.testing.expectError(error.FileMetadataSnapshotMissing, get(&provider, "Fichier:Unknown.svg"));
        try std.testing.expectError(error.FileMetadataSnapshotMissing, Provider.exists(&provider, "Média:Unknown.svg"));
    }
    try std.testing.checkAllAllocationFailures(a, struct {
        fn load(backing: A, directory: []const u8, catalog: *const lua_program.namespace_registry.Registry) !void {
            var provider = try Provider.init(std.testing.io, backing, directory, catalog, "unused-dump.xml");
            defer provider.deinit();
            try std.testing.expect((try Provider.fileMetadata(&provider, "File:Example.svg")).exists);
        }
    }.load, .{ root, &registry });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "Fichier:Example.svg\t1\t640\t480\nFile:Example.svg\t1\t640\t480\n",
    });
    try std.testing.expectError(error.DuplicateFileMetadata, Provider.init(io, a, root, &registry, "unused-dump.xml"));
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = snapshot_path,
        .data = "Catégorie:Example.svg\t1\t640\t480\n",
    });
    try std.testing.expectError(error.InvalidFileMetadataTitle, Provider.init(io, a, root, &registry, "unused-dump.xml"));
    try std.Io.Dir.cwd().deleteFile(io, snapshot_path);
    var unavailable = try Provider.init(io, a, root, &registry, "unused-dump.xml");
    defer unavailable.deinit();
    try std.testing.expect(unavailable.api().file_metadata == null);
    try std.testing.expectError(error.FileMetadataSnapshotMissing, Provider.exists(&unavailable, "Média:Example.svg"));
}

test "provider owns paths and separates raw content from redirect-following transclusion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump_path);
    const prefix = "prefix";
    const ordinary_raw = "A&amp;B";
    const template_raw = "lazy <noinclude>docs</noinclude>body";
    const alias_raw = "#REDIRECT [[Template:Lazy]]";
    const dump_bytes = prefix ++ ordinary_raw ++ template_raw ++ alias_raw;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = dump_bytes });
    const page_index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(page_index_path);
    const template_offset = prefix.len + ordinary_raw.len;
    const alias_offset = template_offset + template_raw.len;
    const page_index = try std.fmt.allocPrint(
        a,
        "{d}\t{d}\tOrdinary page\t\t1\t101\t2024-03-04T05:06:07Z\tAlice\twikitext\t0\t1\t1\n{d}\t{d}\tTemplate:Lazy\t\t2\t102\t2024-03-05T06:07:08Z\tBob\twikitext\t10\t1\t0\n{d}\t{d}\tTemplate:Alias\tTemplate:Lazy\t3\t103\t2024-03-06T07:08:09Z\t192.0.2.7\twikitext\t10\t1\t0",
        .{ prefix.len, ordinary_raw.len, template_offset, template_raw.len, alias_offset, alias_raw.len },
    );
    defer a.free(page_index);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = page_index_path, .data = page_index });

    const namespaces = try lua_program.namespace_registry.englishTestRegistry();
    const redirects_path = try std.fs.path.join(a, &.{ root, "page-redirects.tsv" });
    defer a.free(redirects_path);
    // This fixture explicitly supplies the SQL identity of page 3's redirect,
    // including the known empty fragment; XML alone does not prove that field.
    const redirects = try std.fmt.allocPrint(a, "# wikidict-page-redirects-v1\n# wiki\t{s}\n# dump-date\t{s}\n# sql-sha256\t0000000000000000000000000000000000000000000000000000000000000000\n3\t10\t4c617a79\t\t\n# end\t1\n", .{ namespaces.wiki, namespaces.dump_date });
    defer a.free(redirects);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = redirects_path, .data = redirects });

    const caller_root = try a.dupe(u8, root);
    defer a.free(caller_root);
    var provider = try Provider.init(io, a, caller_root, namespaces, dump_path);
    defer provider.deinit();
    @memset(caller_root, 'x');
    var page_arena = std.heap.ArenaAllocator.init(a);
    defer page_arena.deinit();
    const page_a = page_arena.allocator();
    try std.testing.expect((try provider.lookup(page_a, "Missing page", false)) == null);
    const raw_alias = (try provider.lookup(page_a, "Template:Alias", true)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(alias_raw, raw_alias);
    const template_content = (try Provider.getTransclusion(&provider, page_a, "Template:Alias")) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(template_raw, template_content);
    // Provider bodies retain preprocessing boundaries until the expander consumes them.
    const template_body = (try Provider.getTransclusionBody(&provider, page_a, "Template:Alias")) orelse return error.TestExpectedEqual;
    defer if (!template_body.borrowed) page_a.free(template_body.text);
    try std.testing.expectEqualStrings("lazy <noinclude/>body", template_body.text);
    try std.testing.expectEqualStrings("Template:Lazy", template_body.title);
    const persistent_a = provider.a;
    var cache_alloc = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    provider.a = cache_alloc.allocator();
    const uncached_body = (try Provider.getTransclusionBody(&provider, page_a, "Template:Lazy")) orelse return error.TestExpectedEqual;
    provider.a = persistent_a;
    defer if (!uncached_body.borrowed) page_a.free(uncached_body.text);
    try std.testing.expect(!uncached_body.borrowed);
    try std.testing.expectEqualStrings("lazy <noinclude/>body", uncached_body.text);
    try std.testing.expectEqualStrings("Template:Lazy", uncached_body.title);
    const admitted_body = (try Provider.getTransclusionBody(&provider, page_a, "Template:Lazy")) orelse return error.TestExpectedEqual;
    try std.testing.expect(admitted_body.borrowed);
    try std.testing.expectEqualStrings("lazy <noinclude/>body", admitted_body.text);
    var no_alloc = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const cached_body = (try Provider.getTransclusionBody(&provider, no_alloc.allocator(), "Template:Alias")) orelse return error.TestExpectedEqual;
    try std.testing.expect(cached_body.borrowed);
    try std.testing.expectEqualStrings("lazy <noinclude/>body", cached_body.text);
    var borrowed_alloc = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    const borrowed_a = borrowed_alloc.allocator();
    const borrowed_template = (try provider.lookup(borrowed_a, "Template:Lazy", true)) orelse return error.TestExpectedEqual;
    defer borrowed_a.free(borrowed_template);
    try std.testing.expectEqualStrings(template_raw, borrowed_template);
    const template_page = (try provider.findPage("Template:Lazy")) orelse return error.TestExpectedEqual;
    try std.testing.expect(!provider.source_cache.contains(@intCast(template_page.ordinal)));
    var decoded_alloc = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, provider.lookup(decoded_alloc.allocator(), "Ordinary page", true));
    try std.testing.expectEqualStrings("Template:Lazy", (try Provider.redirectTarget(&provider, page_a, "Template:Alias")).?);
    try std.testing.expect((try Provider.redirectTarget(&provider, page_a, "Template:Lazy")) == null);
    const metadata = (try Provider.pageMetadata(&provider, "Ordinary page")).?;
    try std.testing.expectEqual(@as(u64, 1), metadata.page_id);
    try std.testing.expectEqual(@as(u64, 101), metadata.revision_id);
    try std.testing.expectEqualStrings("2024-03-04T05:06:07Z", metadata.revision_timestamp);
    try std.testing.expectEqualStrings("Alice", metadata.revision_user);
    try std.testing.expectEqualStrings("wikitext", metadata.content_model);
    try std.testing.expect(try Provider.exists(&provider, "Ordinary_page"));
    try std.testing.expectError(error.FileMetadataSnapshotMissing, Provider.exists(&provider, "Media:Remote.svg"));
    const main_content = (try provider.lookup(page_a, "Ordinary_page", true)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("A&B", main_content);
    // A decoded source hit still belongs to the caller and needs no dump read.
    const first_copy = (try provider.lookup(a, "Ordinary page", true)) orelse return error.TestExpectedEqual;
    defer a.free(first_copy);
    const saved_reader = provider.dump_reader;
    provider.dump_reader = null;
    const second_copy = blk: {
        defer provider.dump_reader = saved_reader;
        break :blk (try provider.lookup(a, "Ordinary page", true)) orelse return error.TestExpectedEqual;
    };
    defer a.free(second_copy);
    try std.testing.expectEqualStrings("A&B", second_copy);
    try std.testing.expect(first_copy.ptr != second_copy.ptr);
    try std.testing.expect(provider.source_cache_hits >= 2);
    try std.testing.expect(provider.source_cache_bytes <= max_source_cache_bytes);

    // The ordinal is unique only within the index; a changed revision must
    // never borrow bytes from an earlier index row.
    var changed_revision = (try provider.findPage("Ordinary page")) orelse return error.TestExpectedEqual;
    changed_revision.revision_id += 1;
    try std.testing.expect((try provider.cachedSource(a, changed_revision)) == null);
    try std.testing.expect(provider.api().interwiki_map == null);
}

test "decoded source cache evicts least recent entry at its entry bound" {
    var provider: Provider = .{ .io = std.testing.io, .a = std.testing.allocator, .root = "", .namespace_catalog = try lua_program.namespace_registry.englishTestRegistry() };
    defer {
        var entries = provider.source_cache.valueIterator();
        while (entries.next()) |entry| std.heap.smp_allocator.free(entry.bytes);
        provider.source_cache.deinit(std.heap.smp_allocator);
    }
    const page: CorpusPage = .{
        .title = "cached",
        .source = .{ .raw_xml = .{ .offset = 0, .len = 1 } },
        .page_id = 1,
        .revision_id = 1,
        .revision_timestamp = "",
        .revision_user = "",
        .content_model = "wikitext",
        .ns = 0,
        .ordinal = 0,
        .source_needs_decode = false,
    };
    for (0..max_source_cache_entries) |index| {
        var entry = page;
        entry.ordinal = index;
        entry.page_id = index + 1;
        provider.admitSource(entry, "x");
    }
    var hot = page;
    hot.ordinal = 0;
    const value = (try provider.cachedSource(std.testing.allocator, hot)) orelse return error.TestExpectedEqual;
    defer std.testing.allocator.free(value);
    var next = page;
    next.ordinal = max_source_cache_entries;
    next.page_id = max_source_cache_entries + 1;
    provider.admitSource(next, "y");
    try std.testing.expectEqual(@as(usize, max_source_cache_entries), provider.source_cache.count());
    try std.testing.expectEqual(@as(u64, 1), provider.source_cache_evicts);
    try std.testing.expect(provider.source_cache.contains(0));
    try std.testing.expect(!provider.source_cache.contains(1));
    try std.testing.expect(provider.source_cache_bytes <= max_source_cache_bytes);
}

test "decoded source cache respects byte budget and maximum entry size" {
    var provider: Provider = .{ .io = std.testing.io, .a = std.testing.allocator, .root = "", .namespace_catalog = try lua_program.namespace_registry.englishTestRegistry(), .source_cache_limit_bytes = 2 };
    defer {
        var entries = provider.source_cache.valueIterator();
        while (entries.next()) |entry| std.heap.smp_allocator.free(entry.bytes);
        provider.source_cache.deinit(std.heap.smp_allocator);
    }
    const page: CorpusPage = .{
        .title = "cached",
        .source = .{ .raw_xml = .{ .offset = 0, .len = 1 } },
        .page_id = 1,
        .revision_id = 1,
        .revision_timestamp = "",
        .revision_user = "",
        .content_model = "wikitext",
        .ns = 0,
        .ordinal = 0,
        .source_needs_decode = false,
    };
    provider.admitSource(page, "a");
    var second = page;
    second.ordinal = 1;
    provider.admitSource(second, "b");
    var third = page;
    third.ordinal = 2;
    provider.admitSource(third, "c");
    try std.testing.expectEqual(@as(usize, 2), provider.source_cache_bytes);
    try std.testing.expectEqual(@as(usize, 2), provider.source_cache.count());
    try std.testing.expect(!provider.source_cache.contains(0));
    try std.testing.expectEqual(@as(u64, 1), provider.source_cache_evicts);
    provider.admitSource(page, "abc");
    try std.testing.expectEqual(@as(usize, 2), provider.source_cache_bytes);
    provider.source_cache_limit_bytes = max_source_cache_bytes;
    const too_large = try std.testing.allocator.alloc(u8, max_source_cache_entry_bytes + 1);
    defer std.testing.allocator.free(too_large);
    provider.admitSource(page, too_large);
    try std.testing.expect(!provider.source_cache.contains(0));
    try std.testing.expectEqual(@as(usize, 2), provider.source_cache_bytes);
}

test "provider exposes immutable date numbering and distinguishes absent unsupported and foreign captures" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expect(provider.api().date_numbering == null);
    }
    const path = try std.fs.path.join(a, &.{ root, "date-numbering.tsv" });
    defer a.free(path);
    const bytes = try std.fmt.allocPrint(a, "# wikidict-date-numbering-v1\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\n# timezone\tUTC\n# profiles\t2\n" ++
        "D\tbn\t০\t১\t২\t৩\t৪\t৫\t৬\t৭\t৮\t৯\n" ++
        "U\tzz\traw-control-mismatch\n", .{ catalog.wiki, catalog.dump_date, catalog.content_language });
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        const api = provider.api();
        const profile = try api.date_numbering.?(&provider, "bn");
        try std.testing.expectEqualStrings("০", profile.digits[0]);
        try std.testing.expectEqualStrings("UTC", profile.timezone);
        try std.testing.expectError(error.DateNumberingUnsupported, api.date_numbering.?(&provider, "zz"));
        try std.testing.expectError(error.DateNumberingSnapshotMissing, api.date_numbering.?(&provider, "en"));
        // The reader owns its source: replacing the mapped input cannot alter it.
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "# wikidict-date-numbering-v1\n# wiki\tforeignwiktionary\n" });
        try std.testing.expectEqualStrings("৯", (try api.date_numbering.?(&provider, "bn")).digits[9]);
    }
    try std.testing.expectError(error.InvalidDateNumberingSnapshot, Provider.init(io, a, root, catalog, "unused-dump.xml"));
}

test "provider exposes captured language profiles with exact single aliases and explicit direction" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expect(provider.api().language_names == null);
        try std.testing.expect(provider.api().language_name == null);
        try std.testing.expect(provider.api().language_direction == null);
        try std.testing.expect(provider.api().language_supported == null);
    }
    const path = try std.fs.path.join(a, &.{ root, "language-names.tsv" });
    defer a.free(path);
    const bytes = try std.fmt.allocPrint(a, "# wikidict-language-names-v1\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\n" ++
        "C\tar\tall\t2\nN\tar\tall\tar\tالعربية\nN\tar\tall\tals\tAlemannic\n" ++
        "C\tar\tsingle\t2\nN\tar\tsingle\tar\tالعربية\nN\tar\tsingle\tals\tالألمانية السويسرية\n" ++
        "C\t-\tdir\t2\nD\tar\trtl\nD\ten\tltr\nS\tnl\t1\nS\tfr\t0\n", .{ catalog.wiki, catalog.dump_date, catalog.content_language });
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
    defer provider.deinit();
    const api = provider.api();
    try std.testing.expectEqualStrings("Alemannic", (try api.language_names.?(&provider, "ar", .all))[1].name);
    try std.testing.expectEqualStrings("الألمانية السويسرية", try api.language_name.?(&provider, "als", "ar"));
    try std.testing.expectEqualStrings("", try api.language_name.?(&provider, "unknown", "ar"));
    try std.testing.expectEqual(lua_program.WikitextProvider.LanguageDirection.rtl, try api.language_direction.?(&provider, "ar"));
    try std.testing.expectError(error.LanguageNameSnapshotMissing, api.language_names.?(&provider, "fr", .all));
    try std.testing.expectError(error.LanguageDirectionSnapshotMissing, api.language_direction.?(&provider, "unknown"));
    try std.testing.expect(try api.language_supported.?(&provider, "nl"));
    try std.testing.expect(!try api.language_supported.?(&provider, "fr"));
    try std.testing.expectError(error.LanguageSupportSnapshotMissing, api.language_supported.?(&provider, "ar"));
}

test "provider exposes exact site server and rejects a different captured edition" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expect(provider.api().site_server == null);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = "{\"query\":{\"general\":{\"wikiid\":\"enwiktionary\",\"lang\":\"en\",\"server\":\"https://captured.example:8443\"}}}" });
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expectEqualStrings("https://captured.example:8443", provider.api().site_server.?);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = "{\"query\":{\"general\":{\"wikiid\":\"arwiktionary\",\"lang\":\"ar\",\"server\":\"//ar.wiktionary.org\"}}}" });
    try std.testing.expectError(error.SiteInfoIdentityMismatch, Provider.init(io, a, root, catalog, "unused-dump.xml"));
}

test "packed file metadata validates member boundaries, typed rows and final trailer before publication" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const registry = try lua_program.namespace_registry.englishTestRegistry();
    const first = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\x31\x0a\xc2\x30\x14\x00\xd0\x39\x3d\x85\xd0\x39\x62\x3b\xba\xb9\x78\x8f\x60\xd3\xf2\x31\xa5\x83\x41\x3d\xbe\xf7\x90\xf7\xde\x78\xfa\xc4\x33\x96\x78\xf4\xbc\x46\xab\x79\xaf\xbd\x2c\xa5\x97\xfc\x9e\x87\xf1\x0b\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x7f\x6d\xb8\x47\xab\xd7\x5b\x8b\xf2\x3a\x1f\xdb\x96\xa6\x74\x49\x3f\x17\x29\x72\x65\x0b\x80\x00\x00";
    const last = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x33\xe0\x74\x0c\x75\xf1\xf4\xe7\x74\xcb\xcc\x49\xb5\x72\x4c\x2e\x29\x4d\xcc\xd1\xcb\x4f\x4f\xe7\x02\xf3\xdd\xf3\xf3\x52\x41\x3c\x4e\x03\x30\xd4\xe5\xd4\x05\x00\xd7\x44\x03\xed\x2f\x00\x00\x00";
    const archive = first ++ last;
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = archive });
    {
        var provider = try Provider.init(io, a, root, registry, "unused-dump.xml");
        defer provider.deinit();
        const alias = try Provider.fileMetadata(&provider, "File:Alias.ogg");
        try std.testing.expectEqual(FileMetadata.MediaType.AUDIO, alias.media_type.?);
        try std.testing.expectEqualStrings("File:Actual.ogg", alias.canonical_title.?);
        try std.testing.expect(!(try Provider.fileMetadata(&provider, "File:Gone.ogg")).exists);
    }
    for ([_][]const u8{ archive[0 .. archive.len - 1], archive ++ "suffix" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = bad });
        try std.testing.expectError(error.InvalidFigureGzip, Provider.init(io, a, root, registry, "unused-dump.xml"));
    }
    var corrupt = archive.*;
    corrupt[corrupt.len - 8] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = &corrupt });
    try std.testing.expectError(error.InvalidFigureGzip, Provider.init(io, a, root, registry, "unused-dump.xml"));
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x53\x56\x28\xcf\xcc\xce\x4c\xc9\x4c\x2e\xd1\x4d\xcb\xcc\x49\xd5\xcd\x4d\x2d\x49\x4c\x49\x2c\x49\xd4\x2d\x33\xe2\x72\x03\x0a\x58\x39\xe6\x64\x26\x16\xeb\xe5\xa7\xa7\x73\x1a\x72\x1a\x00\x61\x52\x62\x0a\xa7\x2e\x17\x00\x8a\x59\xb6\x73\x37\x00\x00\x00" });
    try std.testing.expectError(error.InvalidFileMetadataSnapshot, Provider.init(io, a, root, registry, "unused-dump.xml"));
}

test "file metadata v2 owns canonical AUDIO identity and rejects malformed rows" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "file-metadata.tsv" });
    defer a.free(path);
    const registry = try lua_program.namespace_registry.englishTestRegistry();
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = "# wikidict-file-metadata-v2\nFile:Alias.ogg\t1\t0\t0\tAUDIO\tFile:Actual.ogg\nFile:Gone.ogg\t0\t0\t0\t-\t-\n",
    });
    {
        var provider = try Provider.init(io, a, root, registry, "unused-dump.xml");
        defer provider.deinit();
        const metadata = try Provider.fileMetadata(&provider, "File:Alias.ogg");
        try std.testing.expectEqual(FileMetadata.MediaType.AUDIO, metadata.media_type.?);
        try std.testing.expectEqualStrings("File:Actual.ogg", metadata.canonical_title.?);
        const gone = try Provider.fileMetadata(&provider, "File:Gone.ogg");
        try std.testing.expect(!gone.exists);
        try std.testing.expect(gone.canonical_title == null and gone.media_type == null);
    }
    try std.testing.checkAllAllocationFailures(a, struct {
        fn load(backing: A, directory: []const u8, catalog: *const lua_program.namespace_registry.Registry) !void {
            var provider = try Provider.init(std.testing.io, backing, directory, catalog, "unused-dump.xml");
            defer provider.deinit();
            const metadata = try Provider.fileMetadata(&provider, "File:Alias.ogg");
            try std.testing.expectEqualStrings("File:Actual.ogg", metadata.canonical_title.?);
        }
    }.load, .{ root, registry });
    for ([_][]const u8{
        "File:Alias.ogg\t1\t0\t0\tAUDIO\tFile:Actual.ogg\n", // Undeclared v2.
        "# wikidict-file-metadata-v2\nFile:Alias.ogg\t1\t0\t0\n",
        "# wikidict-file-metadata-v2\nFile:Alias.ogg\t1\t0\t0\taudio\tFile:Actual.ogg\n",
        "# wikidict-file-metadata-v2\nFile:Gone.ogg\t0\t0\t0\tAUDIO\tFile:Gone.ogg\n",
        "# wikidict-file-metadata-v2\nFile:Alias.ogg\t1\t0\t0\tAUDIO\t-\n",
        "# wikidict-file-metadata-v2\nFile:Alias.ogg\t1\t0\t0\tAUDIO\tImage:Actual.ogg\n",
    }) |bad| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bad });
        try std.testing.expectError(error.InvalidFileMetadataSnapshot, Provider.init(io, a, root, registry, "unused-dump.xml"));
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "File:Old.ogg\t1\t0\t0\n" });
    var legacy = try Provider.init(io, a, root, registry, "unused-dump.xml");
    defer legacy.deinit();
    const old = try Provider.fileMetadata(&legacy, "File:Old.ogg");
    try std.testing.expect(old.exists and old.media_type == null and old.canonical_title == null);
}

test "provider redirect metadata requires SQL fragments while transclusion stays title only" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const pa = arena.allocator();
    const root = try std.fmt.allocPrint(pa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const dump_path = try std.fs.path.join(pa, &.{ root, "dump.xml" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "target body" });
    const index_path = try std.fs.path.join(pa, &.{ root, "page-index.tsv" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = "0\t0\tTemplate:Alias\tTemplate:Target\t1\t11\t2026-10-01T00:00:00Z\tUser\twikitext\t10\t1\t0\n" ++
        "0\t11\tTemplate:Target\t\t2\t12\t2026-10-01T00:00:00Z\tUser\twikitext\t10\t1\t0\n" });
    const namespaces = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, namespaces, dump_path);
        defer provider.deinit();
        try std.testing.expectError(error.PageRedirectSnapshotMissing, Provider.redirectTarget(&provider, pa, "Template:Alias"));
        try std.testing.expect(try Provider.redirectTarget(&provider, pa, "Template:Target") == null);
    }
    const snapshot_path = try std.fs.path.join(pa, &.{ root, "page-redirects.tsv" });
    const source = try std.fmt.allocPrint(pa, "# wikidict-page-redirects-v1\n# wiki\t{s}\n# dump-date\t{s}\n# sql-sha256\t0000000000000000000000000000000000000000000000000000000000000000\n1\t10\t546172676574\t\t65cc81\n# end\t1\n", .{ namespaces.wiki, namespaces.dump_date });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snapshot_path, .data = source });
    var provider = try Provider.init(io, a, root, namespaces, dump_path);
    defer provider.deinit();
    try std.testing.expectEqualStrings("Template:Target#e\u{301}", (try Provider.redirectTarget(&provider, pa, "Template:Alias")).?);
    const body = (try Provider.getTransclusionBody(&provider, pa, "Template:Alias")).?;
    try std.testing.expectEqualStrings("Template:Target", body.title);
    try std.testing.expectEqualStrings("target body", body.text);
}

test "provider category formatting binds loaded counts and preserves owned strings" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expect(provider.api().category_statistics_formatted == null);
    }
    const namespace_hex = std.fmt.bytesToHex(catalog.source_sha256, .lower);
    const site = try std.fmt.allocPrint(a, "{{\"namespace_registry_sha256\":\"{s}\",\"query\":{{\"general\":{{\"wikiid\":\"enwiktionary\",\"lang\":\"en\",\"server\":\"//en.wiktionary.org\"}}}}}}", .{namespace_hex});
    defer a.free(site);
    const categories = "One\t12\t2\t1\n";
    var site_digest: [32]u8 = undefined;
    var category_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(site, &site_digest, .{});
    std.crypto.hash.sha2.Sha256.hash(categories, &category_digest, .{});
    const site_hex = std.fmt.bytesToHex(site_digest, .lower);
    const category_hex = std.fmt.bytesToHex(category_digest, .lower);
    const Row = struct { raw: []const u8, formatted: []const u8 };
    const formatted = try std.json.Stringify.valueAlloc(a, .{
        .schema = "wikidict.category-statistics-format.v1",
        .wiki = "enwiktionary",
        .date = catalog.dump_date,
        .content_language = "en",
        .namespace_registry_sha256 = @as([]const u8, &namespace_hex),
        .site_info_sha256 = @as([]const u8, &site_hex),
        .category_stats_sha256 = @as([]const u8, &category_hex),
        .values = [_]Row{
            .{ .raw = "0", .formatted = "0" },
            .{ .raw = "1", .formatted = "1" },
            .{ .raw = "2", .formatted = "2" },
            .{ .raw = "9", .formatted = "9" },
            .{ .raw = "12", .formatted = "12" },
        },
    }, .{});
    defer a.free(formatted);
    try tmp.dir.writeFile(io, .{ .sub_path = "category-statistics-format.json", .data = formatted });
    try std.testing.expectError(error.CategoryStatisticsFormatInputsMissing, Provider.init(io, a, root, catalog, "unused-dump.xml"));
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = site });
    try tmp.dir.writeFile(io, .{ .sub_path = "category-stats.tsv", .data = categories });
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        const api = provider.api();
        const callback = api.category_statistics_formatted.?;
        try std.testing.expectEqualStrings("9", (try callback(api.ctx, 9)).?);
        try std.testing.expectEqualStrings("0", (try callback(api.ctx, 0)).?);
        try std.testing.expectError(error.CategoryStatisticsFormatValueMissing, callback(api.ctx, 7));
    }
    const packed_stats = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xf3\xcf\x4b\xe5\x34\x34\xe2\x04\x00\x01\x60\x0e\x80\x07\x00\x00\x00" ++ "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x33\xe2\x34\xe4\x02\x00\x15\x3a\x3f\x52\x04\x00\x00\x00";
    try tmp.dir.writeFile(io, .{ .sub_path = "category-stats.tsv", .data = packed_stats });
    {
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expectEqual(@as(u32, 12), provider.category_stats.get("One").?.all);
        try std.testing.expectEqualStrings("9", provider.category_statistics_format.?.get(9).?);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "category-stats.tsv", .data = packed_stats ++ "bad" });
    try std.testing.expectError(error.InvalidFigureGzip, Provider.init(io, a, root, catalog, "unused-dump.xml"));
    try tmp.dir.writeFile(io, .{ .sub_path = "category-stats.tsv", .data = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xf3\xcf\x4b\xe5\x34\x30\x34\xe2\x34\xe2\x34\xe4\x02\x00\xfa\xf6\xed\x1c\x0c\x00\x00\x00" });
    try std.testing.expectError(error.InvalidCategoryStatisticsFormatSnapshot, Provider.init(io, a, root, catalog, "unused-dump.xml"));
    try tmp.dir.writeFile(io, .{ .sub_path = "category-stats.tsv", .data = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xf3\xcf\x4b\xe5\x34\x34\xe6\x34\xe2\x34\xe4\x02\x00\x5b\xeb\x33\x1a\x0b\x00\x00\x00" });
    try std.testing.expectError(error.CategoryStatisticsFormatIdentityMismatch, Provider.init(io, a, root, catalog, "unused-dump.xml"));
    // Same wiki/site identity but changed loaded counts must reject the old map.
    try tmp.dir.writeFile(io, .{ .sub_path = "category-stats.tsv", .data = "One\t13\t2\t1\n" });
    try std.testing.expectError(error.CategoryStatisticsFormatIdentityMismatch, Provider.init(io, a, root, catalog, "unused-dump.xml"));
}

test "provider accepts legacy and language aware interwiki metadata without changing Lua rows" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const snapshots = [_][]const u8{
        "en\t1\t0\t0\t1\thttps://en.wiktionary.org/wiki/$1\n",
        "# interwiki-magic\t1\nen\t1\t0\t0\t1\thttps://en.wiktionary.org/wiki/$1\t1\n",
        "# interwiki-magic\t0\nen\t1\t0\t0\t1\thttps://en.wiktionary.org/wiki/$1\t0\n",
        "en\t1\t0\t0\t1\thttps://en.wiktionary.org/wiki/$1\t1\n",
    };
    for (snapshots) |bytes| {
        try tmp.dir.writeFile(io, .{ .sub_path = "interwiki-map.tsv", .data = bytes });
        var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml");
        defer provider.deinit();
        const get = provider.api().interwiki_map orelse return error.TestExpectedEqual;
        const rows = try get(&provider);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("en", rows[0].prefix);
        try std.testing.expectEqualStrings("https://en.wiktionary.org/wiki/$1", rows[0].url);
        try std.testing.expect(rows[0].is_local);
        try std.testing.expect(!rows[0].is_current_wiki);
        try std.testing.expect(!rows[0].is_protocol_relative);
        try std.testing.expect(rows[0].is_transcludable);
    }
}

test "provider rejects malformed optional interlanguage columns" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    for ([_][]const u8{ "", "yes", "2", "1\textra" }) |suffix| {
        const bytes = try std.fmt.allocPrint(a, "en\t1\t0\t0\t0\thttps://en.wiktionary.org/wiki/$1\t{s}\n", .{suffix});
        defer a.free(bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "interwiki-map.tsv", .data = bytes });
        try std.testing.expectError(error.InvalidInterwikiSnapshot, Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), "unused-dump.xml"));
    }
}


test "current page exact row keeps namespace zero body and rejects cross-namespace winner" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "oldnew" });
    const index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(index_path);
    const header = "# stored-page-row-control\n";
    const first = "0\t3\tEvent:Stored page\t\t8451\t32521\t2026-01-01T00:00:00Z\tFirst\twikitext\t0\t1\t0\n";
    const second = "3\t3\tEvent:Stored page\t\t8452\t32522\t2026-01-02T00:00:00Z\tSecond\twikitext\t1728\t1\t0\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = header ++ first ++ second });
    const title_index_path = try std.fs.path.join(a, &.{ root, wikimedia_dump.page_title_index_filename });
    defer a.free(title_index_path);
    try wikimedia_dump.buildPageTitleIndex(io, a, index_path, title_index_path);
    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), dump_path);
    defer provider.deinit();
    try std.testing.expect(provider.corpus_title_index != null);
    const identity: protocol.PageIdentity = .{ .index_offset = header.len, .page_id = 8451, .revision_id = 32521, .namespace = 0 };
    const title = "Event:Stored page";
    const page = try provider.resolveCurrentPage(identity, title, 0);
    try std.testing.expectEqual(@as(u32, 0), page.ns);
    try std.testing.expectEqual(@as(u64, 8451), page.page_id);
    try std.testing.expectError(error.NamespaceTitleCollision, provider.isCanonicalCurrentPage(identity, page));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const current = try provider.currentPageContext(arena.allocator(), page);
    try std.testing.expectEqualStrings("old", try current.read_source.?(current.source_ctx, arena.allocator()));
    try std.testing.expectEqual(@as(u64, 32521), current.metadata.revision_id);
    const arbitrary = (try provider.findPage(title)).?;
    try std.testing.expectEqual(@as(u32, 1728), arbitrary.ns);
    try std.testing.expectEqual(@as(u64, 8452), arbitrary.page_id);
    var collision_row = page;
    collision_row.redirect = "Target";
    try std.testing.expectError(error.PageRedirectSnapshotMissing, provider.currentPageContext(arena.allocator(), collision_row));
    var wrong = identity; wrong.namespace = 1728;
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(wrong, title, 0));
    wrong = identity; wrong.page_id += 1;
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(wrong, title, 0));
    wrong = identity; wrong.revision_id += 1;
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(wrong, title, 0));
    wrong = identity; wrong.index_offset = 0;
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(wrong, title, 0));
    wrong = identity; wrong.index_offset = header.len + 1;
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(wrong, title, 0));
    wrong = identity; wrong.index_offset = header.len + first.len + second.len;
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(wrong, title, 0));
    try std.testing.expectError(error.InvalidPageIndex, provider.resolveCurrentPage(identity, "Other", 0));
    const later: protocol.PageIdentity = .{ .index_offset = header.len + first.len, .page_id = 8452, .revision_id = 32522, .namespace = 1728 };
    const later_page = try provider.resolveCurrentPage(later, title, 1);
    try std.testing.expect(try provider.isCanonicalCurrentPage(later, later_page));
}


test "explicit prefixed lookup cannot borrow the stored main namespace row" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump_path = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "body" });
    const index_path = try std.fs.path.join(a, &.{ root, "page-index.tsv" });
    defer a.free(index_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = "0\t4\tEvent:Stored page\t\t8451\t32521\t2026-01-01T00:00:00Z\tEditor\twikitext\t0\t1\t0\n" });
    var provider = try Provider.init(io, a, root, try lua_program.namespace_registry.englishTestRegistry(), dump_path);
    defer provider.deinit();
    const identity: protocol.PageIdentity = .{ .index_offset = 0, .page_id = 8451, .revision_id = 32521, .namespace = 0 };
    const page = try provider.resolveCurrentPage(identity, "Event:Stored page", 0);
    try std.testing.expect(try provider.isCanonicalCurrentPage(identity, page));
    try std.testing.expectError(error.NamespaceTitleCollision, provider.findPage("Event:Stored page"));
    try std.testing.expectError(error.NamespaceTitleCollision, Provider.pageMetadata(&provider, "Event:Stored page"));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const current = try provider.currentPageContext(arena.allocator(), page);
    try std.testing.expectEqualStrings("body", try current.read_source.?(current.source_ctx, arena.allocator()));
}


test "current page redirect identity retains SQL namespace interwiki and fragment" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const pa = arena.allocator();
    const root = try std.fmt.allocPrint(pa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const dump_path = try std.fs.path.join(pa, &.{ root, "dump.xml" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dump_path, .data = "unused" });
    const index_path = try std.fs.path.join(pa, &.{ root, "page-index.tsv" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = "0\t0\tLocalCollision\tEvent:Stored page\t1\t11\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t0\n0\t0\tLocalInterwiki\tw:Local\t2\t12\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t0\n0\t0\tExternal\tw:Remote\t3\t13\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t0\n0\t0\tNonmain\tTemplate:Target\t4\t14\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t0\n0\t0\tMissing\tAbsent\t5\t15\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t0\n0\t0\tOrdinary\t\t6\t16\t2026-10-01T00:00:00Z\tUser\twikitext\t0\t1\t0\n" });
    const namespaces = try lua_program.namespace_registry.englishTestRegistry();
    const snapshot_path = try std.fs.path.join(pa, &.{ root, "page-redirects.tsv" });
    const snapshot = try std.fmt.allocPrint(pa, "# wikidict-page-redirects-v1\n# wiki\t{s}\n# dump-date\t{s}\n# sql-sha256\t0000000000000000000000000000000000000000000000000000000000000000\n" ++ "1\t0\t4576656e743a53746f7265645f70616765\t\t415f26616d703b2342\n2\t0\t773a4c6f63616c\t\t\n3\t0\t52656d6f7465\t77\t72656d6f74655f667261676d656e74\n4\t10\t546172676574\t\t7461696c\n# end\t4\n", .{ namespaces.wiki, namespaces.dump_date });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snapshot_path, .data = snapshot });
    var provider = try Provider.init(io, a, root, namespaces, dump_path);
    defer provider.deinit();
    const cases = .{
        .{ "LocalCollision", @as(i32, 0), "Event:Stored page", "", "A_&amp;#B" },
        .{ "LocalInterwiki", @as(i32, 0), "w:Local", "", "" },
        .{ "External", @as(i32, 0), "w:Remote", "w", "remote_fragment" },
        .{ "Nonmain", @as(i32, 10), "Template:Target", "", "tail" },
    };
    inline for (cases) |case| {
        const page = (try provider.findPage(case[0])).?;
        const current = try provider.currentPageContext(pa, page);
        const target = current.redirect.?;
        try std.testing.expectEqual(case[1], target.namespace);
        try std.testing.expectEqualStrings(case[2], target.title);
        try std.testing.expectEqualStrings(case[3], target.interwiki);
        try std.testing.expectEqualStrings(case[4], target.fragment);
        const expected = if (case[4].len == 0) case[2] else try std.fmt.allocPrint(pa, "{s}#{s}", .{ case[2], case[4] });
        try std.testing.expectEqualStrings(expected, (try Provider.redirectTarget(&provider, pa, case[0])).?);
    }
    const missing = (try provider.findPage("Missing")).?;
    try std.testing.expectError(error.PageRedirectSnapshotMissing, provider.currentPageContext(pa, missing));
    const ordinary = (try provider.findPage("Ordinary")).?;
    try std.testing.expect((try provider.currentPageContext(pa, ordinary)).redirect == null);
    var mismatch = (try provider.findPage("LocalCollision")).?;
    mismatch.redirect = "Different";
    try std.testing.expectError(error.PageRedirectTargetMismatch, provider.currentPageContext(pa, mismatch));
}

const ParserFunctionProviderTest = struct {
    const index = "0\t3\tPage\t\t42\t420\t2026-10-01T00:00:00Z\tAuthor\twikitext\t0\t1\t0\n";
    const metadata = "# wikidict-file-metadata-v2\nFile:Alias.svg\t1\t640\t480\tDRAWING\tFile:Actual.svg\nFile:Absent.svg\t0\t0\t0\t-\t-\n";
    fn facts(a: A, site: []const u8, catalog: *const lua_program.namespace_registry.Registry, revision: u64, canonical: []const u8) ![]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(site, &digest, .{});
        const site_hex = std.fmt.bytesToHex(digest, .lower);
        const ns_hex = std.fmt.bytesToHex(catalog.source_sha256, .lower);
        return std.json.Stringify.valueAlloc(a, .{
            .schema = "wikidict.parser-function-facts.v1", .wiki = catalog.wiki,
            .date = catalog.dump_date, .content_language = catalog.content_language,
            .namespace_sha256 = ns_hex[0..], .site_info_sha256 = site_hex[0..],
            .files = [_]parser_function_facts.File{
                .{ .title = "File:Alias.svg", .size_argument = "", .canonical_title = canonical, .exists = true, .url = "//media.example/Actual.svg?source=observed", .sha1 = "0123456789012345678901234567890123456789" },
                .{ .title = "File:Absent.svg", .size_argument = "", .canonical_title = "", .exists = false, .url = "", .sha1 = "" },
            },
            .pages = [_]parser_function_facts.Page{.{ .title = "Page", .namespace = 0, .page_id = 42, .revision_id = revision, .size = 1234 }},
            .formats = [_]parser_function_facts.Format{.{ .raw = 1234, .formatted = "1\u{202f}234" }},
        }, .{});
    }
};

test "normal parser function provider binds file identity and exact indexed revision without inventing missing facts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const dump = try std.fs.path.join(a, &.{ root, "dump.xml" }); defer a.free(dump);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    try tmp.dir.writeFile(io, .{ .sub_path = "dump.xml", .data = "abc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = ParserFunctionProviderTest.index });
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = ParserFunctionProviderTest.metadata });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        try std.testing.expect(provider.api().file_path == null);
        try std.testing.expectError(error.PageSizeSnapshotMissing, Provider.pageSize(&provider, "Page"));
        try std.testing.expectEqual(@as(u64, 0), try Provider.pageSize(&provider, "Absent"));
    }
    const site = "{\"query\":{\"general\":{\"wikiid\":\"enwiktionary\",\"lang\":\"en\",\"server\":\"//en.wiktionary.org\"}}}";
    const facts = try ParserFunctionProviderTest.facts(a, site, catalog, 420, "File:Actual.svg"); defer a.free(facts);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = facts });
    try std.testing.expectError(error.ParserFunctionFactsInputsMissing, Provider.init(io, a, root, catalog, dump));
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = site });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        const api = provider.api();
        try std.testing.expectEqualStrings("//media.example/Actual.svg?source=observed", try api.file_path.?(api.ctx, "File:Alias.svg", ""));
        try std.testing.expectEqualStrings("", try api.file_path.?(api.ctx, "File:Absent.svg", ""));
        try std.testing.expectError(error.FilePathSnapshotMissing, api.file_path.?(api.ctx, "File:Unknown.svg", ""));
        try std.testing.expectError(error.FilePathSnapshotMissing, api.file_path.?(api.ctx, "File:Alias.svg", "100"));
        // The observed revision size is 1234 despite the retained source's three
        // bytes; the implementation must not substitute source byte length.
        try std.testing.expectEqual(@as(u64, 1234), try api.page_size.?(api.ctx, "Page"));
        try std.testing.expectEqualStrings("1\u{202f}234", try api.page_size_formatted.?(api.ctx, a, 1234, .{}));
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, a, 0, .{}));
    }
    const stale = try ParserFunctionProviderTest.facts(a, site, catalog, 419, "File:Other.svg"); defer a.free(stale);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = stale });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        try std.testing.expectError(error.PageSizeIdentityMismatch, Provider.pageSize(&provider, "Page"));
        try std.testing.expectError(error.FilePathIdentityMismatch, Provider.filePath(&provider, "File:Alias.svg", ""));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = facts });
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = "# wikidict-file-metadata-v2\nFile:Alias.svg\t0\t0\t0\t-\t-\n" });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        try std.testing.expectError(error.FilePathIdentityMismatch, Provider.filePath(&provider, "File:Alias.svg", ""));
        try std.testing.expectError(error.FileMetadataSnapshotMissing, Provider.filePath(&provider, "File:Absent.svg", ""));
    }
    try tmp.dir.deleteFile(io, "page-index.tsv");
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        try std.testing.expectError(error.MissingPageIndex, Provider.pageSize(&provider, "Absent"));
    }
}

test "retained HU filepath values and revision size load through the ordinary sparse provider" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const dump = try std.fs.path.join(a, &.{ root, "dump.xml" }); defer a.free(dump);
    var catalog = try lua_program.namespace_registry.Registry.init(a, @embedFile("testdata/parser-functions/hu-namespace.tsv"));
    defer catalog.deinit();
    const raw = @embedFile("testdata/parser-functions/hu-viz.wikitext");
    const facts = @embedFile("testdata/parser-functions/hu-facts.json");
    // This fixture relocates the exact retained decoded source to a finite plain
    // index. It does not claim original multistream offsets or full expansion.
    try tmp.dir.writeFile(io, .{ .sub_path = "dump.xml", .data = raw });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = @embedFile("testdata/parser-functions/hu-relocated-index.tsv") });
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = @embedFile("testdata/parser-functions/hu-site.json") });
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = @embedFile("testdata/parser-functions/hu-file-metadata.tsv") });
    try tmp.dir.writeFile(io, .{ .sub_path = "magic-words.tsv", .data = @embedFile("testdata/parser-functions/hu-magic.tsv") });
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = facts });
    var values = try std.json.parseFromSlice(std.json.Value, a, @embedFile("testdata/parser-functions/hu-filepath-values.json"), .{});
    defer values.deinit();
    const output = values.value.object.get("expandtemplates").?.object.get("wikitext").?.string;
    var lines = std.mem.splitScalar(u8, output, '\n');
    try std.testing.expectEqualStrings("WIKIDICT_FILEPATH_V1_BEGIN", lines.next().?);
    {
        var provider = try Provider.init(io, a, root, &catalog, dump); defer provider.deinit();
        const api = provider.api();
        try std.testing.expectEqualStrings("filepath", (try api.resolve_parser_function.?(api.ctx, "elérésiút")).?);
        try std.testing.expectEqualStrings("pagesize", (try api.resolve_parser_function.?(api.ctx, "LAPMÉRET")).?);
        try std.testing.expect((try api.resolve_parser_function.?(api.ctx, "lapméret")) == null);
        const names = [_][]const u8{ "Fájl:H2O 2D labelled.svg", "Fájl:Water drop 001.jpg", "Fájl:Water-3D-balls-A.png", "Fájl:Water molecule 3D.svg" };
        for (names, 0..) |name, i| {
            const line = lines.next().?;
            try std.testing.expect(line.len > 2 and line[0] == '0' + @as(u8, @intCast(i)) and line[1] == '\t');
            const expected = line[2..];
            try std.testing.expect(std.mem.startsWith(u8, expected, "//upload.wikimedia.org/"));
            try std.testing.expect(std.mem.indexOf(u8, expected, "utm_campaign=api") != null);
            try std.testing.expectEqualStrings(expected, try api.file_path.?(api.ctx, name, ""));
            try std.testing.expectError(error.FilePathSnapshotMissing, api.file_path.?(api.ctx, name, "150"));
        }
        try std.testing.expectEqualStrings("WIKIDICT_FILEPATH_V1_END", lines.next().?);
        try std.testing.expect(lines.next() == null);
        try std.testing.expectEqual(@as(u64, 23220), try api.page_size.?(api.ctx, "víz"));
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, a, 23220, .{}));
        var page_arena = std.heap.ArenaAllocator.init(a); defer page_arena.deinit();
        try std.testing.expectEqualStrings(raw, (try provider.lookup(page_arena.allocator(), "víz", true)).?);
        const page = (try provider.findPage("víz")).?;
        try std.testing.expectEqual(@as(u64, 609), page.page_id);
        try std.testing.expectEqual(@as(u64, 3518053), page.revision_id);
        try std.testing.expectEqual(@as(@TypeOf(page.ns), 0), page.ns);
    }
    // Same title and size cannot authorize a different revision.
    var changed = try std.json.parseFromSlice(std.json.Value, a, facts, .{}); defer changed.deinit();
    const row = &changed.value.object.getPtr("pages").?.array.items[0];
    try row.object.put(changed.arena.allocator(), "revision_id", .{ .integer = 3518052 });
    const stale = try std.json.Stringify.valueAlloc(a, changed.value, .{}); defer a.free(stale);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = stale });
    var provider = try Provider.init(io, a, root, &catalog, dump); defer provider.deinit();
    try std.testing.expectError(error.PageSizeIdentityMismatch, Provider.pageSize(&provider, "víz"));
}


test "normal PAGESIZE index authority preserves exact page identity redirects and explicit observation conflicts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const dump = try std.fs.path.join(a, &.{ root, "dump.xml" }); defer a.free(dump);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    const proof = "\t" ++ wikimedia_dump.revision_size_proof;
    const index = "0\t3\tPage\t\t42\t420\t2026-10-01T00:00:00Z\tAuthor\twikitext\t0\t1\t0" ++ proof ++ "\t3\n" ++
        "3\t17\tAlias\tPage\t43\t430\t2026-10-01T00:00:00Z\tAuthor\twikitext\t0\t1\t0" ++ proof ++ "\t17\n" ++
        "20\t0\tEmpty\t\t44\t440\t2026-10-01T00:00:00Z\tAuthor\twikitext\t0\t1\t0" ++ proof ++ "\t0\n" ++
        "20\t7\tUnknown\t\t45\t450\t2026-10-01T00:00:00Z\tAuthor\twikitext\t0\t1\t0\n" ++
        "27\t27\tTemplate:Page\t\t46\t460\t2026-10-01T00:00:00Z\tAuthor\twikitext\t10\t1\t1" ++ proof ++ "\t23\n" ++
        "54\t7\tLegacy\t\t47\t470\t2026-10-01T00:00:00Z\tAuthor\twikitext\t0\t1\t1" ++ proof ++ "\t4\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "dump.xml", .data = "abc#REDIRECT[[Page]]unknowntemplate &amp; page contenté&amp;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = index });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        const api = provider.api();
        try std.testing.expectEqual(@as(u64, 3), try api.page_size.?(api.ctx, "Page"));
        try std.testing.expectEqual(@as(u64, 17), try api.page_size.?(api.ctx, "Alias"));
        try std.testing.expectEqual(@as(u64, 23), try api.page_size.?(api.ctx, "Template:Page"));
        try std.testing.expectError(error.PageSizeAuthorityConflict, api.page_size.?(api.ctx, "Legacy"));
        try std.testing.expectEqual(@as(u64, 0), try api.page_size.?(api.ctx, "Empty"));
        try std.testing.expectEqual(@as(u64, 0), try api.page_size.?(api.ctx, "Absent"));
        try std.testing.expectError(error.PageSizeSnapshotMissing, api.page_size.?(api.ctx, "Unknown"));
        try std.testing.expect(api.page_size_formatted == null);
    }
    const site = "{\"query\":{\"general\":{\"wikiid\":\"enwiktionary\",\"lang\":\"en\",\"server\":\"//en.wiktionary.org\"}}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = site });
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = ParserFunctionProviderTest.metadata });
    const facts = try ParserFunctionProviderTest.facts(a, site, catalog, 420, "File:Actual.svg"); defer a.free(facts);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = facts });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        try std.testing.expectError(error.PageSizeAuthorityConflict, Provider.pageSize(&provider, "Page"));
        try std.testing.expectEqual(@as(u64, 17), try Provider.pageSize(&provider, "Alias"));
        try std.testing.expectEqualStrings("1\u{202f}234", try Provider.pageSizeFormatted(&provider, a, 1234, .{}));
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, Provider.pageSizeFormatted(&provider, a, 17, .{}));
    }
    const stale = try ParserFunctionProviderTest.facts(a, site, catalog, 419, "File:Actual.svg"); defer a.free(stale);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = stale });
    {
        var provider = try Provider.init(io, a, root, catalog, dump); defer provider.deinit();
        try std.testing.expectError(error.PageSizeIdentityMismatch, Provider.pageSize(&provider, "Page"));
    }
}


test "normal HU WMF5 formatter binds authenticated facts to the exact root host epoch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const fixture = page_language.HuWmf5Testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const dump = try std.fs.path.join(a, &.{ root, "dump.xml" });
    defer a.free(dump);
    var catalog = try lua_program.namespace_registry.Registry.init(a, @embedFile("testdata/parser-functions/hu-namespace.tsv"));
    defer catalog.deinit();
    const viz_raw = @embedFile("testdata/parser-functions/hu-viz.wikitext");
    const fact_bytes = @embedFile("testdata/parser-functions/hu-facts-wmf5.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "dump.xml", .data = viz_raw });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = @embedFile("testdata/parser-functions/hu-relocated-index.tsv") });
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = @embedFile("testdata/parser-functions/hu-site.json") });
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = @embedFile("testdata/parser-functions/hu-file-metadata.tsv") });
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = fact_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.json", .data = fixture.packet });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.raw.json", .data = fixture.response });
    var page_arena = std.heap.ArenaAllocator.init(a);
    defer page_arena.deinit();
    const page_a = page_arena.allocator();
    const host: lua_program.WikitextProvider.PageSizeFormatContext = .{
        .title = "Európa", .source = fixture.raw, .normal_no_target = true, .interface_message = false,
        .current = .{ .namespace = 0, .metadata = .{ .page_id = 1153, .revision_id = 3369675,
            .revision_timestamp = "", .revision_user = "", .content_model = "wikitext" } },
    };
    const viz: lua_program.WikitextProvider.PageSizeFormatContext = .{
        .title = "víz", .source = viz_raw, .normal_no_target = true, .interface_message = false,
        .current = .{ .namespace = 0, .metadata = .{ .page_id = 609, .revision_id = 3518053,
            .revision_timestamp = "", .revision_user = "", .content_model = "wikitext" } },
    };
    {
        var provider = try Provider.init(io, a, root, &catalog, dump);
        defer provider.deinit();
        const api = provider.api();
        const size = try api.page_size.?(api.ctx, viz.title);
        try std.testing.expectEqual(@as(u64, 23220), size);
        try std.testing.expectEqualStrings(parser_function_facts.hu_wmf5_integer_format_core,
            provider.parser_function_facts_snapshot.?.number_format_core.?);
        try std.testing.expectEqualStrings("23\u{a0}220", try api.page_size_formatted.?(api.ctx, page_a, size, host));
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, page_a, size, viz));
        for (0..8) |mutation| {
            var changed = host;
            switch (mutation) {
                0 => changed.source = fixture.raw[1..],
                1 => changed.current.?.metadata.revision_id += 1,
                2 => changed.current.?.metadata.page_id += 1,
                3 => changed.current.?.namespace = 10,
                4 => changed.title = "Other",
                5 => changed.interface_message = true,
                6 => changed.target_language_override = "hu",
                7 => changed.variant_override = "hu",
                else => unreachable,
            }
            try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, page_a, size, changed));
        }
    }
    // Keep the authentic WMF5 host bytes while crossing only the fact profile.
    var legacy = try std.json.parseFromSlice(std.json.Value, a, fact_bytes, .{});
    defer legacy.deinit();
    try legacy.value.object.put(legacy.arena.allocator(), "number_format_profile", .{ .string = parser_function_facts.integer_format_profile });
    const legacy_bytes = try std.json.Stringify.valueAlloc(a, legacy.value, .{});
    defer a.free(legacy_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = legacy_bytes });
    {
        var provider = try Provider.init(io, a, root, &catalog, dump);
        defer provider.deinit();
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, Provider.pageSizeFormatted(&provider, page_a, 23220, host));
    }
    // The existing synthetic 714 host is a crossed-epoch negative only.
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = fact_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.json", .data = @embedFile("testdata/parser-functions/hu-language.synthetic.json") });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.raw.json", .data = @embedFile("testdata/parser-functions/hu-language-response.synthetic.json") });
    var provider = try Provider.init(io, a, root, &catalog, dump);
    defer provider.deinit();
    try std.testing.expectError(error.PageSizeFormatSnapshotMissing, Provider.pageSizeFormatted(&provider, page_a, 23220, viz));
}

test "normal HU PAGESIZE formatter requires exact effective root host context" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const dump = try std.fs.path.join(a, &.{ root, "dump.xml" }); defer a.free(dump);
    var catalog = try lua_program.namespace_registry.Registry.init(a, @embedFile("testdata/parser-functions/hu-namespace.tsv"));
    defer catalog.deinit();
    const raw = @embedFile("testdata/parser-functions/hu-viz.wikitext");
    const original_facts = @embedFile("testdata/parser-functions/hu-facts.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "dump.xml", .data = raw });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-index.tsv", .data = @embedFile("testdata/parser-functions/hu-relocated-index.tsv") });
    try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = @embedFile("testdata/parser-functions/hu-site.json") });
    try tmp.dir.writeFile(io, .{ .sub_path = "file-metadata.tsv", .data = @embedFile("testdata/parser-functions/hu-file-metadata.tsv") });
    var parsed = try std.json.parseFromSlice(std.json.Value, a, original_facts, .{});
    defer parsed.deinit();
    try parsed.value.object.put(parsed.arena.allocator(), "number_format_profile", .{ .string = parser_function_facts.integer_format_profile });
    try parsed.value.object.put(parsed.arena.allocator(), "number_format_witness_title", .{ .string = "Independent message witness title" });
    const selected = try std.json.Stringify.valueAlloc(a, parsed.value, .{}); defer a.free(selected);
    try tmp.dir.writeFile(io, .{ .sub_path = "parser-function-facts.json", .data = selected });
    var page_arena = std.heap.ArenaAllocator.init(a); defer page_arena.deinit();
    const page_a = page_arena.allocator();
    const host: lua_program.WikitextProvider.PageSizeFormatContext = .{
        .title = "víz", .source = raw, .normal_no_target = true, .interface_message = false,
        .current = .{ .namespace = 0, .metadata = .{ .page_id = 609, .revision_id = 3518053,
            .revision_timestamp = "", .revision_user = "", .content_model = "wikitext" } },
    };
    {
        // Edition language and a formatting profile do not establish host language.
        var provider = try Provider.init(io, a, root, &catalog, dump); defer provider.deinit();
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, Provider.pageSizeFormatted(&provider, page_a, 23220, host));
    }
    // Synthetic metadata tests only. No actual HU effective-language acquisition
    // or deployment claim is made by these separately named fixture files.
    const packet_bytes = @embedFile("testdata/parser-functions/hu-language.synthetic.json");
    const response_bytes = @embedFile("testdata/parser-functions/hu-language-response.synthetic.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.json", .data = packet_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.raw.json", .data = response_bytes });
    {
        var provider = try Provider.init(io, a, root, &catalog, dump); defer provider.deinit();
        const api = provider.api();
        const count = try api.page_size.?(api.ctx, "víz");
        try std.testing.expectEqual(@as(u64, 23220), count);
        try std.testing.expectEqualStrings("23\u{a0}220", try api.page_size_formatted.?(api.ctx, page_a, count, host));
        // The operand can be absent while the root host remains known.
        const missing = try api.page_size.?(api.ctx, "No such indexed title");
        try std.testing.expectEqual(@as(u64, 0), missing);
        try std.testing.expectEqualStrings("0", try api.page_size_formatted.?(api.ctx, page_a, missing, host));
        try std.testing.expect(provider.parser_function_facts_snapshot.?.format(23220) == null);
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, page_a, parser_function_facts.max_exact_formatted_integer + 1, host));
        for (0..10) |mutation| {
            var changed = host;
            switch (mutation) {
                0 => changed.title = "Different host",
                1 => changed.source = "changed raw source",
                2 => changed.current.?.metadata.page_id += 1,
                3 => changed.current.?.metadata.revision_id += 1,
                4 => changed.current.?.namespace = 10,
                5 => changed.current = null,
                6 => changed.normal_no_target = false,
                7 => changed.interface_message = true,
                8 => changed.target_language_override = "hu",
                9 => changed.variant_override = "hu",
                else => unreachable,
            }
            try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, page_a, count, changed));
        }
        const old_core = provider.page_language_registry.?.core_revision;
        provider.page_language_registry.?.core_revision = page_language.accepted_core;
        try std.testing.expectError(error.PageSizeFormatSnapshotMissing, api.page_size_formatted.?(api.ctx, page_a, count, host));
        provider.page_language_registry.?.core_revision = old_core;
    }
    // A valid, exact same-wiki observation may give this host a foreign language.
    // It must be refused by the HU profile instead of using content_language.
    var response = try std.json.parseFromSlice(std.json.Value, a, response_bytes, .{}); defer response.deinit();
    const page = &response.value.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
    try page.object.put(response.arena.allocator(), "pagelanguage", .{ .string = "fr" });
    try page.object.put(response.arena.allocator(), "pagelanguagehtmlcode", .{ .string = "fr" });
    const foreign_response = try std.json.Stringify.valueAlloc(a, response.value, .{}); defer a.free(foreign_response);
    var packet = try std.json.parseFromSlice(std.json.Value, a, packet_bytes, .{}); defer packet.deinit();
    const range = &packet.value.object.getPtr("responses").?.array.items[0];
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(foreign_response, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try range.object.put(packet.arena.allocator(), "sha256", .{ .string = &hex });
    try range.object.put(packet.arena.allocator(), "bytes", .{ .integer = @intCast(foreign_response.len) });
    const foreign_packet = try std.json.Stringify.valueAlloc(a, packet.value, .{}); defer a.free(foreign_packet);
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.json", .data = foreign_packet });
    try tmp.dir.writeFile(io, .{ .sub_path = "page-language.raw.json", .data = foreign_response });
    var foreign_provider = try Provider.init(io, a, root, &catalog, dump); defer foreign_provider.deinit();
    try std.testing.expectError(error.PageSizeFormatSnapshotMissing, Provider.pageSizeFormatted(&foreign_provider, page_a, 23220, host));
}

test "data only provider accepts owned direct source capsules without compiler imports or metadata language authority" {
    const a = std.testing.allocator;
    const fixture = page_language.SourceTesting;
    try std.testing.expect(fixture.data_only_encoder);
    try std.testing.expect(!@hasDecl(page_language.Registry, "lookupSourceParent"));
    var ns = try lua_program.namespace_registry.Registry.init(a, fixture.namespace_bytes); defer ns.deinit();
    const packet = try a.dupe(u8, fixture.packet);
    var registry = page_language.Registry.init(a, packet, "", null, &ns) catch |err| { a.free(packet); return err; };
    defer registry.deinit(); a.free(packet);
    try std.testing.expect(registry.core_revision == null and registry.entries.len == 0);
    inline for (fixture.pages) |page| {
        try std.testing.expect(registry.lookup(page[0], page[1], 0, page[2], page[3], fixture.normal) == null);
        const capsule = registry.lookupSourceCapsule(page[0], page[1], 0, page[2], page[3], page[4], fixture.normal) orelse return error.TestUnexpectedResult;
        try std.testing.expect(capsule.response.len > 0 and std.mem.startsWith(u8, capsule.response, capsule.prefix));
        try std.testing.expect(!@hasField(@TypeOf(capsule.styles), "reading_target"));
        try std.testing.expectEqual(@as(?bool, true), capsule.body_skin_responsive);
    }
}

test "normal bundle provider forwards captured global language conversion without guessing edition" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const catalog = try lua_program.namespace_registry.englishTestRegistry();
    for ([_][]const u8{ "true", "false" }) |enabled| {
        const raw = try std.fmt.allocPrint(a, "{{\"query\":{{\"general\":{{\"wikiid\":\"enwiktionary\",\"lang\":\"en\",\"server\":\"https://captured.example\",\"langconversion\":{s}}}}}}}", .{enabled});
        defer a.free(raw);
        try tmp.dir.writeFile(io, .{ .sub_path = "namespace-siteinfo.raw.json", .data = raw });
        var provider = try Provider.init(io, a, root, catalog, "unused-dump.xml");
        defer provider.deinit();
        try std.testing.expectEqual(std.mem.eql(u8, enabled, "true"), provider.api().language_conversion_enabled.?);
    }
}
