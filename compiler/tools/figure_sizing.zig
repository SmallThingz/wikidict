const std = @import("std");
const diagnostics = @import("build_diagnostics");
const namespaces = @import("namespace_registry");
const encoder = @import("encoder");
const dump_source = @import("wikimedia_dump");
const types = encoder.presentation_types;
const A = std.mem.Allocator;
const Value = std.json.Value;
const max_metadata: usize = 64 * 1024 * 1024;
const max_response: usize = 2 * 1024 * 1024;
const max_records = 250_000;
const accepted_core = "0470f6c99a6456a366635bf25a517a1f951de6f5";
const compatible_core = "ead780177c5a02aa63ac6fd3a50977df9719fe63";
const current_core = "f45897451256aa3799aecc5d7ee320ade22beaec";
// Only the retained twenty handler/API/config leaves and each response's
// complete media registration are covered; no HTML/parser-hook equivalence.
const response_core = "889108d826914948ce34af4d0457bf048cfb0398";
// The same twenty core leaves and four TimedMediaHandler registration/config
// leaves are byte-identical. These IDs still belong to each actual response.
const registration_core = "dd1679d74e5fac619fbef9ae4cebee31247ba10d";
const registration_tmh = "888c3a33fb1994019e58771710099b68085a26de";
const latest_registration_core = "a0cd6ba0a83210a34f625417abfc1f29f0dd658f";
fn registrationEpoch(core: []const u8) bool { return equal(core, registration_core) or equal(core, latest_registration_core); }
// Only the V4 image model is covered at this epoch. WebP encoding and disabled
// video presets differ; profile hashes still identify the reference model.
const wmf4_core = "d45799ff7a503ab18523e720d5e3686761c84c87";
// The twenty retained 93f1cd leaves and four media IDs match bb3b67 exactly.
// The twenty a2f179 media leaves match 93f1cd exactly; response identities
// and all registration/replay-contract checks remain independently required.
// The reviewed 992ad source changes only metadata-map storage, description
// short URLs and unrelated config; V4 geometry stays the same. The response
// must still prove each exact approved extension registration independently.
const d191_core = "d1919ec5e4ebd7b0dea1ff6ea1cb4347a9349ca2";
const wmf5_imageinfo_core = "87f311882d8c84ec21e288d0bde8aa289df8dc56";
const wmf5_rollout_core = "57f2a6bfacc3c5cecc269214a8d726b0b6faa596";
// This deployment is accepted only for the independently replayed file inventory.
const it_current_core = namespaces.Registry.it_current_figure_core;
const sr_selected_defaults = "cd0624188c22163e38bdee69bbe0e67bf74f231eeeb023a2834abd84de4cc2d7";
const vi_selected_defaults = "eb0dd59011bfb846be294843217806fa3c2de3eeec75d24fb9960eb083d19efc";
const vi_observed_defaults = "36f91d60b106a4cd26045775717de845d267faa5e76b4a801682db2dcd497ad4";
const sr_observed_defaults = "9755bd766754d1d6e0ede764ca11eb351c4da75363cb6297c70668dba657b31f";

const OrdinaryImageInfoDefaults = struct { wiki: []const u8, core: []const u8, selected: []const u8, observed: []const u8 };
const ordinary_imageinfo_defaults = [_]OrdinaryImageInfoDefaults{
    .{ .wiki = "srwiktionary", .core = accepted_core, .selected = sr_selected_defaults, .observed = sr_observed_defaults },
    .{ .wiki = "dewiktionary", .core = current_core, .selected = "3df21e8c1899d5e8c2fcf832c27078937f0bdd0184c1d47f4efc0aafe0e8fcf2",
        .observed = "fcec36637c8e8422b07a70996c64f9f9a12eba3259c902e737d304a834319357" },
    .{ .wiki = "thwiktionary", .core = current_core, .selected = "2701fcde41f03e6a73ed15eb4d127aeb5b4dbc304ad70f18bbc89b6cecd0cca6",
        .observed = "424f330eb29ae006d684238cf2d8dedc254af22f49d4a01e2224224212e85ac2" },
    .{ .wiki = "itwiktionary", .core = current_core, .selected = "58177d7029c25bdbb248f6b457c5872f304f2a4012cf054f68c35786f14e77db",
        .observed = "d99f3db235d0de81adc47a2951306c4d534c38d7e97bb67ebfa4dfe4ab560b93" },
    .{ .wiki = "ruwiktionary", .core = current_core, .selected = "57790899614f832d11c349fce6494be8bea952a498cfb3073a3a115ea8f23a75",
        .observed = "271ab18b8e25afe3e1c5e7fcda9514c6b5f5bfbcc04bc38c93434201db514b50" },
};
fn ordinaryImageInfoDefaults(wiki: []const u8) ?OrdinaryImageInfoDefaults {
    for (ordinary_imageinfo_defaults) |binding| if (equal(binding.wiki, wiki)) return binding;
    return null;
}

pub const DefaultsSource = struct {
    core: ?[]const u8,
    sha256: ?[32]u8 = null,
};

const wmf4_cores = [_][]const u8{ wmf4_core, "bb3b6755d485f60478c87c907f0557c53117142d", "93f1cdcc57c0891fb208c960a9f7fff6ca1ca35c", "a2f17941896ce97ea79981632f6ec9ffd9a79802", "992ad5e3679f848254828e823860ba8b3ad3b39b", "bfe24921d500b20f2938fb8fe2a09cf5cac80161", "6c5fe215cf45da0b1448e7ece41bde087e7ef4e2", "f03f1fdaa2d112807b6ce63170eb50e86de615bd", "6e76237de1cf29c08427d191f110a2c38c2b4cf9", d191_core };
fn wmf4Epoch(core: []const u8) bool {
    for (wmf4_cores) |member| if (equal(core, member)) return true;
    return false;
}
fn responseEpoch(core: []const u8) bool { return equal(core, current_core) or equal(core, response_core) or registrationEpoch(core) or wmf4Epoch(core); }
fn acceptedResponseCore(core: []const u8, epochs: bool) bool {
    return acceptedCore(core) or (epochs and responseEpoch(core));
}
fn compatibleResponseCore(left: []const u8, right: []const u8, epochs: bool) bool {
    return compatibleCore(left, right) or (epochs and responseEpoch(left) and responseEpoch(right));
}
// Exact handler/File/Linker/API/service byte identity is retained in the source
// profile binding. Each defaults/file observation keeps its original core.
fn acceptedCore(core: []const u8) bool { return equal(core, accepted_core) or equal(core, compatible_core) or equal(core, current_core); }
fn compatibleCore(left: []const u8, right: []const u8) bool {
    return equal(left, right) or (acceptedCore(left) and acceptedCore(right));
}
const invalid = error.InvalidFigureSizingSource;

pub const Record = struct {
    canonical_file: []const u8,
    file_sha1: []const u8,
    file_timestamp: []const u8,
    // ApiQueryImageInfo uses File.getWidth/getHeight: logical axes, including
    // the selected handler's orientation, not decoded bitmap backing axes.
    original_width: u32,
    original_height: u32,
    format: types.FigureFormat,
    width_px: u32,
    height_px: ?u32,
    sizing: types.FigureSizingPolicy,
    proof_kind: []const u8,
};
const Document = struct {
    schema: []const u8,
    wiki: []const u8,
    content_language: []const u8,
    core_revision: []const u8,
    namespace_registry_sha256: []const u8,
    observation_utc: []const u8,
    raw_sha256: []const u8,
    generator_sha256: []const u8,
    source_profile: Value,
    records: []const Record,
};
const FileState = enum { eligible, missing, unsupported, tiff_default_page };
const FileFact = struct {
    requested_file: []const u8,
    canonical_file: []const u8,
    state: FileState,
    batch: u32,
    file_sha1: []const u8,
    file_timestamp: []const u8,
    original_width: u32,
    original_height: u32,
    mime: []const u8,
    mediatype: []const u8,
    observed_svg_width_px: ?u32 = null,
    observed_svg_heights: ?[]const SvgHeightObservation = null,
    observed_batch: ?u32 = null,
};
const FilesDocument = struct {
    schema: []const u8,
    wiki: []const u8,
    content_language: []const u8,
    core_revision: []const u8,
    namespace_registry_sha256: []const u8,
    raw_sha256: []const u8,
    generator_sha256: []const u8,
    source_profile: Value,
    records: []const FileFact,
};
const RawFileBatch = struct {
    requests: []const []const u8,
    response: []const u8,
    observed_svg_width_px: ?u32 = null,
    observed_svg_occurrences: ?[]const RawSvgHeightObservation = null,
    tiff_metadata_response: ?[]const u8 = null,
    jpeg_metadata_only: ?bool = null,

    fn requiresFreshSvgReceipts(self: RawFileBatch, core: []const u8) !bool {
        if (!equal(core, wmf5_imageinfo_core)) return false;
        if (self.jpeg_metadata_only != null) return invalid;
        return self.observed_svg_occurrences != null;
    }

    pub fn jsonStringify(self: @This(), json_writer: anytype) !void {
        if (self.jpeg_metadata_only) |selected| return json_writer.write(.{
            .requests = self.requests, .response = self.response,
            .jpeg_metadata_only = selected,
        });
        if (self.tiff_metadata_response) |companion_bytes| return json_writer.write(.{
            .requests = self.requests, .response = self.response,
            .observed_svg_width_px = self.observed_svg_width_px,
            .observed_svg_occurrences = self.observed_svg_occurrences,
            .tiff_metadata_response = companion_bytes,
        });
        // Preserve the old record shape; absent is distinct from JSON null.
        return json_writer.write(.{ .requests = self.requests, .response = self.response,
            .observed_svg_width_px = self.observed_svg_width_px,
            .observed_svg_occurrences = self.observed_svg_occurrences });
    }
};
const RawFileBatches = struct { schema: []const u8, batches: []const RawFileBatch };
const max_batches = 10_000;
// File-level observations use a separate generator contract from occurrence v1.
pub const file_generator_sha256 = "a6c9ffe29ead25cc5a0ffa4796bfa2c9ffd10cca5a673c56593c181356d2af87";
const occurrence_generator_sha256 = "07321d59004f3d27f5ff9180995c9d0ab6d415ba815303aa176694e6b9eb8db9";
const lean_svg_generator_sha256 = "291815b430843d165791a59bccfe650c186772e6998fb60c4705f38638c196a2";
fn svgOccurrenceGenerator(value: []const u8) bool {
    return equal(value, file_generator_sha256) or equal(value, occurrence_generator_sha256) or equal(value, lean_svg_generator_sha256);
}
const previous_stream_generator_sha256 = "3b352a42f22e51eef1415800916ab8ace31407c6cc01291981f698970d060a15";
fn streamGenerator(value: []const u8) bool {
    return svgOccurrenceGenerator(value) or equal(value, previous_stream_generator_sha256) or
        equal(value, "7bce7ec0bd0acdf6a9d726ed50c1e85a64bc089731d0347d048f1787003d4c0b") or
        equal(value, "fab1f2a019e57235e7e2b562bb0ca01a6adeb5fa0686cbd28535157b494f0d37") or
        equal(value, "fa3c8823855b1673947c0fd3ea522bbbe276ef5fd59e2669b18b8906914ad74e");
}
fn observedFileGenerator(value: []const u8) bool {
    return streamGenerator(value) or
        equal(value, "ed4aade60ba51fe013fa99a53f4e190d0958a54bb4be5a8811082bda99be5783");
}
fn fileGenerator(value: []const u8) bool {
    return observedFileGenerator(value) or equal(value, "5275665a3638480185984f0702b4248bc42ba8cb5a24428ea01a8eb1e6f0c550");
}

// A known replay contract selects validators; the producer digest stays provenance.
pub const replay_contract = "wikidict.figure-files-replay.v1";
pub const replay_contract_v2 = "wikidict.figure-files-replay.v2";
pub const replay_contract_v3 = "wikidict.figure-files-replay.v3";
pub const replay_contract_v4 = "wikidict.figure-files-replay.v4";
pub const replay_contract_v6 = "wikidict.figure-files-replay.v6";
pub const replay_contract_v7 = "wikidict.figure-files-replay.v7";
const raw_record_encoding = "zstd-jsonl-v1";
fn explicitReplayContract(value: Value) !bool {
    if (value != .object) return invalid;
    const contract = value.object.get("replay_contract") orelse return false;
    if (contract != .string or (!equal(contract.string, replay_contract) and !equal(contract.string, replay_contract_v2) and !equal(contract.string, replay_contract_v3) and !equal(contract.string, replay_contract_v4) and !equal(contract.string, replay_contract_v6) and !equal(contract.string, replay_contract_v7))) return invalid;
    return true;
}
fn responseEpochContract(value: Value) bool {
    if (value != .object) return false;
    const contract = value.object.get("replay_contract") orelse return false;
    return contract == .string and (equal(contract.string, replay_contract_v3) or equal(contract.string, replay_contract_v4) or equal(contract.string, replay_contract_v6) or equal(contract.string, replay_contract_v7));
}
fn replayDocumentShape(a: A, value: Value) !Value {
    if (!try explicitReplayContract(value)) return value;
    var shape: Value = .{ .object = .empty };
    var fields = value.object.iterator();
    while (fields.next()) |entry| {
        if (!equal(entry.key_ptr.*, "replay_contract"))
            try shape.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
    return shape;
}

pub fn permitsLargeRawInput(a: A, projection: []const u8) A.Error!bool {
    // Called only after the ordinary 2 MiB raw-file limit rejected the input.
    // This selects a bounded transport envelope, never semantic acceptance.
    preflight(projection, true) catch return false;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const value = std.json.parseFromSliceLeaky(Value, temp, projection, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const contract = explicitReplayContract(value) catch return false;
    const shape = replayDocumentShape(temp, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const doc = std.json.parseFromValueLeaky(FilesDocument, temp, shape, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return equal(doc.schema, "wikidict.figure-sizing-files.v1") and
        (contract or fileGenerator(doc.generator_sha256)) and lowerHex(doc.generator_sha256, 64) and
        lowerHex(doc.core_revision, 40) and lowerHex(doc.namespace_registry_sha256, 64) and
        lowerHex(doc.raw_sha256, 64) and doc.records.len <= max_records and
        (if (doc.records.len == 0) doc.source_profile == .null else
            acceptedResponseCore(doc.core_revision, responseEpochContract(value)) and doc.source_profile == .object);
}

fn preflightFileBatches(bytes: []const u8) !void {
    if (bytes.len > max_metadata or !std.unicode.utf8ValidateSlice(bytes)) return invalid;
    var quoted = false;
    var escaped = false;
    var depth: usize = 0;
    var objects: usize = 0;
    var arrays: usize = 0;
    for (bytes) |byte| {
        if (quoted) {
            if (escaped) { escaped = false; continue; }
            if (byte == '\\') escaped = true else if (byte == '"') quoted = false;
            continue;
        }
        switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > 8) return invalid;
                if (byte == '{') objects += 1 else arrays += 1;
                if (objects > max_batches + 1 or arrays > max_batches + 1) return invalid;
            },
            '}', ']' => { if (depth == 0) return invalid; depth -= 1; },
            else => {},
        }
    }
    if (quoted or escaped or depth != 0) return invalid;
}


const SvgHeightObservation = struct {
    wiki: []const u8, title: []const u8, options: []const u8,
    height_px: u32, observed_width_px: u32, observed_height_px: u32, batch: u32,
    parse_core_binding_proven: bool,
};
const RawSvgHeightObservation = struct { request: []const u8, receipt: []const u8, response: []const u8 };
const SvgHeightAuthority = struct { width_bound: u32, observation: *const SvgHeightObservation };
const ParsedSvgHeight = struct { canonical_file: []const u8, title: []const u8, options: []const u8, height: u32, html: []const u8 };

fn occurrenceText(value: []const u8) bool {
    if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}
fn svgHeightKey(a: A, wiki: []const u8, title: []const u8, file: []const u8, options: []const u8, height: u32) ![]u8 {
    if (!occurrenceText(wiki) or !occurrenceText(title) or !occurrenceText(file) or !occurrenceText(options) or height == 0) return invalid;
    return std.fmt.allocPrint(a, "{s}\x00{s}\x00{s}\x00{s}\x00{d}", .{ wiki, title, file, options, height });
}
fn svgHeightFit(width: u32, original_height: u32, requested_height: u32) ?u32 {
    if (width == 0 or original_height == 0 or requested_height == 0) return null;
    const w: f64 = @floatFromInt(width); const h: f64 = @floatFromInt(original_height); const bound: f64 = @floatFromInt(requested_height);
    const ideal = w * bound / h; const up = @ceil(ideal);
    const selected = if (@floor(up * h / w + 0.5) > bound) @floor(ideal) else up;
    const fit_width = @max(@as(f64, 1), selected);
    if (fit_width > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
    return @intFromFloat(fit_width);
}
fn svgHeightWidthBound(width: u32, original_height: u32, requested_height: u32) ?u32 {
    _ = svgHeightFit(width, original_height, requested_height) orelse return null;
    // The ordinary requested-fit renderer must actually enter ImageHandler's
    // height-bound branch for an upfit. Preserve the original bound for downfits;
    // ceil(ideal width) suffices for an authenticated larger logical height.
    const w: f64 = @floatFromInt(width); const h: f64 = @floatFromInt(original_height);
    const bound = @max(w, @ceil(w * @as(f64, @floatFromInt(requested_height)) / h));
    if (bound > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
    return @intFromFloat(bound);
}
fn occurrenceFlag(value: Value, name: []const u8, expected: bool) !void {
    const item = try field(value, name);
    if (item != .bool or item.bool != expected) return invalid;
}
fn occurrenceUrlPart(a: A, source: []const u8) ![]const u8 {
    var i: usize = 0;
    while (i < source.len) : (i += 1) if (source[i] == '%') {
        if (i + 2 >= source.len or !std.ascii.isHex(source[i + 1]) or !std.ascii.isHex(source[i + 2])) return invalid;
        i += 2;
    };
    const owned = try a.dupe(u8, source);
    for (owned) |*byte| if (byte.* == '+') { byte.* = ' '; };
    const decoded = std.Uri.percentDecodeInPlace(owned);
    if (!std.unicode.utf8ValidateSlice(decoded)) return invalid;
    return decoded;
}
fn occurrenceRequestUrl(a: A, url: []const u8, server: []const u8, query: Value) !void {
    const prefix = try std.fmt.allocPrint(a, "https:{s}/w/api.php?", .{server});
    if (url.len > 7168 or !std.mem.startsWith(u8, url, prefix) or std.mem.indexOfScalar(u8, url, '#') != null) return invalid;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var parts = std.mem.splitScalar(u8, url[prefix.len..], '&');
    while (parts.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return invalid;
        const name = try occurrenceUrlPart(a, part[0..eq]); const value = try occurrenceUrlPart(a, part[eq + 1 ..]);
        if ((try used.getOrPut(a, name)).found_existing or !equal(try string(query, name), value)) return invalid;
    }
    if (query != .object or used.count() != query.object.count()) return invalid;
}
// An anonymous action=parse result does not declare a parser revision. For a
// WMF5 occurrence, require a fresh HTTP observation bound to this batch's
// independently authenticated ImageInfo response before replaying its HTML.
const SvgHeightReceiptBinding = struct {
    response_sha256: [64]u8,
    imageinfo_time: Timestamp,

    fn init(response: []const u8, observed: Timestamp) SvgHeightReceiptBinding {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(response, &digest, .{});
        return .{ .response_sha256 = std.fmt.bytesToHex(digest, .lower), .imageinfo_time = observed };
    }

    fn validate(self: *const SvgHeightReceiptBinding, receipt: Value) !void {
        if (!equal(try string(receipt, "imageinfo_response_sha256"), &self.response_sha256)) return invalid;
        const text = try string(receipt, "observed_utc");
        const observed = try timestamp(text);
        if (observed.fraction.len != 0 or !notAfter(self.imageinfo_time, observed)) return invalid;
        const date = try string(try field(receipt, "headers"), "date");
        const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
        const weekdays = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
        const year = std.fmt.parseInt(u16, text[0..4], 10) catch return invalid;
        const month = std.fmt.parseInt(u8, text[5..7], 10) catch return invalid;
        const day = std.fmt.parseInt(u8, text[8..10], 10) catch return invalid;
        // 0001-01-01 was Monday in the proleptic Gregorian calendar.
        const prior: u32 = year - 1;
        var days = prior * 365 + prior / 4 - prior / 100 + prior / 400 + day - 1;
        for (1..month) |m| days += std.time.epoch.getDaysInMonth(year, @enumFromInt(m));
        var buffer: [29]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer, "{s}, {s} {s} {s} {s} GMT", .{
            weekdays[days % 7], text[8..10], months[month - 1], text[0..4], text[11..19],
        });
        if (!equal(date, expected)) return invalid;
    }
};

fn parseSvgHeightObservation(a: A, ns: *const namespaces.Registry, server: []const u8, raw: RawSvgHeightObservation, binding: ?SvgHeightReceiptBinding) !ParsedSvgHeight {
    for ([_][]const u8{ raw.request, raw.receipt, raw.response }) |bytes| try preflight(bytes, false);
    const request = try std.json.parseFromSliceLeaky(Value, a, raw.request, .{ .allocate = .alloc_always });
    const receipt = try std.json.parseFromSliceLeaky(Value, a, raw.receipt, .{ .allocate = .alloc_always });
    const response = try std.json.parseFromSliceLeaky(Value, a, raw.response, .{ .allocate = .alloc_always });
    try occurrenceFlag(request, "controlled_single_token", true);
    try occurrenceFlag(request, "full_historical_page_render", false);
    try occurrenceFlag(receipt, "accepted", true);
    if (binding) |source| try source.validate(receipt);
    if (try positive(request, "request_count") != 1 or try positive(receipt, "request_count") != 1 or
        try positive(receipt, "status") != 200 or try positive(receipt, "response_bytes") != raw.response.len or
        !digestMatches(raw.response, try string(receipt, "response_sha256"))) return invalid;
    const query = try field(request, "query");
    if (query != .object or query.object.count() != 8) return invalid;
    for ([_][2][]const u8{ .{"action","parse"}, .{"contentmodel","wikitext"}, .{"format","json"},
        .{"formatversion","2"}, .{"maxlag","5"}, .{"prop","text"} }) |pair|
        if (!equal(try string(query, pair[0]), pair[1])) return invalid;
    try occurrenceRequestUrl(a, try string(request, "url"), server, query);
    const title = try string(query, "title"); const token = try string(query, "text");
    if (!occurrenceText(title) or !occurrenceText(token) or !std.mem.startsWith(u8, token, "[[") or !std.mem.endsWith(u8, token, "]]")) return invalid;
    const inner = token[2 .. token.len - 2];
    if (std.mem.indexOfAny(u8, inner, "[]") != null) return invalid;
    const pipe = std.mem.indexOfScalar(u8, inner, '|') orelse return invalid;
    const canonical = try canonicalFile(a, ns, inner[0..pipe]);
    const options = inner[pipe + 1 ..];
    const end = std.mem.indexOfScalar(u8, options, '|') orelse return invalid;
    const dimension = options[0..end];
    if (dimension.len < 4 or dimension[0] != 'x' or !std.mem.endsWith(u8, dimension, "px")) return invalid;
    const digits = dimension[1 .. dimension.len - 2];
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return invalid;
    const height = std.fmt.parseInt(u32, digits, 10) catch return invalid;
    if (height == 0) return invalid;
    if (response != .object or response.object.count() != 1) return invalid;
    const parsed = try field(response, "parse");
    if (parsed != .object or parsed.object.count() != 3 or !equal(try string(parsed, "title"), title) or try positive(parsed, "pageid") == 0) return invalid;
    return .{ .canonical_file = canonical, .title = title, .options = options, .height = height, .html = try string(parsed, "text") };
}

// Private source-only helper for figure_sizing.zig. Requires std, A,
// namespaces, encoder and the existing owned-result canonicalFile().
// Request/title/source/receipt authentication and PHP fit are caller duties.
const SvgHtmlProof = struct {
    const Tag = encoder.wikitext_syntax.Tag;

    fn whitespace(bytes: []const u8) bool {
        return std.mem.trim(u8, bytes, " \t\r\n").len == 0;
    }
    fn attrs(tag: Tag) !void {
        // tagAt deliberately does not validate duplicate or malformed attrs.
        // Accept only complete quoted attribute assignments from API HTML.
        var names: [32][]const u8 = undefined;
        var count: usize = 0;
        var at: usize = 0;
        while (at < tag.attrs.len) {
            if (!std.ascii.isWhitespace(tag.attrs[at])) return error.InvalidSvgHtmlEvidence;
            while (at < tag.attrs.len and std.ascii.isWhitespace(tag.attrs[at])) : (at += 1) {}
            if (at == tag.attrs.len) break;
            const start = at;
            while (at < tag.attrs.len and (std.ascii.isAlphanumeric(tag.attrs[at]) or tag.attrs[at] == '-' or tag.attrs[at] == '_' or tag.attrs[at] == ':')) : (at += 1) {}
            if (start == at or count == names.len) return error.InvalidSvgHtmlEvidence;
            const name = tag.attrs[start..at];
            for (names[0..count]) |old| if (std.ascii.eqlIgnoreCase(old, name)) return error.InvalidSvgHtmlEvidence;
            names[count] = name;
            count += 1;
            if (std.ascii.eqlIgnoreCase(name, "style") or
                (name.len >= 2 and std.ascii.eqlIgnoreCase(name[0..2], "on"))) return error.InvalidSvgHtmlEvidence;
            while (at < tag.attrs.len and std.ascii.isWhitespace(tag.attrs[at])) : (at += 1) {}
            if (at == tag.attrs.len or tag.attrs[at] != '=') return error.InvalidSvgHtmlEvidence;
            at += 1;
            while (at < tag.attrs.len and std.ascii.isWhitespace(tag.attrs[at])) : (at += 1) {}
            if (at == tag.attrs.len or (tag.attrs[at] != '\'' and tag.attrs[at] != '"')) return error.InvalidSvgHtmlEvidence;
            const quote = tag.attrs[at];
            at += 1;
            while (at < tag.attrs.len and tag.attrs[at] != quote) : (at += 1) {
                if (tag.attrs[at] == '<' or tag.attrs[at] == '>' or tag.attrs[at] == 0) return error.InvalidSvgHtmlEvidence;
            }
            if (at == tag.attrs.len) return error.InvalidSvgHtmlEvidence;
            at += 1;
        }
    }
    fn number(tag: Tag, key: []const u8) !u32 {
        const raw = tag.attr(key) orelse return error.InvalidSvgHtmlEvidence;
        if (raw.len == 0 or raw.len > 10) return error.InvalidSvgHtmlEvidence;
        for (raw) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidSvgHtmlEvidence;
        const value = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidSvgHtmlEvidence;
        if (value == 0) return error.InvalidSvgHtmlEvidence;
        return value;
    }
    fn hex(byte: u8) !u8 {
        return switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => error.InvalidSvgHtmlEvidence,
        };
    }
    fn href(a: A, ns: *const namespaces.Registry, raw: []const u8, expected: []const u8) !void {
        if (!std.mem.startsWith(u8, raw, "/wiki/") or raw.len <= 6 or raw.len > 8192 or
            std.mem.indexOfAny(u8, raw, "?#&\r\n\t\\") != null) return error.InvalidSvgHtmlEvidence;
        const encoded = raw[6..];
        const decoded = try a.alloc(u8, encoded.len);
        defer a.free(decoded);
        var at: usize = 0;
        var used: usize = 0;
        while (at < encoded.len) {
            var byte = encoded[at];
            if (byte == '%') {
                if (encoded.len - at < 3) return error.InvalidSvgHtmlEvidence;
                byte = (try hex(encoded[at + 1])) * 16 + (try hex(encoded[at + 2]));
                at += 3;
            } else at += 1;
            if (std.ascii.isControl(byte) or byte == '?' or byte == '#' or byte == '\\') return error.InvalidSvgHtmlEvidence;
            decoded[used] = byte;
            used += 1;
        }
        if (!std.unicode.utf8ValidateSlice(decoded[0..used])) return error.InvalidSvgHtmlEvidence;
        const actual = try canonicalFile(a, ns, decoded[0..used]);
        defer a.free(actual);
        if (!std.mem.eql(u8, actual, expected)) return error.InvalidSvgHtmlEvidence;
    }
};

fn observedSvgHtml(a: A, ns: *const namespaces.Registry, html: []const u8, canonical: []const u8, original_width: u32, original_height: u32, requested_height: u32) !u32 {
    if (html.len == 0 or html.len > max_response or original_width == 0 or original_height == 0 or requested_height == 0 or
        !std.unicode.utf8ValidateSlice(html) or std.mem.indexOfScalar(u8, html, 0) != null) return error.InvalidSvgHtmlEvidence;
    // A deliberately small evidence grammar, not a general HTML/DOM parser:
    // optional root DIV, one FIGURE, its A/IMG, and plain FIGCAPTION.
    var stack: [4][]const u8 = undefined;
    var depth: usize = 0;
    var roots: usize = 0;
    var figures: usize = 0;
    var links: usize = 0;
    var images: usize = 0;
    var captions: usize = 0;
    var observed_width: u32 = 0;
    var at: usize = 0;
    while (at < html.len) {
        if (std.mem.startsWith(u8, html[at..], "<!--")) {
            const end = std.mem.indexOfPos(u8, html, at + 4, "-->") orelse return error.InvalidSvgHtmlEvidence;
            if (std.mem.indexOf(u8, html[at + 4 .. end], "--") != null) return error.InvalidSvgHtmlEvidence;
            at = end + 3;
            continue;
        }
        if (html[at] != '<') {
            const end = std.mem.indexOfScalarPos(u8, html, at, '<') orelse html.len;
            const in_caption = depth != 0 and std.ascii.eqlIgnoreCase(stack[depth - 1], "figcaption");
            if (!in_caption and !SvgHtmlProof.whitespace(html[at..end])) return error.InvalidSvgHtmlEvidence;
            at = end;
            continue;
        }
        const tag = encoder.wikitext_syntax.tagAt(html, at) orelse return error.InvalidSvgHtmlEvidence;
        if (tag.end <= at or tag.end > html.len) return error.InvalidSvgHtmlEvidence;
        if (tag.end >= 2 and html[tag.end - 2] == '/' and !tag.is("img")) return error.InvalidSvgHtmlEvidence;
        try SvgHtmlProof.attrs(tag);
        if (tag.closing) {
            if (tag.self_closing or !SvgHtmlProof.whitespace(tag.attrs) or depth == 0 or
                !std.ascii.eqlIgnoreCase(stack[depth - 1], tag.name)) return error.InvalidSvgHtmlEvidence;
            if (tag.is("div") and figures != 1) return error.InvalidSvgHtmlEvidence;
            depth -= 1;
            at = tag.end;
            continue;
        }
        const parent: []const u8 = if (depth == 0) "" else stack[depth - 1];
        if (tag.is("div")) {
            if (depth != 0 or roots != 0 or figures != 0 or tag.self_closing) return error.InvalidSvgHtmlEvidence;
            roots += 1;
        } else if (tag.is("figure")) {
            if (figures != 0 or tag.self_closing or (depth != 0 and !std.ascii.eqlIgnoreCase(parent, "div")) or
                !std.mem.eql(u8, tag.attr("typeof") orelse return error.InvalidSvgHtmlEvidence, "mw:File/Thumb")) return error.InvalidSvgHtmlEvidence;
            figures += 1;
        } else if (tag.is("a")) {
            if (!std.ascii.eqlIgnoreCase(parent, "figure") or links != 0 or captions != 0 or tag.self_closing) return error.InvalidSvgHtmlEvidence;
            try SvgHtmlProof.href(a, ns, tag.attr("href") orelse return error.InvalidSvgHtmlEvidence, canonical);
            if (!std.mem.eql(u8, tag.attr("class") orelse return error.InvalidSvgHtmlEvidence, "mw-file-description")) return error.InvalidSvgHtmlEvidence;
            links += 1;
        } else if (tag.is("img")) {
            if (!std.ascii.eqlIgnoreCase(parent, "a") or images != 0 or links != 1 or
                !std.mem.eql(u8, tag.attr("class") orelse return error.InvalidSvgHtmlEvidence, "mw-file-element")) return error.InvalidSvgHtmlEvidence;
            if (try SvgHtmlProof.number(tag, "data-file-width") != original_width or
                try SvgHtmlProof.number(tag, "data-file-height") != original_height or
                try SvgHtmlProof.number(tag, "height") != requested_height) return error.InvalidSvgHtmlEvidence;
            const src = tag.attr("src") orelse return error.InvalidSvgHtmlEvidence;
            if (src.len == 0) return error.InvalidSvgHtmlEvidence;
            observed_width = try SvgHtmlProof.number(tag, "width");
            images += 1;
            at = tag.end;
            continue; // IMG is void, with or without the XHTML slash.
        } else if (tag.is("figcaption")) {
            if (!std.ascii.eqlIgnoreCase(parent, "figure") or captions != 0 or images != 1 or tag.self_closing) return error.InvalidSvgHtmlEvidence;
            captions += 1;
        } else return error.InvalidSvgHtmlEvidence;
        // Width/height on enclosing containers are not image geometry evidence.
        if (tag.attr("width") != null or tag.attr("height") != null) return error.InvalidSvgHtmlEvidence;
        if (depth == stack.len) return error.InvalidSvgHtmlEvidence;
        stack[depth] = tag.name;
        depth += 1;
        at = tag.end;
    }
    if (depth != 0 or figures != 1 or links != 1 or images != 1 or captions != 1 or observed_width == 0) return error.InvalidSvgHtmlEvidence;
    return observed_width;
}

// Context observations belong only to the canonical requested row; aliases
// still compare the same physical identity without acquiring those observations.
// WMF9 core 1926376d includes/Media/XCFHandler.php inherits BitmapHandler
// logical axes and renders a PNG. The caller already matched the raw digest,
// timestamp, MIME, title and both axes against this unsupported file fact.
fn xcfThumbnailAxes(fact: FileFact, core: []const u8, repository: []const u8, image: Value) bool {
    if (!equal(core, wmf9_core) or !equal(repository, "shared") or fact.state != .unsupported or
        !equal(fact.mime, "image/x-xcf") or !equal(fact.mediatype, "BITMAP") or
        !std.ascii.endsWithIgnoreCase(fact.canonical_file, ".xcf") or
        fact.original_width == 0 or fact.original_height == 0 or !lowerHex(fact.file_sha1, 40)) return false;
    const size = field(image, "size") catch return false;
    const metadata = field(image, "metadata") catch return false;
    if (size != .integer or size.integer <= 0 or metadata != .array or metadata.array.items.len != 1) return false;
    const item = metadata.array.items[0];
    return item == .object and item.object.count() == 2 and
        equal(string(item, "name") catch return false, "colorType") and
        equal(string(item, "value") catch return false, "truecolour-alpha");
}

// WMF9 WebPHandler.php (4a3fa93de539a2a13ce9cc9475af5e3e45037a5a576cac2df21139120593fe5a)
// accepts compatible v2 metadata. Simple VP8/VP8L records carry compression
// and axes, plus bits=8 on v3. VP8X adds animated and transparency together.
// Keep that omission confined to the width-only replay of unsupported facts.
fn webpThumbnailAxes(a: A, fact: FileFact, core: []const u8, repository: []const u8, image: Value) A.Error!bool {
    if (!equal(core, wmf9_core) or !equal(repository, "shared") or fact.state != .unsupported or
        !equal(fact.mime, webp_handler.mime) or !equal(fact.mediatype, webp_handler.mediatype) or
        !std.ascii.endsWithIgnoreCase(fact.canonical_file, ".webp") or !lowerHex(fact.file_sha1, 40)) return false;
    const size = field(image, "size") catch return false;
    if (size != .integer or size.integer <= 0) return false;
    staticWebPAxesIn(a, image, fact.original_width, fact.original_height, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

fn boundedThumbnailRecord(fact: FileFact, key: []const u8) Record {
    return .{ .canonical_file = key, .file_sha1 = fact.file_sha1, .file_timestamp = fact.file_timestamp,
        .original_width = fact.original_width, .original_height = fact.original_height,
        .format = .thumbnail, .width_px = fact.original_width, .height_px = null, .sizing = .requested_fit,
        .proof_kind = if (equal(fact.mime, webp_handler.mime)) "file-webp-thumbnail-width-bound" else "file-xcf-thumbnail-width-bound" };
}

// Commons capitalizes its own filenames even on a case-sensitive wiki.
// A direct local page can own that spelling, with a different bitmap. Keep
// the captured canonical title but grant the shared file only its request key.
fn sharedPngKey(requested: []const u8, canonical: []const u8, page: Value) bool {
    const start = (std.mem.indexOfScalar(u8, requested, ':') orelse return false) + 1;
    if (requested.len != canonical.len or start >= requested.len or !std.ascii.isLower(requested[start]) or
        canonical[start] != std.ascii.toUpper(requested[start]) or !equal(requested[0..start], canonical[0..start]) or
        !equal(requested[start + 1..], canonical[start + 1..]) or page.object.contains("pageid")) return false;
    const missing = page.object.get("missing") orelse return false;
    const known = page.object.get("known") orelse return false;
    return missing == .bool and missing.bool and known == .bool and known.bool;
}

fn sameFileFact(left: FileFact, right: FileFact) bool {
    return left.state == right.state and equal(left.canonical_file, right.canonical_file) and
        equal(left.file_sha1, right.file_sha1) and equal(left.file_timestamp, right.file_timestamp) and
        left.original_width == right.original_width and left.original_height == right.original_height and
        equal(left.mime, right.mime) and equal(left.mediatype, right.mediatype) and
        left.observed_svg_width_px == right.observed_svg_width_px and left.observed_batch == right.observed_batch;
}

fn equal(left: []const u8, right: []const u8) bool { return std.mem.eql(u8, left, right); }
fn field(value: Value, name: []const u8) !Value {
    if (value != .object) return invalid;
    return value.object.get(name) orelse return invalid;
}
fn string(value: Value, name: []const u8) ![]const u8 {
    const result = try field(value, name);
    if (result != .string) return invalid;
    return result.string;
}
fn positive(value: Value, name: []const u8) !u32 {
    const result = try field(value, name);
    if (result != .integer or result.integer <= 0) return invalid;
    return std.math.cast(u32, result.integer) orelse return invalid;
}
fn nonnegativeInteger(value: Value) bool {
    if (value == .integer) return value.integer >= 0;
    if (value != .number_string or value.number_string.len == 0) return false;
    for (value.number_string) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}
fn digestMatches(bytes: []const u8, expected: []const u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return equal(&std.fmt.bytesToHex(digest, .lower), expected);
}
fn lowerHex(value: []const u8, count: usize) bool {
    if (value.len != count) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    return true;
}
// Allocation bounds precede JSON materialization. Braces inside strings do not
// count; JSON syntax and all field shapes are checked independently below.
fn preflight(bytes: []const u8, projection: bool) !void {
    return preflightBounded(bytes, projection, if (projection) max_metadata else max_response);
}

// Some DjVu ImageInfo responses include a multi-megabyte page inventory.
// Only the current streamed file batch may use this larger response cap.
const max_file_response = 8 * 1024 * 1024;
fn preflightBounded(bytes: []const u8, projection: bool, limit: usize) !void {
    if (bytes.len > limit or !std.unicode.utf8ValidateSlice(bytes)) return invalid;
    var quoted = false; var escaped = false; var depth: usize = 0; var objects: usize = 0; var arrays: usize = 0;
    var containers: [32]u8 = undefined;
    var root_array_waiting = false; var root_array_items: usize = 0;
    for (bytes) |byte| {
        if (quoted) {
            if (escaped) { escaped = false; continue; }
            if (byte == '\\') escaped = true else if (byte == '"') quoted = false;
            continue;
        }
        // The only valid root-valued array is records. Count every direct
        // element, including malformed scalar elements, before JSON allocates.
        if (projection and depth == 2 and containers[1] == '[') {
            if (byte == ',') root_array_waiting = true else if (root_array_waiting and byte != ']' and !std.ascii.isWhitespace(byte)) {
                root_array_items += 1; if (root_array_items > max_records) return invalid;
                root_array_waiting = false;
            }
        }
        switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                if (depth == containers.len) return invalid;
                containers[depth] = byte;
                depth += 1;
                if (projection and depth == 2 and byte == '[') root_array_waiting = true;
                if (byte == '{') objects += 1 else arrays += 1;
                // Root, profile, family map, its five entries and extensions.
                if (projection and (objects > max_records + 9 or arrays > 2)) return invalid;
            },
            '}', ']' => { if (depth == 0) return invalid; depth -= 1; },
            else => {},
        }
    }
    if (quoted or escaped or depth != 0) return invalid;
}
const Timestamp = struct { seconds: []const u8, fraction: []const u8 };
fn timestamp(value: []const u8) !Timestamp {
    if (value.len < 20 or value[value.len - 1] != 'Z' or value[4] != '-' or value[7] != '-' or value[10] != 'T' or value[13] != ':' or value[16] != ':') return invalid;
    const ranges = [_][2]usize{ .{0,4}, .{5,7}, .{8,10}, .{11,13}, .{14,16}, .{17,19} };
    var values: [6]u32 = undefined;
    for (ranges, 0..) |range, i| {
        const digits = value[range[0]..range[1]];
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return invalid;
        values[i] = std.fmt.parseInt(u32, digits, 10) catch return invalid;
    }
    const year = values[0]; const month = values[1]; const day = values[2];
    if (year == 0 or month == 0 or month > 12 or day == 0 or values[3] > 23 or values[4] > 59 or values[5] > 59) return invalid;
    const days = [_]u32{31,28,31,30,31,30,31,31,30,31,30,31};
    const limit = days[month - 1] + @as(u32, if (month == 2 and year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 1 else 0);
    if (day > limit) return invalid;
    const fraction = if (value.len == 20) "" else value[20 .. value.len - 1];
    if (value.len != 20 and (value[19] != '.' or fraction.len == 0)) return invalid;
    for (fraction) |byte| if (!std.ascii.isDigit(byte)) return invalid;
    return .{ .seconds = value[0..19], .fraction = fraction };
}
fn notAfter(left: Timestamp, right: Timestamp) bool {
    switch (std.mem.order(u8, left.seconds, right.seconds)) { .lt => return true, .gt => return false, .eq => {} }
    for (0..@max(left.fraction.len, right.fraction.len)) |i| {
        const x = if (i < left.fraction.len) left.fraction[i] else '0';
        const y = if (i < right.fraction.len) right.fraction[i] else '0';
        if (x != y) return x < y;
    }
    return true;
}
fn canonicalFile(a: A, ns: *const namespaces.Registry, value: []const u8) ![]u8 {
    if (value.len == 0 or std.mem.indexOfAny(u8, value, "|\x00\r\n\t") != null) return invalid;
    const original = ns.ofTitle(value);
    if (original.id == -2) return ns.normalizeTitle(a, original.text, 6, .literal);
    const normalized = try ns.normalizeTitle(a, value, 6, .any);
    errdefer a.free(normalized);
    if (ns.ofTitle(normalized).id != 6) return invalid;
    return normalized;
}
fn officialServer(a: A, wiki: []const u8) ![]u8 {
    if (!std.mem.endsWith(u8, wiki, "wiktionary") or wiki.len <= "wiktionary".len) return invalid;
    const prefix = wiki[0 .. wiki.len - "wiktionary".len];
    for (prefix) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return invalid;
    const server = try std.fmt.allocPrint(a, "//{s}.wiktionary.org", .{prefix});
    for (server) |*byte| if (byte.* == '_') { byte.* = '-'; };
    return server;
}
fn general(value: Value, wiki: []const u8, language: []const u8, server: []const u8, core: []const u8) !Value {
    return generalWithEpoch(value, wiki, language, server, core, false, .ordinary);
}
const selected_jpeg_core = namespaces.Registry.selected_jpeg_core;
const el_selected_jpeg_core = "abf3d859bb1182fed88a28cd4bc89bdd02588d4c";
const el_selected_jpeg_sources = "6905e0e3eb11f5c56867497996034879ef4332f699b0a9b44a69bc4872ac0cf4";
const el_selected_jpeg_response = "4926de384b730b34976b2b2f155513e2ea37bd259609c1e02c377f4e10731161";
const el_selected_jpeg_defaults = "74411b275273b1bad8199acc30da6e3e01adaff84008be7382475883a8b63bde";

fn elSelectedJpegDefaults(ns: *const namespaces.Registry, defaults: DefaultsSource) bool {
    const sha = defaults.sha256 orelse return false;
    return equal(ns.wiki, "elwiktionary") and equal(ns.content_language, "el") and equal(ns.dump_date, "20261001") and
        equal(&std.fmt.bytesToHex(ns.source_sha256, .lower), "107b12a118cd3a3b0009a403eb61c99dca63ab8eb1210a2ce8bb0877e13ee6cf") and
        equal(defaults.core orelse return false, current_core) and
        equal(&std.fmt.bytesToHex(sha, .lower), el_selected_jpeg_defaults);
}


// Pin the complete ordered request for each original ImageInfo response.
fn selectedJpegFiles(wiki: []const u8, site: []const u8) ?[]const []const u8 {
    const Observation = struct { wiki: []const u8, digest: []const u8, files: []const []const u8 };
    const observations = [_]Observation{
        .{ .wiki = "elwiktionary", .digest = el_selected_jpeg_response, .files = &.{"Αρχείο:Arsen 11.jpg"} },
        .{ .wiki = "elwiktionary", .digest = "4a41a36892c47d5b1b995d3ba5ca3f8c76ddaf56cc7cce4547b4ff3593314a1e", .files = &.{
            "Αρχείο:P1000292 Lathyrus odoratus (Dorothy Eckford) (Leguminosae) Plant.JPG",
            "Αρχείο:PeaspodsJuly08.jpg",
        } },
        .{ .wiki = "nnwiktionary", .digest = "3a9dac99e11d001a2cb7a2fcc34cb4c2a98184e00cc26c49f5922becd4b29a16", .files = &.{"Fil:Russian-Matroshka.jpg"} },
        .{ .wiki = "nnwiktionary", .digest = "d83074f58020853afd669bfca982569b4382f5e5972666238a4891368dd9c74c", .files = &.{"Fil:NGC 4414 (NASA-med).jpg"} },
        .{ .wiki = "nnwiktionary", .digest = "e3e86dbbefc759aaa56ef9439941727c6b49c0456b486212f89b366e73dc7719", .files = &.{"Fil:Hohenfriedeberg - Attack of Prussian Infantry - 1745.jpg"} },
        .{ .wiki = "nnwiktionary", .digest = "e0c3b753f5a7a0237b79e7c313646900c1c1444862bfe7f5b4932d93ab99463a", .files = &.{"Fil:Sunflower sky backdrop.jpg"} },
        .{ .wiki = "nahwiktionary", .digest = "4b6c093bbc67754eef25200429e394ffceda7abcc2a222fd936799f9e25eb448", .files = &.{"Īxiptli:Rubythroathummer65.jpg"} },
    };
    for (observations) |entry| {
        if (equal(wiki, entry.wiki) and digestMatches(site, entry.digest)) return entry.files;
    }
    return null;
}

// Exact dated local ImageInfo, qualified against the same 14 handler/API
// source leaves as the existing selected SD JPEG deployment.
const sd_local_antenna = "فائل:antenna.jpg";
const sd_local_antenna_core = "2cc57e980dd9a87e4317e8bc149645123deaaed3";
const sd_local_antenna_response = "0ca647bf534b1223bb0ebc0ad673a1681b0c7f2861bb1f5c20827c000d99fd7d";

// Holds the exact original two frames, nine dated SQL batches, and the
// raw response for 11 separately authenticated lexical file titles.
const sd_catalogue_raw = "2ea26965ea3eb6d110f7159a908ce39165b9485297d6d25447d83d65a4784a3a";

fn sdCatalogue(raw_digest: []const u8, records: u64, batches: u64) bool {
    return records == 343 and batches == 12 and equal(raw_digest, sd_catalogue_raw);
}

fn selectedSdJpeg(site: []const u8) ?[]const u8 {
    const exact = "3b9e78bbae62834749d361eb74116b444030cc6628650443109b1aace970ffcb";
    return if (digestMatches(site, exact)) "فائل:Devil's Staircase Wales.jpg" else null;
}

// GOM's complete dated SQL inventory and its three exact ImageInfo observations.
// This source scope does not admit 2cc57 as a general response epoch.
const gom_current_core = namespaces.Registry.gom_current_figure_core;
const id_current_core = namespaces.Registry.id_current_figure_core;
const fj_current_core = namespaces.Registry.fj_current_figure_core;
const chr_current_core = namespaces.Registry.chr_current_figure_core;
const rw_current_core = namespaces.Registry.rw_current_figure_core;
const gv_current_core = namespaces.Registry.gv_current_figure_core;
const wmf9_core = namespaces.Registry.wmf9_siteinfo_core;
const gv_wmf7_core = namespaces.Registry.gv_wmf7_figure_core;
fn gomCurrent(core: []const u8, wiki: []const u8) bool {
    return equal(core, gom_current_core) and equal(wiki, "gomwiktionary");
}

// Each inventory is the ordered File title sequence from the edition's
// dated SQL. Its site binding selects the namespace and defaults snapshot.
const SqlFileEdition = enum {
    indonesian,
    tigrinya,
    aromanian,
    fijian,
    cherokee,
    rwandan,
    manx,
    manx_wmf7,

    fn select(core: []const u8, wiki: []const u8) ?SqlFileEdition {
        if (equal(core, gv_wmf7_core)) return if (equal(wiki, "gvwiktionary")) .manx_wmf7 else null;
        if (equal(core, gv_current_core)) return if (equal(wiki, "gvwiktionary")) .manx else null;
        if (equal(core, rw_current_core)) return if (equal(wiki, "rwwiktionary")) .rwandan else null;
        if (equal(core, chr_current_core)) return if (equal(wiki, "chrwiktionary")) .cherokee else null;
        if (equal(core, fj_current_core)) return if (equal(wiki, "fjwiktionary")) .fijian else null;
        if (!equal(core, id_current_core)) return null;
        if (equal(wiki, "idwiktionary")) return .indonesian;
        if (equal(wiki, "tiwiktionary")) return .tigrinya;
        if (equal(wiki, "roa_rupwiktionary")) return .aromanian;
        return null;
    }

    fn coreRevision(self: SqlFileEdition) []const u8 {
        return switch (self) { .manx => gv_current_core, .manx_wmf7 => gv_wmf7_core, .rwandan => rw_current_core, .cherokee => chr_current_core, .fijian => fj_current_core, else => id_current_core };
    }

    fn language(self: SqlFileEdition) []const u8 {
        return switch (self) { .indonesian => "id", .tigrinya => "ti", .aromanian => "rup", .fijian => "fj", .cherokee => "chr", .rwandan => "rw", .manx, .manx_wmf7 => "gv" };
    }

    fn titleCount(self: SqlFileEdition) u32 {
        return switch (self) { .indonesian => 86_767, .tigrinya => 148, .aromanian => 205, .fijian => 223, .cherokee => 189, .rwandan => 153, .manx, .manx_wmf7 => 215 };
    }

    fn matchesHeader(self: SqlFileEdition, header: StreamHeader) bool {
        return equal(header.content_language, self.language()) and header.records_count == self.titleCount() and
            header.base_batches != 0 and header.observed_batches == 0;
    }

    fn titleHash(self: SqlFileEdition) [32]u8 {
        return switch (self) {
            .indonesian => comptime titleDigest("1d1d0b320960d8d5cb270a643f81f85c9e6e8c9bf901215ff6e2dd91ddf20d64"),
            .tigrinya => comptime titleDigest("ee1ffe1ed0453dc4f937955a25360b64109e3e07e9b35d355b9ebbcae799c321"),
            .aromanian => comptime titleDigest("8605cea5f4dc6c9a3f27ae6a4bb98c34dd64c6e74fa2dd4bfc99b7cc05532c77"),
            .fijian => comptime titleDigest("3ded7c23efe667df17863a87fd5398f6173032e42dfdb65a0943d8f4f0d22f3c"),
            .cherokee => comptime titleDigest("2bc2dd8a3a1166159cb7890f7fae5fd4179d334352b60f9e06e1e77ffb8f0315"),
            .rwandan => comptime titleDigest("03ee465b75863f2c59e45cb250d3e8ce3d04f1f0ae9e98ef33befa3540c1ccd4"),
            .manx, .manx_wmf7 => comptime titleDigest("ed83376a67e2be9750ddf7fc0e5abcd12cde21c3687011de0555aea649a1606b"),
        };
    }

    fn titleDigest(comptime hex: []const u8) [32]u8 {
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
        return bytes;
    }

    fn defaultsMatch(self: SqlFileEdition, ns: *const namespaces.Registry, digest: [32]u8) bool {
        return switch (self) {
            .indonesian => ns.isCurrentIdFigureDefaults(digest),
            .tigrinya => ns.isCurrentTiFigureDefaults(digest),
            .aromanian => ns.isCurrentRoaFigureDefaults(digest),
            .fijian => ns.isCurrentFjFigureDefaults(digest),
            .cherokee => ns.isCurrentChrFigureDefaults(digest),
            .rwandan => ns.isCurrentRwFigureDefaults(digest),
            .manx, .manx_wmf7 => equal(ns.gvFigureDefaultsCore(digest) orelse return false, self.coreRevision()),
        };
    }
};
const gom_raw_sha = "396f29f2ce051d33c54eca968a7faadf1eafbb8f01efaf6e9d518847af54d4a5";
const gom_responses = [_]struct { titles: usize, sha: []const u8 }{
    .{ .titles = 50, .sha = "261d69151db07d650e38a16ab9364f8720316454d3154b45c014d19750cbee2f" },
    .{ .titles = 50, .sha = "3ab66290c7c7f3873459c88d5fe9c8db03f515385f30927d4914d473516ae5db" },
    .{ .titles = 30, .sha = "ae50a2e87fed2683cab497ed9025ba4d82757b09e89ca7af431c83e223637bea" },
};

const ImageInfoScope = enum { ordinary, wmf9_sql, gom_current, rollout_base, mon_current, sql_current, it_current, dated_sql, selected_jpeg, sd_current_jpeg, svg_width, french_jpeg, hungarian_missing_ogg, greek_audio_ogg, vietnamese_svg };

// These roles use only the file state or explicit thumbnail returned by
// ImageInfo. The deployment does not supply general file or parser authority.
fn historicalObservationScope(batch: RawFileBatch, ns: *const namespaces.Registry, source_profile: Value) !ImageInfoScope {
    if (batch.tiff_metadata_response != null or batch.observed_svg_occurrences != null or
        !equal(ns.dump_date, "20261001") or !gifProfile(source_profile)) return invalid;
    const english = equal(ns.wiki, "enwiktionary");
    if (webpProfile(source_profile) != english) return invalid;
    if (equal(ns.wiki, "viwiktionary") and equal(ns.content_language, "vi") and
        vietnameseDefaults(source_profile, current_core) and batch.jpeg_metadata_only == null) return .vietnamese_svg;
    if (batch.observed_svg_width_px != null) {
        if (english or equal(ns.wiki, "frwiktionary") or equal(ns.wiki, "elwiktionary") or
            equal(ns.wiki, "thwiktionary") or equal(ns.wiki, "itwiktionary")) return .svg_width;
    } else if (batch.jpeg_metadata_only != null) {
        if (equal(ns.wiki, "frwiktionary")) return .french_jpeg;
    } else {
        if (equal(ns.wiki, "huwiktionary")) return .hungarian_missing_ogg;
        if (equal(ns.wiki, "elwiktionary")) return .greek_audio_ogg;
    }
    return invalid;
}
fn generalWithEpoch(value: Value, wiki: []const u8, language: []const u8, server: []const u8, core: []const u8, epochs: bool, scope: ImageInfoScope) !Value {
    if (value != .object or value.object.contains("error") or value.object.contains("errors") or value.object.contains("warnings")) return invalid;
    const query = try field(value, "query");
    const item = try field(query, "general");
    const remote = try string(item, "server");
    const bare = if (std.mem.startsWith(u8, remote, "https:")) remote[6..] else remote;
    if (!equal(try string(item, "wikiid"), wiki) or !equal(try string(item, "lang"), language) or
        !equal(try string(item, "git-hash"), core) or !equal(bare, server)) return invalid;
    if (scope == .wmf9_sql) {
        const case = try string(item, "case");
        const limits = try field(item, "thumblimits");
        if (!epochs or !equal(core, wmf9_core) or !equal(try string(item, "generator"), namespaces.Registry.wmf9_generator) or
            (!equal(case, "case-sensitive") and !equal(case, "first-letter")) or (try field(item, "rtl")) != .bool or
            limits != .object or limits.object.count() != 3 or try positive(limits, "0") != 180 or
            try positive(limits, "1") != 250 or try positive(limits, "2") != 400) return invalid;
        return query;
    }
    if (equal(core, gv_wmf7_core) and scope != .dated_sql) return invalid;
    if (scope == .mon_current and (!equal(core, wmf5_rollout_core) or !equal(wiki, "mnwwiktionary") or
        !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.5"))) return invalid;
    if (scope == .sql_current and (!equal(core, wmf5_rollout_core) or
        (!equal(wiki, "sawiktionary") and !equal(wiki, "shwiktionary")) or
        !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.5"))) return invalid;
    if (scope == .it_current and (!equal(core, it_current_core) or !equal(wiki, "itwiktionary") or
        !equal(language, "it") or !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.6"))) return invalid;
    if (scope == .dated_sql) {
        const edition = SqlFileEdition.select(core, wiki) orelse return invalid;
        const generator = if (edition == .manx_wmf7) "MediaWiki 1.48.0-wmf.7" else "MediaWiki 1.48.0-wmf.6";
        if (!equal(language, edition.language()) or !equal(try string(item, "generator"), generator)) return invalid;
    }
    if (scope == .gom_current and (!gomCurrent(core, wiki) or
        !equal(language, "gom") or !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.6"))) return invalid;
    if (scope == .selected_jpeg and (!(if (equal(wiki, "elwiktionary")) equal(core, el_selected_jpeg_core) else
        equal(core, selected_jpeg_core) and (equal(wiki, "nnwiktionary") or equal(wiki, "nahwiktionary"))) or
        !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.6"))) return invalid;
    if (scope == .sd_current_jpeg and ((!equal(core, selected_jpeg_core) and !equal(core, sd_local_antenna_core)) or !equal(wiki, "sdwiktionary") or
        !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.6"))) return invalid;
    if (scope == .rollout_base or scope == .mon_current or scope == .sql_current or scope == .it_current or scope == .dated_sql or scope == .gom_current or scope == .selected_jpeg or scope == .sd_current_jpeg or equal(core, wmf5_imageinfo_core)) {
        if (scope == .rollout_base and (!equal(core, wmf5_rollout_core) or
            (!equal(wiki, "dewiktionary") and !equal(wiki, "ruwiktionary") and !equal(wiki, "thwiktionary")) or
            !equal(try string(item, "generator"), "MediaWiki 1.48.0-wmf.5"))) return invalid;
        const rtl = try field(item, "rtl");
        const limits = try field(item, "thumblimits");
        if (scope == .ordinary and ordinaryImageInfoDefaults(wiki) == null) return invalid;
        if (!epochs or !std.mem.endsWith(u8, wiki, "wiktionary") or
            (scope != .dated_sql and !equal(wiki[0 .. wiki.len - "wiktionary".len], language)) or
            !equal(try string(item, "case"), "case-sensitive") or
            rtl != .bool or rtl.bool != (scope == .sd_current_jpeg) or
            limits != .object or limits.object.count() != 3 or try positive(limits, "0") != 180 or
            try positive(limits, "1") != 250 or try positive(limits, "2") != 400) return invalid;
    } else if (!acceptedResponseCore(core, epochs)) return invalid;
    return query;
}

const profile_strings = [_][2][]const u8{
    .{"kind", "wikimedia-imagehandler-v3"},
    .{"site_family", "wikimedia-wiktionary"},
    .{"png_handler_sha256", "47de6d86c665bfcce949a4199d05842a6bf3d8a39cd97af280b7c0a857a86840"},
    .{"paged_tiff_handler_sha256", "b7b733e254f248f0ef2f196a38675700ef3837b41ce26b96bff0d32cc9f8e6c5"},
    .{"paged_tiff_image_sha256", "2de8768338aaa885d38fabb04c4f844fa2bf1910dc6cf914fb2d65f8e0b41e45"},
    .{"local_file_sha256", "193d8640f2e75995741767e1d80ea319f97222b10a76b0748c63f9b8d7343354"},
    .{"foreign_api_file_sha256", "319fd927464b5e0b633ed0386061f051a30ac87ebf2524ce275d89ddcbecf746"},
    .{"jpeg_handler_sha256", "be3aeaab237907ea751c5d5c99ac4c039c40ca0d1c4476a7d6fcfb4f86daf6eb"},
    .{"exif_bitmap_handler_sha256", "e50838b284c4a0dc013da4a405bf568144c9f63e9bd162e19da79f2dbc9f4f45"},
    .{"bitmap_handler_sha256", "d479a959113ddeb55d07ba5607d4a06c52010cba60b616544fcc0800aaab2ce4"},
    .{"transformational_image_handler_sha256", "8abe6f37493ed21944d20385e433a0091e8c8e6b019216b41edc849a13df9970"},
    .{"imageinfo_api_sha256", "e86d5021447684f9bc6f56140a16f6f0a117b8d752ef678b37e66553512318b5"},
    .{"linker_sha256", "202965a43866f0bc5a2ed0f0aaa898dfb27fc91a9a78b6f205ba5f16beea96f5"},
    .{"image_handler_sha256", "2e4b6fd849ff0eddbf01163229305c899ab620b75e21f1c48ca63b53c0a84696"},
    .{"media_handler_sha256", "a56e9e26bb3152b524971b5bc9d9078c1f7ec3741777e32dc7c93d0cf2f1ce96"},
    .{"file_sha256", "45f446888af647f1b175f43580daae9cf9393883c04c30af743821647b681396"},
    .{"svg_handler_sha256", "f3e8b5c497c8ed3871e89edb23ca19c8279caf93a6697f2b9431a562204637a9"},
    .{"handler_factory_sha256", "70a1e42eea69913af2435f68ddd31b8ba6acf0e0e02abf4573e2792a11c42461"},
    .{"service_wiring_sha256", "784aed3e7d2d205cdfab25c99c9952859fbbb0dcb1e8ac17cde470e72b1a9571"},
    .{"wmf_common_sha256", "1390345238dac0e6fe034d5645ce240d82207f27d8e445255dbd6ceabbcf4d17"},
    .{"wmf_initialise_sha256", "438a10cf3567c592cd1504722b5c86f810786952d15b7495e003fc24dfee8aff"},
    .{"paged_tiff_manifest_sha256", "09662c0816af5f534b540582f3fdf50486673433b48b164e63ad14097f0848eb"},
    .{"timed_media_manifest_sha256", "46a14f5dabc9ff8d064854ed8e6ab5103cf0aa29927ce69a36744c0370e1f639"},
    .{"pdf_manifest_sha256", "97ccd0e0302cd0d2b33a4b04afb7c44ba933f75ce984aa21402baa7e8450d6da"},
    .{"three_d_manifest_sha256", "ee490e501725afa14926147c61c2ee89c3e320f4d6824703f0306bd5d5d0c10b"},
    .{"timed_media_registration_sha256", "a3bea9ce1ce5026b983fa1f3a528f9560d02e152996151dc22d2e18320d94da9"},
    .{"timed_media_presets_sha256", "06c3e0c9a65d840d0d8e391389b3b0986699b57c3a9836af1bd6a76b8d6d8529"},
    .{"timed_media_namespaces_sha256", "a1043b29b314adb045baa66faefaf007238ae2411297760c33ced75cfcf39ed2"},
};
const it_current_profile_strings = [_][2][]const u8{
    .{"local_file_sha256", "067dff585a8028a92c897ca5a021c25ef80e55c891fe305803a70e3e7cde4352"},
    .{"bitmap_handler_sha256", "0adb3a33a92091f2612aa4523ab304f5c1186af3d6f56e59f6584e9194e02da9"},
    .{"imageinfo_api_sha256", "b070f6cbf5d1fa780ce1636f1c44a2433434f9f9b82eaf6ece6681e05efcd386"},
    .{"media_handler_sha256", "e40c1f45b7a314c4c71e481c0dc2d80d34a6ce80b69f50b2a73988c6158533be"},
    .{"svg_handler_sha256", "679fb0ddf86b0225ef270207776dad086006b9409861cb83d3e933b59260aa04"},
    .{"handler_factory_sha256", "d39f3a9af1f52bc351fe83ad94ad1fdd9e380e461d97d5178b9cf5d1f3f45fa7"},
    .{"service_wiring_sha256", "0e2da3fe702c5eab5590a331245be05c6fd5cc8321c528101295f81f4bfe8c21"},
    .{"wmf_common_sha256", "bed28c827a161a2861e3550d5c03d74a2ebe8cab16c808623ad66fd38e0a99eb"},
    .{"wmf_initialise_sha256", "fe7264349d97f158569ece6ea5c8a5be507d6d344f018aea84b25d0a1f1cd130"},
    .{"paged_tiff_manifest_sha256", "efb7202e2b197fd160daae4c0d956c2f59b06e8f4315586a04f5b0dd702e121b"},
    .{"timed_media_manifest_sha256", "3647c50813dac435030750cbc1805222bff5d5b4f797df03d5b3212bff8dffea"},
    .{"pdf_manifest_sha256", "4dc6cbcfb86ce40607fd7f3fcdbb491f05011c3b99616e297d7cda570cf46843"},
    .{"three_d_manifest_sha256", "b8f65b4564dd11c13427e92427479c013a1f7d2d314d4451a17197c9e033c0a3"},
    .{"timed_media_presets_sha256", "772087505e58bce76966aacf01031d596b63aff9d6b5b3872dfec0dab602096e"},
    .{"main_config_schema_sha256", "f7cd22d03eafd54a2b7f280a9b57c37636b60c8d73b8bbf41472a032955e6657"},
};
// The remaining V4 handler leaves match the reviewed WMF6 profile.
const wmf9_profile_strings = [_][2][]const u8{
    .{ "bitmap_handler_sha256", "f156fc84194b1785883743cf0a54f58b745a87426728fc3723c070c8f217c616" },
    .{ "imageinfo_api_sha256", "cd522eed6b7200e7ad54221001a450e92efe78a8432d465ea27fd1902c0b5c28" },
    .{ "linker_sha256", "bf65981cede2902e40ed37df89091a31bb07fc7d10b1cd94082dccb0ba539039" },
    .{ "file_sha256", "11bae91cb1b480042e769b2741cca84d47e6df6b74bf6ff0c869096b6eaec634" },
    .{ "service_wiring_sha256", "93ca7269f7087e980ab4c40f80dc7725efc6c60199e3875dbdd2d81d725c6be9" },
    .{ "wmf_common_sha256", "4be2acaef32c61edbb272f11f1983109f98f49eaa52d291b53c8aa14d5e21565" },
    .{ "wmf_initialise_sha256", "e21a0ae4b52052692b7803f92365c3c7f36f1ccd5a1e430d63d88041b0467989" },
    .{ "timed_media_manifest_sha256", "139b7ebad5cca1107b48d194b6efdb1e20aeb9ff797ed05887d613aecdb5bdcf" },
    .{ "timed_media_presets_sha256", "17a818ad1a39109ed913b60fe608d44a6006e4c874991cc878b8b3cd1156ffe3" },
    .{ "main_config_schema_sha256", "9eebbeb3c16264bb36b680272461df7a22c0af3a391fca32f9f87d1eea7d5f55" },
};
fn profileString(core: []const u8, wiki: []const u8, key: []const u8, historical: []const u8) []const u8 {
    if (equal(core, wmf9_core)) for (wmf9_profile_strings) |pair| {
        if (equal(key, pair[0])) return pair[1];
    };
    const dated_sql = SqlFileEdition.select(core, wiki) != null;
    if (SqlFileEdition.select(core, wiki) == .manx_wmf7) {
        if (equal(key, "file_sha256")) return "fd577578d66a1a11373631d9be513d6c6d6c21a4b1d71604b29136796193516c";
        if (equal(key, "main_config_schema_sha256")) return "f863d211b55d54812df8c59e459b8b8f6064d7aaed5823fb0dd96c2303624ab0";
        if (equal(key, "service_wiring_sha256")) return "f99ff3c9359cd9bac0982bbdad94f4424cdc6dc8efbb3612e198399bf758341b";
        if (equal(key, "wmf_common_sha256")) return "d2d10c1fcfa4d2119de6c8204fc22ca08f44bd4ef32f51b599ce113669fb6a32";
        if (equal(key, "wmf_initialise_sha256")) return "7e712b17fc468fdd6522cb12af4291341601f303d2bc5d3874c5ff1ec52e1b7d";
        // The other handler and configuration leaves match the reviewed Manx WMF6 profile.
        return profileString(gv_current_core, wiki, key, historical);
    }
    if (SqlFileEdition.select(core, wiki) == .manx and equal(key, "wmf_initialise_sha256"))
        return "9ba55e2a460262a584c37c5399372d9de3a7b0e12e1731313bcd9846ff8f0800";
    // GV and RW share the other verified config and handler bytes.
    // RW's 29 retained handler/API/extension leaves match the reviewed model.
    // Keep its actual NOC capture and exact complete registration tuple separate.
    if (SqlFileEdition.select(core, wiki) == .rwandan or SqlFileEdition.select(core, wiki) == .manx) {
        if (equal(key, "wmf_common_sha256")) return "ff7c3b173e23b949a6235e21e2f7958940a3a3b6eec0c12e43d23da00856c5a3";
        if (equal(key, "wmf_initialise_sha256")) return "3d3267e2f112364a4d2922aee868842756bfd0175b9c171fd61e1faff2f96fd4";
        if (equal(key, "timed_media_manifest_sha256")) return "0d2bbd9a1280af0737d120ebbab18e794683ec3ab36d22c22e81ecdf902dd6fc";
        if (equal(key, "timed_media_presets_sha256")) return "0576cdf9e81728d8980d2f841faeb27f37eab25307194d5c801f3bd94ee9b093";
    }
    // The complete Cherokee capture has separately authenticated current NOC
    // bytes; its handler leaves and disabled fMP4 registration match WMF6.
    if (SqlFileEdition.select(core, wiki) == .cherokee) {
        if (equal(key, "wmf_common_sha256")) return "ff7c3b173e23b949a6235e21e2f7958940a3a3b6eec0c12e43d23da00856c5a3";
        if (equal(key, "wmf_initialise_sha256")) return "4cfb479a505727cf091fa166bbfe973bc9dcc4d2fb5f08f6cef3dce8c34ac069";
        if (equal(key, "timed_media_manifest_sha256")) return "0d2bbd9a1280af0737d120ebbab18e794683ec3ab36d22c22e81ecdf902dd6fc";
        if (equal(key, "timed_media_presets_sha256")) return "0576cdf9e81728d8980d2f841faeb27f37eab25307194d5c801f3bd94ee9b093";
    }
    // Fijian's actual deployment differs from the ID reference. Geometry
    // leaves match; current NOC and disabled fMP4 registration retain new pins.
    if (SqlFileEdition.select(core, wiki) == .fijian) {
        if (equal(key, "wmf_common_sha256")) return "ff7c3b173e23b949a6235e21e2f7958940a3a3b6eec0c12e43d23da00856c5a3";
        if (equal(key, "wmf_initialise_sha256")) return "8caa27997faf3780e0a4e5968a7c11b79b9d497ddc39fab4eddffafea880dcb0";
        if (equal(key, "timed_media_manifest_sha256")) return "0d2bbd9a1280af0737d120ebbab18e794683ec3ab36d22c22e81ecdf902dd6fc";
        if (equal(key, "timed_media_presets_sha256")) return "0576cdf9e81728d8980d2f841faeb27f37eab25307194d5c801f3bd94ee9b093";
    }
    if (dated_sql and equal(key, "wmf_common_sha256")) return "b179a762c5869e55c251998201f07ffb6b1e4331adaa9b02340903a91630ad0b";
    if (dated_sql and equal(key, "wmf_initialise_sha256")) return "39e50380e08c90c98551aed4002aaa49eebe26b2cc0a012a30258fa9c267868e";
    // The remaining handler and config-schema bytes match the reviewed WMF6 model.
    if (equal(core, it_current_core) or dated_sql or equal(core, wmf9_core)) for (it_current_profile_strings) |pair| {
        if (equal(key, pair[0])) return pair[1];
    };
    return historical;
}
const media_extensions = [_][2][]const u8{
    .{"PagedTiffHandler", "053e6a37f77c35fb19a7adb699fdc87af137cc41"},
    .{"TimedMediaHandler", "2d3ee29044041c34a456981b50ad53e87bc12c6a"},
    .{"PDF Handler", "23541e678a77dae376ab9a4693fc6c624d8103ff"},
    .{"3D", "59f36a91e568500d404a01feef4290dafa008002"},
};
pub const generator_sha256 = "445969d476e9e7d5cfa725b74900b3e80b950cfb85eed9a70d3ed7afe85fb2a3";


const HandlerFamily = struct { mime: []const u8, handler_class: []const u8, mediatype: []const u8 };
const handler_families = [_]HandlerFamily{
    .{ .mime = "image/svg+xml", .handler_class = "MediaWiki\\Media\\SvgHandler", .mediatype = "DRAWING" },
    .{ .mime = "image/svg", .handler_class = "MediaWiki\\Media\\SvgHandler", .mediatype = "DRAWING" },
    .{ .mime = "image/jpeg", .handler_class = "MediaWiki\\Media\\JpegHandler", .mediatype = "BITMAP" },
    .{ .mime = "image/png", .handler_class = "MediaWiki\\Media\\PNGHandler", .mediatype = "BITMAP" },
    .{ .mime = "image/tiff", .handler_class = "MediaWiki\\Extension\\PagedTiffHandler\\PagedTiffHandler", .mediatype = "BITMAP" },
};
fn handlerFamily(mime: []const u8) ?HandlerFamily {
    for (handler_families) |family| if (equal(mime, family.mime)) return family;
    return null;
}

const gif_handler: HandlerFamily = .{ .mime = "image/gif", .handler_class = "MediaWiki\\Media\\GIFHandler", .mediatype = "BITMAP" };
const webp_handler: HandlerFamily = .{ .mime = "image/webp", .handler_class = "MediaWiki\\Media\\WebPHandler", .mediatype = "BITMAP" };
fn webpProfile(value: Value) bool {
    return value == .object and (if (value.object.get("kind")) |kind| kind == .string and equal(kind.string, "wikimedia-imagehandler-v5") else false);
}
fn gifProfile(value: Value) bool {
    return webpProfile(value) or (value == .object and (if (value.object.get("kind")) |kind| kind == .string and equal(kind.string, "wikimedia-imagehandler-v4") else false));
}
const wmf4_media_extensions = [_][2][]const u8{
    .{"PagedTiffHandler", "39dc5f487287a6921e3ba8ca6affdd6412ac1870"},
    .{"TimedMediaHandler", "740f9aee79a2ed80dee5957cd6b9cbe9d0fc6fad"},
    .{"PDF Handler", "6c890ba5064565386a35082e16c0d511b789ac6b"},
    .{"3D", "43498dc2d52c37d98294e4bbf73a0e8a70bd1aea"},
};
fn mediaRevision(core: []const u8, name: []const u8, prior: []const u8) []const u8 {
    if (wmf4Epoch(core)) for (wmf4_media_extensions) |pair| {
        if (equal(name, pair[0])) return pair[1];
    };
    return if (registrationEpoch(core) and equal(name, "TimedMediaHandler")) registration_tmh else prior;
}
// Keep complete reviewed sets, not independently interchangeable revisions.
fn mediaVariant(core: []const u8) ?[media_extensions.len][]const u8 {
    if (equal(core, wmf9_core)) return .{
        "b7feb19666d7450a6dfff853c4db4afc05ae6a31",
        "764a8d93cdc17a6160eae848157fd04a87e5b04f",
        "d174188e3e39a810523aefbde2f8d5471392764a",
        "490b98a87a5c90d04582940ae15aad35f20b07aa",
    };
    if (equal(core, gv_wmf7_core)) return .{
        "0dd1254beafb560f2cd76923c1997fb7d4aacda8",
        "e30fc6b6da03fa742c3c684b99b361113ebd26bf",
        "b4aaf959b1ab5dfd12f3ba885bb5e5e04e809629",
        "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488",
    };
    if (equal(core, gv_current_core) or equal(core, rw_current_core) or equal(core, fj_current_core) or equal(core, chr_current_core)) return .{
        "0dd1254beafb560f2cd76923c1997fb7d4aacda8", "f0249d3edd22bc57468000a39959d2dfc959dc4e",
        "0ee572467a13edd54af80ab38fed86d71cab6ebf", "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488",
    };
    if (equal(core, el_selected_jpeg_core)) return .{
        "0dd1254beafb560f2cd76923c1997fb7d4aacda8", "6f471e674841edee9a8280bdda42a6dbb83cd82c",
        "0ee572467a13edd54af80ab38fed86d71cab6ebf", "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488",
    };
    if (equal(core, selected_jpeg_core) or equal(core, gom_current_core)) return .{
        "0dd1254beafb560f2cd76923c1997fb7d4aacda8",
        "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc",
        "0ee572467a13edd54af80ab38fed86d71cab6ebf",
        "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488",
    };
    if (equal(core, wmf5_rollout_core) or equal(core, wmf5_imageinfo_core) or equal(core, d191_core) or equal(core, "992ad5e3679f848254828e823860ba8b3ad3b39b") or equal(core, "6c5fe215cf45da0b1448e7ece41bde087e7ef4e2") or equal(core, "f03f1fdaa2d112807b6ce63170eb50e86de615bd") or equal(core, "6e76237de1cf29c08427d191f110a2c38c2b4cf9")) return .{
        "b7208776bccdcbbfa4252f67f3e924b79b6587b9", "7755b61c361899ff83792940cf1eb20923a69bba",
        "6c890ba5064565386a35082e16c0d511b789ac6b", "43498dc2d52c37d98294e4bbf73a0e8a70bd1aea",
    };
    if (equal(core, "bfe24921d500b20f2938fb8fe2a09cf5cac80161")) return .{
        "39dc5f487287a6921e3ba8ca6affdd6412ac1870", "a27dbe9cdf6eb97e0e3fb9e8bc762a66b2d7b663",
        "6c890ba5064565386a35082e16c0d511b789ac6b", "43498dc2d52c37d98294e4bbf73a0e8a70bd1aea",
    };
    return null;
}
fn mediaSetAccepted(core: []const u8, actual: [media_extensions.len][]const u8) bool {
    if (equal(core, it_current_core)) {
        const selected = [_][]const u8{ "0dd1254beafb560f2cd76923c1997fb7d4aacda8", "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc", "0ee572467a13edd54af80ab38fed86d71cab6ebf", "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488" };
        for (selected, actual) |expected, revision| if (!equal(expected, revision)) return false;
        return true;
    }
    // This newly observed epoch proves one complete set, not the older WMF set.
    if (equal(core, wmf9_core) or equal(core, gv_wmf7_core) or equal(core, gv_current_core) or equal(core, rw_current_core) or equal(core, chr_current_core) or equal(core, fj_current_core) or equal(core, el_selected_jpeg_core) or equal(core, selected_jpeg_core) or equal(core, gom_current_core) or equal(core, d191_core) or equal(core, wmf5_imageinfo_core) or equal(core, wmf5_rollout_core)) {
        for (mediaVariant(core).?, actual) |expected, revision| if (!equal(expected, revision)) return false;
        return true;
    }
    var original = true;
    for (media_extensions, actual) |pair, revision| {
        if (!equal(revision, mediaRevision(core, pair[0], pair[1]))) original = false;
    }
    if (original) return true;
    const variant = mediaVariant(core) orelse return false;
    for (variant, actual) |expected, revision| if (!equal(expected, revision)) return false;
    return true;
}
fn mediaProfileSet(value: Value) ![media_extensions.len][]const u8 {
    if (value != .object or value.object.count() != media_extensions.len) return invalid;
    var revisions: [media_extensions.len][]const u8 = undefined;
    for (media_extensions, 0..) |pair, i| revisions[i] = try string(value, pair[0]);
    return revisions;
}
fn d191Profile(core: []const u8, value: Value) bool {
    if (!equal(core, selected_jpeg_core) and !equal(core, d191_core) and !equal(core, wmf5_imageinfo_core) and !equal(core, wmf5_rollout_core)) return true;
    if (value != .object) return false;
    const kind = value.object.get("kind") orelse return false;
    return kind == .string and equal(kind.string, "wikimedia-imagehandler-v4");
}
fn vietnameseDefaults(value: Value, core: []const u8) bool {
    if (!equal(core, current_core) or value != .object or !gifProfile(value) or webpProfile(value)) return false;
    const selected = value.object.get("selected_defaults_sha256") orelse return false;
    const observed = value.object.get("observed_defaults_response_sha256") orelse return false;
    return selected == .string and observed == .string and equal(selected.string, vi_selected_defaults) and equal(observed.string, vi_observed_defaults);
}
fn profile(value: Value, site_bytes: []const u8, core: []const u8, wiki: []const u8, binding: ?OrdinaryImageInfoDefaults) !void {
    if (!d191Profile(core, value)) return invalid;
    const gom = gomCurrent(core, wiki);
    const dated_sql = SqlFileEdition.select(core, wiki) != null;
    if (equal(core, gom_current_core) and !gom and !dated_sql) return invalid;
    if (equal(core, gv_wmf7_core) and !dated_sql) return invalid;
    if (gom and !equal(try string(value, "observed_gom_dispatch_sha256"), "ce5410427992c40ddd6a05d9cfd72ac0045561d05070eceeb23f51e2c349104c")) return invalid;
    const gif = gifProfile(value);
    const webp = webpProfile(value);
    if (equal(core, it_current_core) and !webp) return invalid;
    if ((dated_sql or equal(core, wmf9_core)) and (!gif or webp)) return invalid;
    if (equal(core, wmf5_imageinfo_core) != (binding != null)) return invalid;
    if (binding) |bound| {
        if (!equal(try string(value, "selected_defaults_sha256"), bound.selected) or
            !equal(try string(value, "observed_defaults_response_sha256"), bound.observed)) return invalid;
    }
    if (value != .object or value.object.count() != profile_strings.len + 3 + @as(usize, if (binding != null or vietnameseDefaults(value, core)) 2 else 0) + @as(usize, if (gif) 2 else 0) + @as(usize, if (webp) 2 else 0) + @as(usize, if (gom) 1 else 0)) return invalid;
    for (profile_strings) |pair| {
        const expected = if (webp and equal(pair[0], "kind")) "wikimedia-imagehandler-v5" else if (gif and equal(pair[0], "kind")) "wikimedia-imagehandler-v4" else profileString(core, wiki, pair[0], pair[1]);
        if (!equal(try string(value, pair[0]), expected)) return invalid;
    }
    if (gif and (!equal(try string(value, "gif_handler_sha256"), "f9ba4542bcbfbcdaee7db0c99a463b3f97e9e1e82b0e11adcae927c6638dbf52") or
        !equal(try string(value, "main_config_schema_sha256"), profileString(core, wiki, "main_config_schema_sha256", "cf37b0e27b01de513fa9ac81bb4424f48c9892107543a0697622c677c7a1de52")))) return invalid;
    if (webp and (!equal(try string(value, "webp_handler_core_revision"), if (equal(core, it_current_core)) it_current_core else current_core) or
        !equal(try string(value, "webp_handler_sha256"), "4a3fa93de539a2a13ce9cc9475af5e3e45037a5a576cac2df21139120593fe5a"))) return invalid;
    const families = try field(value, "handler_families");
    const family_count = if (gom) 4 else handler_families.len + @as(usize, if (gif) 1 else 0) + @as(usize, if (webp) 1 else 0);
    if (families != .object or families.object.count() != family_count) return invalid;
    for (handler_families) |family| {
        if (gom and equal(family.mime, "image/tiff")) continue;
        const item = try field(families, family.mime);
        if (item != .object or item.object.count() != 2 or
            !equal(try string(item, "handler_class"), family.handler_class) or
            !equal(try string(item, "mediatype"), family.mediatype)) return invalid;
    }
    if (gif and !gom) {
        const item = try field(families, gif_handler.mime);
        if (item != .object or item.object.count() != 2 or
            !equal(try string(item, "handler_class"), gif_handler.handler_class) or
            !equal(try string(item, "mediatype"), gif_handler.mediatype)) return invalid;
    }
    if (webp) {
        const item = try field(families, webp_handler.mime);
        if (item != .object or item.object.count() != 2 or
            !equal(try string(item, "handler_class"), webp_handler.handler_class) or
            !equal(try string(item, "mediatype"), webp_handler.mediatype)) return invalid;
    }
    const extensions = try field(value, "media_extensions");
    if (!mediaSetAccepted(core, try mediaProfileSet(extensions))) return invalid;
    if (!digestMatches(site_bytes, try string(value, "site_raw_sha256"))) return invalid;
}
fn deployedJpegProfile(value: Value, site: []const u8, catalogue: bool, core: []const u8, sources: []const u8) !void {
    if (value != .object or value.object.count() != 6 or
        !equal(try string(value, "kind"), "wikimedia-imagehandler-v4") or
        !equal(try string(value, "site_family"), "wikimedia-wiktionary") or
        !equal(try string(value, "deployed_jpeg_sources_sha256"), sources) or
        !digestMatches(site, try string(value, "site_raw_sha256"))) return invalid;
    const handlers = try field(value, "handler_families");
    if (handlers != .object or handlers.object.count() != @as(usize, if (catalogue) 5 else 1)) return invalid;
    for ([_]HandlerFamily{ handlerFamily("image/jpeg").?, handlerFamily("image/png").?,
        handlerFamily("image/svg").?, handlerFamily("image/svg+xml").?, gif_handler }, 0..) |family, index| {
        if (!catalogue and index != 0) break;
        const item = try field(handlers, family.mime);
        if (item != .object or item.object.count() != 2 or
            !equal(try string(item, "handler_class"), family.handler_class) or
            !equal(try string(item, "mediatype"), family.mediatype)) return invalid;
    }
    const extensions = try mediaProfileSet(try field(value, "media_extensions"));
    if (!mediaSetAccepted(core, extensions)) return invalid;
}
fn mediaRegistration(query: Value, expected: ?[media_extensions.len][]const u8) ![media_extensions.len][]const u8 {
    const core = try string(try field(query, "general"), "git-hash");
    return mediaRegistrationForCore(query, expected, core);
}

fn mediaRegistrationForCore(query: Value, expected: ?[media_extensions.len][]const u8, core: []const u8) ![media_extensions.len][]const u8 {
    const extensions = try field(query, "extensions");
    if (extensions != .array or extensions.array.items.len > 1024) return invalid;
    var seen: [media_extensions.len]bool = @splat(false);
    var revisions: [media_extensions.len][]const u8 = undefined;
    for (extensions.array.items) |item| {
        if (item != .object) return invalid;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string or !equal(kind.string, "media")) continue;
        const name = try string(item, "name"); const revision = try string(item, "vcs-version");
        var found = false;
        for (media_extensions, 0..) |pair, i| if (equal(name, pair[0])) {
            if (seen[i]) return invalid;
            if (expected) |set| if (!equal(revision, set[i])) return invalid;
            revisions[i] = revision;
            seen[i] = true; found = true; break;
        };
        if (!found) return invalid;
    }
    for (seen) |present| if (!present) return invalid;
    if (!mediaSetAccepted(core, revisions)) return invalid;
    return revisions;
}

fn observedUrlBase(value: Value) ?[]const u8 {
    if (value != .string or !std.mem.startsWith(u8, value.string, "https://")) return null;
    const url = value.string;
    for (url) |byte| if (byte <= 32 or byte == 127 or byte == '#' or byte == '\\') return null;
    const base = url[0 .. (std.mem.indexOfScalar(u8, url, '?') orelse url.len)];
    const slash = std.mem.indexOfScalarPos(u8, base, 8, '/') orelse return null;
    if (slash == 8 or slash + 1 == base.len or std.mem.indexOfAny(u8, base[8..slash], "@:") != null) return null;
    return base;
}
fn observedSvgWidth(info: Value, mime: []const u8, mediatype: []const u8, width: u32, height: u32) ?u32 {
    const observed = svgThumbnailObservedWidth(info, mime, mediatype, width, height) orelse return null;
    return if (observed > width) observed else null;
}

fn svgThumbnailObservedWidth(info: Value, mime: []const u8, mediatype: []const u8, width: u32, height: u32) ?u32 {
    if ((!equal(mime, "image/svg+xml") and !equal(mime, "image/svg")) or !equal(mediatype, "DRAWING") or
        width == 0 or height == 0 or info != .object or hasHidden(info) or info.object.contains("thumberror")) return null;
    const observed_value = info.object.get("thumbwidth") orelse return null;
    const observed_height_value = info.object.get("thumbheight") orelse return null;
    if (observed_value != .integer or observed_height_value != .integer) return null;
    const observed = std.math.cast(u32, observed_value.integer) orelse return null;
    const observed_height = std.math.cast(u32, observed_height_value.integer) orelse return null;
    if (observed == 0 or observed_height == 0 or
        (@as(u64, height) * observed + width / 2) / width != observed_height) return null;
    const attributes = info.object.get("thumbattribs") orelse return null;
    if (attributes != .object) return null;
    const attribute_width = attributes.object.get("width") orelse return null;
    const attribute_height = attributes.object.get("height") orelse return null;
    if (attribute_width != .integer or attribute_height != .integer or
        attribute_width.integer != observed or attribute_height.integer != observed_height) return null;
    const original = observedUrlBase(info.object.get("url") orelse return null) orelse return null;
    const thumbnail = observedUrlBase(info.object.get("thumburl") orelse return null) orelse return null;
    if (equal(original, thumbnail)) return null;
    return observed;
}

fn nonempty(value: Value) bool {
    return switch (value) {
        .null => false, .bool => value.bool, .integer => value.integer != 0,
        .float => value.float != 0, .number_string => true,
        .string => value.string.len != 0, .array => value.array.items.len != 0,
        .object => value.object.count() != 0,
    };
}
fn hasHidden(value: Value) bool {
    if (value != .object) return true;
    return value.object.contains("filehidden") or value.object.contains("suppressed") or value.object.contains("filemissing");
}

const MetadataFields = std.StringHashMapUnmanaged(Value);
fn metadataFields(a: A, value: Value) !MetadataFields {
    if (value != .array or value.array.items.len > 4096) return invalid;
    var result: MetadataFields = .empty;
    errdefer result.deinit(a);
    try result.ensureTotalCapacity(a, @intCast(value.array.items.len));
    for (value.array.items) |item| {
        if (item != .object or item.object.count() != 2) return invalid;
        const name = try string(item, "name");
        const body = try field(item, "value");
        const slot = try result.getOrPut(a, name);
        if (slot.found_existing) return invalid;
        slot.value_ptr.* = body;
    }
    return result;
}
// A returned nonempty metadata map is distinct from an omitted lean-query
// field. The selected f458 API preserves Orientation; absence in this map,
// or explicit normal orientation, proves zero handler rotation. This only
// authorizes Linker's logical no-upscale bound, not decoded image fidelity.
fn jpegUnrotatedMetadata(a: A, image: Value) A.Error!bool {
    const value = image.object.get("metadata") orelse return false;
    if (value != .array or value.array.items.len == 0) return false;
    var metadata = metadataFields(a, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer metadata.deinit(a);
    if (metadata.contains("errors")) return false;
    if (metadata.get("_error")) |legacy| {
        // ExifBitmapHandler explicitly retains this old compatible no-EXIF
        // map. Other errors and mixed error/orientation maps prove nothing.
        return metadata.count() == 1 and legacy == .string and equal(legacy.string, "0");
    }
    const orientation = metadata.get("Orientation") orelse return true;
    return orientation == .integer and orientation.integer == 1;
}

// Only explicit static f458 API metadata enters the WebP geometry profile.
// Pixel decoding, animated frames and unobserved epochs remain unproved.
fn staticWebPAxes(a: A, image: Value, width: u32, height: u32) !void {
    return staticWebPAxesIn(a, image, width, height, false);
}

fn staticWebPAxesIn(a: A, image: Value, width: u32, height: u32, allow_simple: bool) !void {
    if (image != .object or width == 0 or height == 0) return invalid;
    for ([_][]const u8{ "thumberror", "filehidden", "suppressed", "filemissing" }) |name|
        if (image.object.contains(name)) return invalid;
    var metadata = try metadataFields(a, try field(image, "metadata"));
    defer metadata.deinit(a);
    const allowed = [_][]const u8{ "compression", "animated", "transparency", "width", "height", "bits", "media-metadata", "metadata" };
    var keys = metadata.keyIterator();
    while (keys.next()) |key| {
        var known = false;
        for (allowed) |name| if (equal(key.*, name)) { known = true; break; };
        if (!known) return invalid;
    }
    const compression = metadata.get("compression") orelse return invalid;
    if (compression != .string or (!equal(compression.string, "lossy") and !equal(compression.string, "lossless"))) return invalid;
    if (metadata.get("animated")) |animated| {
        if (animated != .bool or animated.bool) return invalid;
    } else if (!allow_simple) return invalid;
    try metadataInteger(metadata, "width", width);
    try metadataInteger(metadata, "height", height);
    if (metadata.get("transparency")) |value| if (value != .bool) return invalid;
    if (metadata.contains("bits")) try metadataInteger(metadata, "bits", 8);
    var version = try metadataFields(a, metadata.get("metadata") orelse return invalid);
    defer version.deinit(a);
    const number = version.get("_MW_WEBP_VERSION") orelse return invalid;
    if (version.count() != 1 or number != .integer or (number.integer != 2 and number.integer != 3)) return invalid;
    if (!metadata.contains("animated")) {
        const maximum: u32 = if (equal(compression.string, "lossy")) 16383 else 16384;
        // WebPHandler::extractMetadataFromChunks adds bits=8 on v3. The
        // required members above plus the exact count exclude VP8X fields.
        if (number.integer == 2) {
            if (metadata.count() != 4) return invalid;
        } else if (metadata.count() != 5 or !metadata.contains("bits")) return invalid;
        if (width > maximum or height > maximum) return invalid;
    }
    // The selected handler omits this field when both EXIF and XMP are absent.
    // Required static/version/axes evidence above remains mandatory.
    const media_value = metadata.get("media-metadata") orelse return;
    var media = try metadataFields(a, media_value);
    defer media.deinit(a);
    for ([_][]const u8{ "_error", "error", "errors", "warnings" }) |name| if (media.contains(name)) return invalid;
    if (media.contains("Orientation")) try metadataInteger(media, "Orientation", 1);
}

fn metadataInteger(fields: MetadataFields, name: []const u8, expected: u32) !void {
    const value = fields.get(name) orelse return invalid;
    if (value != .integer or value.integer != expected) return invalid;
}
// This is the selected handler's single-page metadata grammar, not a filename
// or MIME-derived assumption about decoded pixels or arbitrary TIFF pages.
fn tiffPageAxes(a: A, image: Value, width: u32, height: u32, decimal_axes: bool) !void {
    return tiffPageAxesIn(a, image, width, height, decimal_axes, false);
}
fn tiffPageAxesIn(a: A, image: Value, width: u32, height: u32, decimal_axes: bool, decimal_page: bool) !void {
    if (try positive(image, "pagecount") != 1) return invalid;
    var metadata = try metadataFields(a, try field(image, "metadata"));
    defer metadata.deinit(a);
    if (metadata.contains("errors") or metadata.contains("_error")) return invalid;
    const version = metadata.get("TIFF_METADATA_VERSION") orelse return invalid;
    if (version != .string or !equal(version.string, "1.4")) return invalid;
    for ([_][]const u8{ "page_count", "first_page", "last_page" }) |name| try metadataInteger(metadata, name, 1);
    const pages = metadata.get("page_data") orelse return invalid;
    if (pages != .array or pages.array.items.len != 1) return invalid;
    const item = pages.array.items[0];
    if (item != .object or item.object.count() != 2) return invalid;
    const key = try field(item, "name");
    const is_first = switch (key) {
        .integer => key.integer == 1,
        .string => equal(key.string, "1"),
        else => false,
    };
    if (!is_first) return invalid;
    var page = try metadataFields(a, try field(item, "value"));
    defer page.deinit(a);
    const page_number = page.get("page") orelse return invalid;
    if (decimal_page and page_number == .string) {
        // PagedTiffImage stores page properties as text. Only the exact
        // first-page spelling is admitted; counts/version remain integers.
        if (!equal(page_number.string, "1")) return invalid;
    } else try metadataInteger(page, "page", 1);
    for ([_]struct { name: []const u8, expected: u32 }{
        .{ .name = "width", .expected = width }, .{ .name = "height", .expected = height },
    }) |axis| {
        const value = page.get(axis.name) orelse return invalid;
        if (decimal_axes and value == .string) {
            // PagedTiffImage serializes dimensions as canonical decimal text.
            // Page/version/count fields retain their existing strict grammar.
            const text = value.string;
            if (text.len == 0 or text.len > 10 or text[0] == '0') return invalid;
            for (text) |digit| if (digit < '0' or digit > '9') return invalid;
            const number = std.fmt.parseInt(u32, text, 10) catch return invalid;
            if (number != axis.expected) return invalid;
        } else try metadataInteger(page, axis.name, axis.expected);
    }
}

fn tiffDefaultPageAxes(a: A, image: Value, width: u32, height: u32) !void {
    const count = try positive(image, "pagecount");
    if (count <= 1 or count > 65535) return invalid;
    var metadata = try metadataFields(a, try field(image, "metadata"));
    defer metadata.deinit(a);
    if (metadata.contains("errors") or metadata.contains("_error")) return invalid;
    const version = metadata.get("TIFF_METADATA_VERSION") orelse return invalid;
    if (version != .string or !equal(version.string, "1.4")) return invalid;
    try metadataInteger(metadata, "page_count", count);
    try metadataInteger(metadata, "first_page", 1);
    try metadataInteger(metadata, "last_page", count);
    const pages = metadata.get("page_data") orelse return invalid;
    if (pages != .array or pages.array.items.len != count) return invalid;
    for (pages.array.items, 0..) |item, index| {
        if (item != .object or item.object.count() != 2) return invalid;
        const number: u32 = @intCast(index + 1);
        const key = try field(item, "name");
        var number_buffer: [10]u8 = undefined;
        const number_text = try std.fmt.bufPrint(&number_buffer, "{d}", .{number});
        if (!(switch (key) {
            .integer => key.integer == number,
            .string => equal(key.string, number_text),
            else => false,
        })) return invalid;
        var page = try metadataFields(a, try field(item, "value"));
        defer page.deinit(a);
        try metadataInteger(page, "page", number);
        for ([_]struct { name: []const u8, expected: u32 }{
            .{ .name = "width", .expected = width }, .{ .name = "height", .expected = height },
        }) |axis| {
            const value = page.get(axis.name) orelse return invalid;
            const actual: u32 = switch (value) {
                .integer => std.math.cast(u32, value.integer) orelse return invalid,
                .string => blk: {
                    if (value.string.len == 0 or value.string.len > 10 or value.string[0] == '0') return invalid;
                    for (value.string) |digit| if (digit < '0' or digit > '9') return invalid;
                    break :blk std.fmt.parseInt(u32, value.string, 10) catch return invalid;
                },
                else => return invalid,
            };
            if (actual == 0 or (number == 1 and actual != axis.expected)) return invalid;
        }
    }
}

pub const stream_schema = "wikidict.figure-sizing-files.stream.v1";
const raw_stream_schema = "wikidict.figure-sizing-raw.stream.v1";
pub const stream_header_limit = 2 * 1024 * 1024;
pub const packed_projection_limit: u64 = 8 * 1024 * 1024 * 1024;
const stream_fact_limit = 64 * 1024;
const stream_batch_limit = 16 * 1024 * 1024;
const raw_batch_retained_limit = 4 * 1024 * 1024;

const StreamHeader = struct {
    schema: []const u8,
    wiki: []const u8,
    content_language: []const u8,
    core_revision: []const u8,
    namespace_registry_sha256: []const u8,
    raw_sha256: []const u8,
    generator_sha256: []const u8,
    source_profile: Value,
    records_count: u64,
    base_batches: u64,
    observed_batches: u64,
    raw_bytes: u64,
};
const RawStreamHeader = struct {
    schema: []const u8,
    wiki: []const u8,
    core_revision: []const u8,
    namespace_registry_sha256: []const u8,
    base_batches: u64,
    observed_batches: u64,
    records_count: u64,
};

// The caller supplies an already held file (or a test slice), including its
// exact size. Bytes are hashed once as read, with bounded line allocations.
fn validateFileSource(a: A, doc: anytype, records_count: u64, batch_count: u64, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource, contract: bool, epochs: bool) !?[]const u8 {
    const registration = try std.json.parseFromSliceLeaky(Value, a, site, .{ .allocate = .alloc_always });
    const ns_digest = std.fmt.bytesToHex(ns.source_sha256, .lower);
    const source_core = defaults.core orelse return invalid;
    const binding = if (equal(doc.core_revision, wmf5_imageinfo_core)) ordinaryImageInfoDefaults(ns.wiki) orelse return invalid else null;
    const current = equal(doc.core_revision, wmf5_rollout_core);
    const el_jpeg = equal(doc.core_revision, el_selected_jpeg_core);
    const current_jpeg = equal(doc.core_revision, selected_jpeg_core) or el_jpeg;
    // Yiddish selected Book defaults can share the Italian deployment core.
    // A zero-fact Yiddish registry still follows the ordinary exact site checks.
    const yi_empty = records_count == 0 and equal(ns.wiki, "yiwiktionary") and
        equal(doc.core_revision, namespaces.Registry.yi_current_figure_core);
    const it_current = equal(doc.core_revision, it_current_core) and !yi_empty;
    var current_scope: ImageInfoScope = .ordinary;
    const gom_current = gomCurrent(doc.core_revision, ns.wiki);
    const sql_edition = SqlFileEdition.select(doc.core_revision, ns.wiki);
    if (equal(doc.core_revision, gom_current_core) and !gom_current and sql_edition == null) return invalid;
    // The producer checks complete SQL coverage. Replay only this deployment's
    // ordinary v6 batches and require the same authenticated defaults revision.
    const wmf9 = equal(doc.core_revision, wmf9_core);
    if (wmf9) {
        const digest = defaults.sha256 orelse return invalid;
        if (!contract or !epochs or (!equal(ns.dump_date, "20261001") and !equal(ns.dump_date, "20261201")) or !equal(source_core, wmf9_core)) return invalid;
        if (records_count == 0) {
            if (!digestMatches(site, &std.fmt.bytesToHex(digest, .lower))) return invalid;
        } else if (batch_count == 0 or !gifProfile(doc.source_profile) or webpProfile(doc.source_profile)) return invalid;
        current_scope = .wmf9_sql;
    }
    if (sql_edition) |edition| {
        const digest = defaults.sha256 orelse return invalid;
        if (edition == .manx_wmf7 and !digestMatches(site, "17e92f191ee266068b0868b7bd96849404c699ac7722ff3f5aaaa6ced95ff670")) return invalid;
        if (!contract or !epochs or records_count != edition.titleCount() or batch_count == 0 or
            !equal(source_core, edition.coreRevision()) or !edition.defaultsMatch(ns, digest) or
            !gifProfile(doc.source_profile) or webpProfile(doc.source_profile)) return invalid;
        current_scope = .dated_sql;
    }
    if (gom_current) {
        const digest = defaults.sha256 orelse return invalid;
        if (!contract or !epochs or records_count != 130 or batch_count != gom_responses.len or
            !equal(doc.raw_sha256, gom_raw_sha) or !digestMatches(site, gom_responses[0].sha) or
            !equal(source_core, gom_current_core) or !ns.isCurrentGomFigureDefaults(digest) or
            !gifProfile(doc.source_profile) or webpProfile(doc.source_profile)) return invalid;
        current_scope = .gom_current;
    }
    if (it_current) {
        const digest = defaults.sha256 orelse return invalid;
        if (!contract or !epochs or records_count == 0 or batch_count == 0 or
            !equal(source_core, it_current_core) or !ns.isCurrentItFigureDefaults(digest)) return invalid;
        current_scope = .it_current;
    }
    if (el_jpeg) {
        const expected = selectedJpegFiles(ns.wiki, site) orelse return invalid;
        if (!contract or !epochs or records_count != expected.len or batch_count != 1 or
            !elSelectedJpegDefaults(ns, defaults)) return invalid;
        current_scope = .selected_jpeg;
    } else if (current_jpeg) {
        const digest = defaults.sha256 orelse return invalid;
        if (!contract or !epochs or !equal(source_core, selected_jpeg_core)) return invalid;
        if (ns.isSelectedJpegFigureDefaults(digest)) {
            if (records_count != 1 or batch_count != 1) return invalid;
            current_scope = .selected_jpeg;
        } else if (ns.isCurrentSdFigureDefaults(digest) and selectedSdJpeg(site) != null) {
            if (!sdCatalogue(doc.raw_sha256, records_count, batch_count) and
                (records_count != batch_count or (records_count != 1 and records_count != 2))) return invalid;
            current_scope = .sd_current_jpeg;
        } else return invalid;
    }
    if (current) {
        if (!contract or !epochs or records_count == 0 or !equal(source_core, wmf5_rollout_core)) return invalid;
        const digest = defaults.sha256 orelse return invalid;
        if (ns.isCurrentMonFigureDefaults(digest)) {
            current_scope = .mon_current;
        } else if (ns.isCurrentSqlFigureDefaults(digest)) {
            if (!gifProfile(doc.source_profile) or webpProfile(doc.source_profile)) return invalid;
            current_scope = .sql_current;
        } else return invalid;
    }
    if (binding) |bound| {
        // The selected Book defaults and the independently captured ImageInfo
        // defaults belong to this edition and date. Neither supplies parser rules.
        const digest = defaults.sha256 orelse return invalid;
        if (!contract or !epochs or records_count == 0 or !equal(source_core, bound.core) or
            !equal(&std.fmt.bytesToHex(digest, .lower), bound.selected) or !equal(ns.dump_date, "20261001")) return invalid;
    } else if (!el_jpeg and !compatibleResponseCore(source_core, doc.core_revision, epochs)) return invalid;
    if (vietnameseDefaults(doc.source_profile, doc.core_revision)) {
        const digest = defaults.sha256 orelse return invalid;
        if (!contract or !epochs or records_count == 0 or !equal(source_core, accepted_core) or
            !equal(ns.wiki, "viwiktionary") or !equal(ns.content_language, "vi") or !equal(ns.dump_date, "20261001") or
            !equal(&std.fmt.bytesToHex(digest, .lower), vi_selected_defaults)) return invalid;
    }
    if (!equal(doc.wiki, ns.wiki) or !equal(doc.content_language, ns.content_language) or
        !lowerHex(doc.core_revision, 40) or
        !equal(doc.namespace_registry_sha256, &ns_digest) or (!contract and !fileGenerator(doc.generator_sha256)) or
        !lowerHex(doc.generator_sha256, 64)) return invalid;
    if (records_count == 0) {
        if (batch_count != 0 or doc.source_profile != .null) return invalid;
        const empty_query = try field(registration, "query");
        const empty_general = try field(empty_query, "general");
        if (!equal(try string(empty_general, "wikiid"), ns.wiki) or
            !equal(try string(empty_general, "lang"), ns.content_language) or
            !equal(try string(empty_general, "git-hash"), doc.core_revision)) return invalid;
        return null;
    }
    if ((binding == null and !current and !current_jpeg and !it_current and !gom_current and !wmf9 and sql_edition == null and !acceptedResponseCore(doc.core_revision, epochs)) or !d191Profile(source_core, doc.source_profile)) return invalid;
    if (current_scope == .sd_current_jpeg) {
        try deployedJpegProfile(doc.source_profile, site, sdCatalogue(doc.raw_sha256, records_count, batch_count), selected_jpeg_core, "9641bd2cfe64f9a0cef506a6a165b818dad212b000022d643aa9ac9480f620b7");
    } else if (el_jpeg) {
        try deployedJpegProfile(doc.source_profile, site, false, el_selected_jpeg_core, el_selected_jpeg_sources);
    } else try profile(doc.source_profile, site, doc.core_revision, ns.wiki, binding);
    if (webpProfile(doc.source_profile) and (!contract or !epochs)) return invalid;
    const gif = gifProfile(doc.source_profile);
    if ((equal(doc.core_revision, response_core) or registrationEpoch(doc.core_revision) or wmf4Epoch(doc.core_revision)) and !gif) return invalid;
    if (gif and (!(binding != null or current or current_jpeg or it_current or gom_current or wmf9 or sql_edition != null or equal(doc.core_revision, current_core) or (epochs and responseEpoch(doc.core_revision))) or (!contract and !svgOccurrenceGenerator(doc.generator_sha256) and
        !equal(doc.generator_sha256, "7bce7ec0bd0acdf6a9d726ed50c1e85a64bc089731d0347d048f1787003d4c0b")))) return invalid;
    const server = try officialServer(a, ns.wiki);
    const site_query = try generalWithEpoch(registration, ns.wiki, ns.content_language, server, doc.core_revision, epochs, current_scope);
    _ = try mediaRegistration(site_query, try mediaProfileSet(try field(doc.source_profile, "media_extensions")));
    if ((try timestamp(try string(registration, "curtimestamp"))).fraction.len != 0) return invalid;
    return server;
}

const ReplayHeader = struct { header: StreamHeader, contract: bool, streamed_v6: bool, encoded_records: bool, response_epochs: bool, decimal_tiff_axes: bool, default_tiff_page: bool, decimal_tiff_page: bool };
fn rawStreamHeaderShape(a: A, value: Value, encoded_permitted: bool) !Value {
    if (value != .object) return invalid;
    const encoding = value.object.get("record_encoding") orelse return value;
    if (!encoded_permitted or encoding != .string or !equal(encoding.string, raw_record_encoding)) return invalid;
    var shape: Value = .{ .object = .empty };
    var fields = value.object.iterator();
    while (fields.next()) |entry| {
        if (!equal(entry.key_ptr.*, "record_encoding"))
            try shape.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
    return shape;
}
fn readStreamHeaders(a: A, temp: A, projection: *StreamInput, raw: *StreamInput) !ReplayHeader {
    const header_bytes = (try projection.line(temp, stream_header_limit)) orelse return invalid;
    try preflight(header_bytes, false);
    // Value fields retain their parsed storage even when typed fields copy strings.
    const header_value = try std.json.parseFromSliceLeaky(Value, a, header_bytes, .{ .allocate = .alloc_always });
    for ([_][]const u8{ "records_count", "base_batches", "observed_batches", "raw_bytes" }) |name|
        if (!nonnegativeInteger(try field(header_value, name))) return invalid;
    const contract = try explicitReplayContract(header_value);
    const header = try std.json.parseFromValueLeaky(StreamHeader, a, try replayDocumentShape(a, header_value), .{ .allocate = .alloc_always });
    if ((equal(header.core_revision, el_selected_jpeg_core) or equal(header.core_revision, selected_jpeg_core) or equal(header.core_revision, wmf5_imageinfo_core) or equal(header.core_revision, wmf5_rollout_core)) and
        (!contract or !equal(try string(header_value, "replay_contract"), replay_contract_v6))) return invalid;
    if (equal(header.core_revision, wmf9_core) and (!contract or header.observed_batches != 0 or
        !equal(try string(header_value, "replay_contract"), replay_contract_v6))) return invalid;
    if (equal(header.core_revision, it_current_core) and (!contract or
        !equal(try string(header_value, "replay_contract"), replay_contract_v6) or
        header.records_count == 0 or header.base_batches == 0 or header.observed_batches != 0)) return invalid;
    const gom_current = gomCurrent(header.core_revision, header.wiki);
    const sql_edition = SqlFileEdition.select(header.core_revision, header.wiki);
    if (equal(header.core_revision, gom_current_core) and !gom_current and sql_edition == null) return invalid;
    if (gom_current and (!contract or
        !equal(try string(header_value, "replay_contract"), replay_contract_v6) or
        header.base_batches != gom_responses.len or header.observed_batches != 0)) return invalid;
    if (sql_edition) |edition| {
        if (!contract or !equal(try string(header_value, "replay_contract"), replay_contract_v6) or
            !edition.matchesHeader(header)) return invalid;
    }
    const count_u64 = std.math.add(u64, header.base_batches, header.observed_batches) catch return invalid;
    const max_requests = std.math.mul(u64, header.base_batches, 50) catch return invalid;
    // Counts are bounded by the authenticated physical inputs, not an
    // edition-size ceiling. Batch IDs remain the existing u32 wire field.
    if (!equal(header.schema, stream_schema) or (!contract and !streamGenerator(header.generator_sha256)) or
        !lowerHex(header.generator_sha256, 64) or
        header.raw_bytes != raw.size or header.records_count > projection.size or count_u64 > raw.size or
        count_u64 > std.math.maxInt(u32) or (header.records_count == 0 and count_u64 != 0) or
        header.base_batches > header.records_count or header.records_count > max_requests) return invalid;
    const raw_header_bytes = (try raw.line(temp, stream_header_limit)) orelse return invalid;
    try preflight(raw_header_bytes, false);
    const raw_header_value = try std.json.parseFromSliceLeaky(Value, temp, raw_header_bytes, .{});
    for ([_][]const u8{ "records_count", "base_batches", "observed_batches" }) |name|
        if (!nonnegativeInteger(try field(raw_header_value, name))) return invalid;
    const encoded_permitted = contract and (equal(try string(header_value, "replay_contract"), replay_contract_v2) or responseEpochContract(header_value));
    const raw_header = try std.json.parseFromValueLeaky(RawStreamHeader, temp,
        try rawStreamHeaderShape(temp, raw_header_value, encoded_permitted), .{ .allocate = .alloc_always });
    if (header.records_count > projection.size - (@as(u64, header_bytes.len) + 1) or
        count_u64 > raw.size - (@as(u64, raw_header_bytes.len) + 1)) return invalid;
    if (!equal(raw_header.schema, raw_stream_schema) or !equal(raw_header.wiki, header.wiki) or
        !equal(raw_header.core_revision, header.core_revision) or !equal(raw_header.namespace_registry_sha256, header.namespace_registry_sha256) or
        raw_header.base_batches != header.base_batches or raw_header.observed_batches != header.observed_batches or
        raw_header.records_count != header.records_count) return invalid;
    return .{ .header = header, .contract = contract, .streamed_v6 = contract and equal(try string(header_value, "replay_contract"), replay_contract_v6),
        .encoded_records = raw_header_value.object.contains("record_encoding"), .response_epochs = responseEpochContract(header_value),
        .decimal_tiff_axes = contract and (equal(try string(header_value, "replay_contract"), replay_contract_v4) or (equal(try string(header_value, "replay_contract"), replay_contract_v6) or equal(try string(header_value, "replay_contract"), replay_contract_v7))),
        .default_tiff_page = contract and (equal(try string(header_value, "replay_contract"), replay_contract_v6) or equal(try string(header_value, "replay_contract"), replay_contract_v7)),
        .decimal_tiff_page = contract and equal(try string(header_value, "replay_contract"), replay_contract_v7) };
}

pub const StreamInput = struct {
    context: *anyopaque,
    read_at: *const fn (*anyopaque, []u8, u64) anyerror!usize,
    size: u64,
    size_is_bound: bool = false,
    offset: u64 = 0,
    buffer: [65536]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    hash: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    digest: ?[32]u8 = null,

    // The physical offset includes read-ahead; report the next unread byte.
    pub fn diagnosticPosition(self: *const StreamInput) u64 {
        return self.offset -| @as(u64, @intCast(self.end -| self.start));
    }

    pub fn line(self: *StreamInput, a: A, limit: usize) !?[]u8 {
        if (self.digest != null) return null;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        while (true) {
            if (self.start == self.end) {
                const n = try self.read_at(self.context, &self.buffer, self.offset);
                if (n > self.buffer.len) return invalid;
                if (n == 0) {
                    if ((!self.size_is_bound and self.offset != self.size) or out.items.len != 0) return invalid;
                    var digest: [32]u8 = undefined;
                    self.hash.final(&digest);
                    self.digest = digest;
                    out.deinit(a);
                    return null;
                }
                self.offset = std.math.add(u64, self.offset, n) catch return invalid;
                if (self.offset > self.size) return invalid;
                self.hash.update(self.buffer[0..n]);
                self.start = 0;
                self.end = n;
            }
            const pending = self.buffer[self.start..self.end];
            const newline = std.mem.indexOfScalar(u8, pending, '\n');
            const take = newline orelse pending.len;
            if (take > limit -| out.items.len) return invalid;
            if (newline != null and take == limit -| out.items.len) return invalid;
            try out.appendSlice(a, pending[0..take]);
            self.start += take;
            if (newline != null) {
                self.start += 1;
                if (out.items.len == 0 or std.mem.indexOfScalar(u8, out.items, '\r') != null or
                    !std.unicode.utf8ValidateSlice(out.items)) return invalid;
                return try out.toOwnedSlice(a);
            }
        }
    }

    pub fn finish(self: *StreamInput, a: A) !void {
        if (try self.line(a, 0)) |extra| {
            a.free(extra);
            return invalid;
        }
    }
};

// Inspect presence before optional typed decoding: JSON null is not absence.
fn validateTiffCompanionField(value: Value, permitted: bool) !void {
    if (value != .object) return invalid;
    if (value.object.get("jpeg_metadata_only")) |selected| {
        if (!permitted or selected != .bool or !selected.bool or value.object.count() != 3 or
            !value.object.contains("requests") or !value.object.contains("response")) return invalid;
    }
    if (value.object.get("tiff_metadata_response")) |response| {
        if (!permitted or response != .string or response.string.len == 0 or response.string.len > max_response) return invalid;
    }
}

// All fields in this view borrow from the current batch scratch arena.
const TiffCompanion = struct {
    pages: std.StringHashMapUnmanaged(Value) = .empty,
    mappings: std.StringHashMapUnmanaged([]const u8) = .empty,
    used_pages: std.StringHashMapUnmanaged(void) = .empty,
    observed: Timestamp,
    requests: usize = 0,

    fn init(a: A, raw: []const u8, ns: *const namespaces.Registry, server: []const u8, core: []const u8, request_count: usize, epochs: bool, scope: ImageInfoScope, parent_media: [media_extensions.len][]const u8) !TiffCompanion {
        if (raw.len == 0) return invalid;
        try preflight(raw, false);
        const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
        const query = try generalWithEpoch(root, ns.wiki, ns.content_language, server, core, epochs, scope);
        _ = try mediaRegistration(query, parent_media);
        const observed = try timestamp(try string(root, "curtimestamp"));
        if (observed.fraction.len != 0) return invalid;
        for ([_][]const u8{ "interwiki", "converted" }) |name| {
            if (query.object.get(name)) |unsupported| if (nonempty(unsupported)) return invalid;
        }
        if (root.object.get("continue")) |continuation| {
            if (continuation != .object) return invalid;
            var entries = continuation.object.iterator();
            while (entries.next()) |entry| if (!equal(entry.key_ptr.*, "continue") and
                !equal(entry.key_ptr.*, "iicontinue") and !equal(entry.key_ptr.*, "iistart")) return invalid;
        }
        var result: TiffCompanion = .{ .observed = observed };
        for ([_][]const u8{ "normalized", "redirects" }) |name| {
            const rows = query.object.get(name) orelse continue;
            if (rows != .array) return invalid;
            for (rows.array.items) |row| {
                const from = try string(row, "from");
                const to = try string(row, "to");
                if (row.object.get("tofragment")) |fragment| if (nonempty(fragment)) return invalid;
                const slot = try result.mappings.getOrPut(a, from);
                if (slot.found_existing and !equal(slot.value_ptr.*, to)) return invalid;
                slot.value_ptr.* = to;
            }
        }
        const pages = try field(query, "pages");
        if (pages != .array or pages.array.items.len == 0 or pages.array.items.len > request_count) return invalid;
        for (pages.array.items) |page| {
            const title = try string(page, "title");
            const page_ns = try field(page, "ns");
            if (page_ns != .integer or page_ns.integer != 6 or hasHidden(page) or
                page.object.contains("invalid") or page.object.contains("interwiki")) return invalid;
            const repository = try string(page, "imagerepository");
            if (!equal(repository, "local") and !equal(repository, "shared")) return invalid;
            const info = try field(page, "imageinfo");
            if (info != .array or info.array.items.len != 1 or hasHidden(info.array.items[0])) return invalid;
            const image = info.array.items[0];
            if (!equal(try string(image, "mime"), "image/tiff") or !image.object.contains("metadata")) return invalid;
            const slot = try result.pages.getOrPut(a, title);
            if (slot.found_existing) return invalid;
            slot.value_ptr.* = page;
        }
        return result;
    }

    fn matchingInfo(self: *TiffCompanion, a: A, ns: *const namespaces.Registry, requested: []const u8, base_repository: []const u8, base: Value) !Value {
        if (!equal(try string(base, "mime"), "image/tiff") or base.object.contains("metadata")) return invalid;
        var current = requested;
        var seen: [50][]const u8 = undefined;
        var count: usize = 0;
        while (self.mappings.get(current)) |next| {
            if (equal(current, next)) break;
            if (count == seen.len) return invalid;
            for (seen[0..count]) |prior| if (equal(prior, current)) return invalid;
            seen[count] = current;
            count += 1;
            current = next;
        }
        const page = self.pages.get(current) orelse return invalid;
        if (!equal(try string(page, "imagerepository"), base_repository)) return invalid;
        const full = (try field(page, "imageinfo")).array.items[0];
        for ([_][]const u8{ "sha1", "timestamp", "mime", "mediatype" }) |name| {
            if (!equal(try string(full, name), try string(base, name))) return invalid;
        }
        for ([_][]const u8{ "width", "height", "size" }) |name| {
            const left = try field(full, name);
            const right = try field(base, name);
            if (left != .integer or right != .integer or left.integer != right.integer) return invalid;
        }
        const base_pages = base.object.get("pagecount");
        const full_pages = full.object.get("pagecount");
        if ((base_pages == null) != (full_pages == null)) return invalid;
        if (base_pages) |expected| {
            const actual = full_pages.?;
            if (expected != .integer or actual != .integer or expected.integer != actual.integer) return invalid;
        }
        if (!equal(try canonicalFile(a, ns, try string(full, "canonicaltitle")),
            try canonicalFile(a, ns, try string(base, "canonicaltitle"))) or
            !notAfter(try timestamp(try string(full, "timestamp")), self.observed)) return invalid;
        _ = try self.used_pages.getOrPut(a, current);
        self.requests += 1;
        return full;
    }

    fn finish(self: *const TiffCompanion) !void {
        if (self.requests == 0 or self.used_pages.count() != self.pages.count()) return invalid;
    }
};

const ArrayBatches = struct {
    streamed_v6: bool = false,
    scratch_reset_mode: std.heap.ArenaAllocator.ResetMode = .free_all,
    items: []const RawFileBatch,
    count: usize,
    cursor: usize = 0,
    fn next(self: *ArrayBatches, _: A) !RawFileBatch {
        if (self.cursor >= self.count) return invalid;
        defer self.cursor += 1;
        return self.items[self.cursor];
    }
    fn finish(self: *ArrayBatches) !void { if (self.cursor != self.count) return invalid; }
};
extern fn ZSTD_getFrameContentSize(src: [*]const u8, src_size: usize) u64;
extern fn ZSTD_getDictID_fromFrame(src: [*]const u8, src_size: usize) c_uint;
const EncodedRawRecord = struct {
    encoding: []const u8,
    raw_bytes: u64,
    raw_sha256: []const u8,
    data: []const u8,
};
fn rawStreamRecordValue(a: A, bytes: []const u8, encoded_permitted: bool) !Value {
    if (bytes.len >= stream_batch_limit) return invalid;
    try preflightFileBatches(bytes);
    const value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    if (!encoded_permitted or value != .object or !value.object.contains("encoding")) return value;
    if (!nonnegativeInteger(try field(value, "raw_bytes"))) return invalid;
    const envelope = std.json.parseFromValueLeaky(EncodedRawRecord, a, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid,
    };
    if (!equal(envelope.encoding, "zstd") or envelope.raw_bytes == 0 or envelope.raw_bytes > stream_batch_limit or
        !lowerHex(envelope.raw_sha256, 64)) return invalid;
    const compressed_len = std.base64.standard.Decoder.calcSizeForSlice(envelope.data) catch return invalid;
    if (compressed_len < 6 or compressed_len > stream_batch_limit) return invalid;
    const compressed = try a.alloc(u8, compressed_len);
    defer a.free(compressed);
    std.base64.standard.Decoder.decode(compressed, envelope.data) catch return invalid;
    if (ZSTD_getFrameContentSize(compressed.ptr, compressed.len) != envelope.raw_bytes or
        ZSTD_getDictID_fromFrame(compressed.ptr, compressed.len) != 0) return invalid;
    const decoded = dump_source.decompressZstdBytesAlloc(a, compressed, @intCast(envelope.raw_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid,
    };
    defer a.free(decoded);
    if (decoded.len != envelope.raw_bytes or !digestMatches(decoded, envelope.raw_sha256) or decoded.len < 2 or
        decoded[decoded.len - 1] != '\n' or std.mem.indexOfScalar(u8, decoded[0 .. decoded.len - 1], '\n') != null or
        std.mem.indexOfScalar(u8, decoded, '\r') != null) return invalid;
    const line = decoded[0 .. decoded.len - 1];
    if (std.mem.startsWith(u8, line, "\xef\xbb\xbf")) return invalid;
    try preflightFileBatches(line);
    // Copy the decoded strings before releasing the temporary frame buffers.
    return std.json.parseFromSliceLeaky(Value, a, line, .{ .allocate = .alloc_always });
}

const StreamBatches = struct {
    streamed_v6: bool = false,
    scratch_reset_mode: std.heap.ArenaAllocator.ResetMode = .free_all,
    input: *StreamInput,
    backing: A,
    count: usize,
    base_count: usize,
    raw_sha256: []const u8,
    allow_tiff_companion: bool = false,
    encoded_records: bool = false,
    it_inventory: bool = false,
    cursor: usize = 0,
    fn next(self: *StreamBatches, a: A) !RawFileBatch {
        const start = self.input.diagnosticPosition();
        return self.nextRecord(a) catch |err| {
            if (err != error.OutOfMemory) diagnostics.printLine("figure_source stage=raw_record batch={d} raw_offset={d} error={s}\n", .{ self.cursor, start, @errorName(err) });
            return err;
        };
    }
    fn nextRecord(self: *StreamBatches, a: A) !RawFileBatch {

        if (self.cursor >= self.count) return invalid;
        const bytes = (try self.input.line(a, stream_batch_limit)) orelse return invalid;
        // The outer record has bounded depth independently of its quoted HTTP
        // response. The response itself uses the existing strict preflight.
        const value = try rawStreamRecordValue(a, bytes, self.encoded_records);
        if (self.it_inventory and (value != .object or value.object.count() != 2 or
            !value.object.contains("requests") or !value.object.contains("response"))) return invalid;
        try validateTiffCompanionField(value, self.allow_tiff_companion);
        const batch = try std.json.parseFromValueLeaky(RawFileBatch, a, value, .{ .allocate = .alloc_always });
        if ((batch.observed_svg_width_px != null or batch.observed_svg_occurrences != null or batch.jpeg_metadata_only != null) != (self.cursor >= self.base_count)) return invalid;
        self.cursor += 1;
        return batch;
    }
    fn finish(self: *StreamBatches) !void {
        self.finishStream() catch |err| {
            if (err != error.OutOfMemory) diagnostics.printLine("figure_source stage=raw_finish batch={d} raw_offset={d} error={s}\n", .{ self.cursor, self.input.diagnosticPosition(), @errorName(err) });
            return err;
        };
    }
    fn finishStream(self: *StreamBatches) !void {

        if (self.cursor != self.count) return invalid;
        try self.input.finish(self.backing);
        if (!equal(&std.fmt.bytesToHex(self.input.digest.?, .lower), self.raw_sha256)) return invalid;
    }
};

const HeightBound = enum { none, bitmap, png, gif, webp, jpeg_unrotated, svg_redundant_height };

// A validated SVG thumbnail whose URL base differs from the original has
// already taken SvgHandler's raster branch. That width-independent per-file
// mode makes Linker preserve requested logical width. SVGMaxSize and stepping
// only alter physical raster axes; they are not a logical-width certificate.
fn observedSvgRasterLogicalWidth(record: Record, width: u32, height: ?u32) bool {
    if (!equal(record.proof_kind, "file-svg-observed-thumbnail-width") or
        record.format != .thumbnail or record.sizing != .requested_fit or record.height_px != null or
        record.original_width == 0 or record.original_height == 0 or record.width_px <= record.original_width or
        width == 0 or height != null) return false;
    // Preserve the exact previously validated measurement, while bounding new
    // logical requests to the presentation model's positive u32-height domain.
    if (width == record.width_px) return true;
    if (width <= record.original_width) return false;
    return @as(u64, record.original_height) * width <=
        @as(u64, std.math.maxInt(u32)) * record.original_width;
}

// validateFileFacts has replayed the eligible SVG handler/axes/identity and
// profile(), including the pinned WMF SVGNativeRendering=false configuration.
// SvgHandler extends ImageHandler, not the bitmap cap: Linker keeps requested
// logical width, while stepping/SVGMaxSize affect only physical raster axes.
// Keep this source-derived grant separate from old measured-point records and
// from explicit-height fitting. Caller must require the replayed SVG class.
fn sourceSvgRasterLogicalWidth(record: Record, width: u32, height: ?u32) bool {
    if (!equal(record.proof_kind, "file-logical-axes-width-bound") or
        record.format != .thumbnail or record.sizing != .requested_fit or record.height_px != null or
        record.original_width == 0 or record.original_height == 0 or
        record.width_px != record.original_width or width <= record.original_width or height != null) return false;
    const numerator = @as(u64, record.original_height) * width;
    const denominator: u64 = record.original_width;
    // File::scaleHeight uses positive PHP round. Divide first to avoid adding
    // half to a product near the u64 limit; the source axes are positive u32.
    const rounded = numerator / denominator + @as(u64, @intFromBool(numerator % denominator >= (denominator + 1) / 2));
    if (rounded > std.math.maxInt(u32)) return false;
    // PHP division produces binary64 before round(); near a half, that may
    // disagree with the reader's exact integer fit or overflow its u32 axis.
    // Admit only when both source and existing reader calculations agree.
    const source_rounded = @round(@as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator)));
    return source_rounded <= @as(f64, @floatFromInt(std.math.maxInt(u32))) and
        source_rounded == @as(f64, @floatFromInt(rounded));
}

// ImageHandler::normaliseParams fits an explicit width/height pair before
// SvgHandler changes only the physical raster size. Keep the authored client
// height when it constrains the width. Source PHP binary64 and existing native
// integer fitting must agree; a raster bucket or observed point is not this proof.
const SvgClientBox = struct { width: u32, height: u32 };
fn sourceSvgRasterExplicitBox(record: Record, width: u32, height: u32) ?SvgClientBox {
    const axes = equal(record.proof_kind, "file-logical-axes-width-bound") and record.width_px == record.original_width;
    const measured = equal(record.proof_kind, "file-svg-observed-thumbnail-width") and record.width_px > record.original_width;
    if ((!axes and !measured) or record.format != .thumbnail or record.sizing != .requested_fit or record.height_px != null or
        record.original_width == 0 or record.original_height == 0 or width == 0 or height == 0) return null;
    const width_product = @as(u64, width) * record.original_height;
    const height_product = @as(u64, height) * record.original_width;
    // PHP multiplication remains an integer only in this bounded domain.
    // Refuse an unproved floating comparison/overflow rather than change its branch.
    if (width_product > std.math.maxInt(i64) or height_product > std.math.maxInt(i64)) return null;
    const original_width: f64 = @floatFromInt(record.original_width);
    const original_height: f64 = @floatFromInt(record.original_height);
    if (width_product > height_product) {
        const ideal = @as(f64, @floatFromInt(height_product)) / original_height;
        const source_up = @ceil(ideal);
        const source_width = @max(@as(f64, 1), if (@round(source_up * original_height / original_width) > @as(f64, @floatFromInt(height))) @floor(ideal) else source_up);
        const down = height_product / record.original_height;
        const up = down + @intFromBool(height_product % record.original_height != 0);
        if (up > width) return null;
        const product = up * record.original_height;
        const rounded = product / record.original_width + @as(u64, @intFromBool(product % record.original_width >= (@as(u64, record.original_width) + 1) / 2));
        const native_width = @max(@as(u64, 1), if (rounded > height) down else up);
        if (source_width > @as(f64, @floatFromInt(std.math.maxInt(u32))) or source_width != @as(f64, @floatFromInt(native_width))) return null;
        return .{ .width = @intCast(native_width), .height = height };
    }
    const rounded = width_product / record.original_width + @as(u64, @intFromBool(width_product % record.original_width >= (@as(u64, record.original_width) + 1) / 2));
    const source_height = @round(@as(f64, @floatFromInt(width_product)) / original_width);
    if (rounded == 0 or rounded > std.math.maxInt(u32) or source_height != @as(f64, @floatFromInt(rounded))) return null;
    return .{ .width = width, .height = @intCast(rounded) };
}

const FigureStreamFailure = struct {
    stage: []const u8 = "headers",
    record: ?usize = null,
    record_offset: u64 = 0,
};
const FigureReplayFailure = struct {
    stage: []const u8 = "source",
    record: ?usize = null,
    batch: ?usize = null,
    request: ?usize = null,
    // Only names owned by doc.records/the caller's arena survive batch scratch.
    file: []const u8 = "",
};

// Exact current ImageInfo capture. The two responses bind the file identity
// and its one observed transform independently of the historic handler roles.


const YiObservedThumbnail = struct {
    const renamed_requested = "טעקע:Sparkle.jpg";
    const renamed_canonical = "טעקע:Fire cracker stick sparkles (India, 2015).jpg";
    const renamed_width: u32 = 130;
    const renamed_response = "bbeb574cdeaf2193e5ae5385c742ddbeca0587b1c2c74dcd3d59d4eb7f8db2e1";
    const expanded_default_svg = "טעקע:Jidysz.lebt.svg";
    const default_svg_width: u32 = 250;
    const default_svg_response = "90c9d757671241535e167666026059c9aef67f098d20ccaa0714abd541e5eabf";
};

fn exactObservedThumbnailResource(info: Value, original_width: u32, original_height: u32, width: u32, default_svg: bool) !void {
    const mime = try string(info, "mime");
    const mediatype = try string(info, "mediatype");
    const svg = equal(mime, "image/svg+xml") and equal(mediatype, "DRAWING");
    const bitmap = equal(mediatype, "BITMAP") and (equal(mime, "image/jpeg") or equal(mime, "image/png") or equal(mime, "image/gif"));
    if ((!svg and !bitmap) or hasHidden(info) or info.object.contains("thumberror")) return invalid;
    const actual_width = try positive(info, "thumbwidth");
    const actual_height = try positive(info, "thumbheight");
    if (actual_width != width or (@as(u64, original_height) * actual_width + original_width / 2) / original_width != actual_height) return invalid;
    const attributes = try field(info, "thumbattribs");
    if (try positive(attributes, "width") != actual_width or try positive(attributes, "height") != actual_height) return invalid;
    const original_url = try string(info, "url");
    const thumb_url = try string(info, "thumburl");
    const original = observedUrlBase(try field(info, "url")) orelse return invalid;
    const thumb = observedUrlBase(try field(info, "thumburl")) orelse return invalid;
    if (!std.mem.startsWith(u8, original, "https://upload.wikimedia.org/wikipedia/")) return invalid;
    if (equal(original, thumb)) {
        const first = "&utm_content=original";
        const second = "&utm_content=thumbnail_unscaled";
        if (!bitmap or !std.mem.endsWith(u8, original_url, first) or !std.mem.endsWith(u8, thumb_url, second) or
            !equal(original_url[0 .. original_url.len - first.len], thumb_url[0 .. thumb_url.len - second.len])) return invalid;
    } else {
        if ((width > original_width and !(svg and default_svg)) or (!std.mem.startsWith(u8, thumb, "https://thumb.wikimedia.org/wikipedia/") and
            !std.mem.startsWith(u8, thumb, "https://upload.wikimedia.org/wikipedia/"))) return invalid;
    }
}

const nah_thumbnail_observation_core = "2cc57e980dd9a87e4317e8bc149645123deaaed3";
const nah_thumbnail_observation_kind = "wikidict.nah-default-thumbnail-observations.v1";

fn validateNahDefaultThumbnails(a: A, doc: Document, raw: []const u8, site: []const u8, ns: *const namespaces.Registry,
    source_core: ?[]const u8) !void
{
    const site_digest = "15824f8d380b72c5497bbdb8f6d60126bc56efa39de8213c82d0cb8083ede52c";
    const evidence = [_]struct { sha: []const u8, files: usize }{
        .{ .sha = "e91a6e952b42fd8fa52444f389466e122f6833fe55e78c8fb5b4183bb75c16a2", .files = 3 },
        .{ .sha = "49ccb8bf6263554ff4abccf842565f4641d247151a11cdea4051a4adb12561ac", .files = 2 },
    };
    if (!equal(doc.schema, "wikidict.figure-sizing-source.v1") or !equal(doc.wiki, "nahwiktionary") or
        !equal(doc.wiki, ns.wiki) or !equal(doc.content_language, "nah") or !equal(doc.content_language, ns.content_language) or
        !equal(ns.dump_date, "20261001") or !equal(doc.namespace_registry_sha256, "ade511e7ea0b48d76c09aec23c7979caee8045db83ac1125c9077982eeb5fcb5") or
        !equal(doc.namespace_registry_sha256, &std.fmt.bytesToHex(ns.source_sha256, .lower)) or
        !equal(source_core orelse return invalid, selected_jpeg_core) or !equal(doc.generator_sha256, "f675235feb53da63d49d26f9669cfa18d81bc2cfef4cdf329c892c7408e92346") or
        !digestMatches(site, site_digest) or !digestMatches(raw, doc.raw_sha256)) return invalid;
    const kind = doc.source_profile;
    if (kind != .object or kind.object.count() != 2 or !equal(try string(kind, "site_raw_sha256"), site_digest) or
        !equal(try string(kind, "kind"), nah_thumbnail_observation_kind)) return invalid;
    const source_site = try std.json.parseFromSliceLeaky(Value, a, site, .{ .allocate = .alloc_always });
    const site_query = try field(source_site, "query");
    const key = try field(try field(site_query, "defaultoptions"), "thumbsize");
    if (key != .integer or key.integer < 0 or key.integer > 64) return invalid;
    var width_key: [4]u8 = undefined;
    const width = try positive(try field(try field(site_query, "general"), "thumblimits"),
        std.fmt.bufPrint(&width_key, "{d}", .{key.integer}) catch return invalid);

    const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    if (root != .object or root.object.count() != 2 or !equal(try string(root, "schema"), nah_thumbnail_observation_kind)) return invalid;
    const responses = try field(root, "responses");
    if (responses != .array or responses.array.items.len != evidence.len or doc.records.len != 5) return invalid;
    var matched = [5]bool{ false, false, false, false, false };
    var latest: []const u8 = "";
    for (doc.records, 0..) |record, index| {
        if (index != 0 and std.mem.order(u8, doc.records[index - 1].canonical_file, record.canonical_file) != .lt) return invalid;
        if (!equal(record.canonical_file, try canonicalFile(a, ns, record.canonical_file)) or
            !equal(record.proof_kind, "observed-exact-thumbnail-width") or record.format != .thumbnail or
            record.sizing != .requested_fit or record.height_px != null or record.width_px != width) return invalid;
    }
    for (responses.array.items, evidence) |encoded, expected| {
        if (encoded != .string or !digestMatches(encoded.string, expected.sha)) return invalid;
        const response = try std.json.parseFromSliceLeaky(Value, a, encoded.string, .{ .allocate = .alloc_always });
        const query = try field(response, "query");
        const identity = try field(query, "general");
        if (!equal(try string(identity, "wikiid"), ns.wiki) or !equal(try string(identity, "lang"), ns.content_language) or
            !equal(try string(identity, "git-hash"), nah_thumbnail_observation_core) or !equal(try string(identity, "server"), "//nah.wiktionary.org")) return invalid;
        const instant = try string(response, "curtimestamp");
        if ((try timestamp(instant)).fraction.len != 0) return invalid;
        if (std.mem.order(u8, latest, instant) == .lt) latest = instant;
        const pages = try field(query, "pages");
        if (pages != .array or pages.array.items.len != expected.files) return invalid;
        for (pages.array.items) |page| {
            const file = try string(page, "title");
            const repository = try string(page, "imagerepository");
            if (try positive(page, "ns") != 6 or hasHidden(page) or (!equal(repository, "local") and !equal(repository, "shared"))) return invalid;
            const items = try field(page, "imageinfo");
            if (items != .array or items.array.items.len != 1) return invalid;
            const info = items.array.items[0];
            if (!equal(try string(info, "canonicaltitle"), file)) return invalid;
            const index = for (doc.records, 0..) |record, i| {
                if (equal(record.canonical_file, file)) break i;
            } else return invalid;
            const record = doc.records[index];
            if (matched[index] or !lowerHex(record.file_sha1, 40) or !equal(try string(info, "sha1"), record.file_sha1) or
                !equal(try string(info, "timestamp"), record.file_timestamp) or !notAfter(try timestamp(record.file_timestamp), try timestamp(instant)) or
                try positive(info, "width") != record.original_width or try positive(info, "height") != record.original_height or
                width > record.original_width) return invalid;
            try exactObservedThumbnailResource(info, record.original_width, record.original_height, width, false);
            matched[index] = true;
        }
    }
    if (!equal(doc.observation_utc, latest) or std.mem.indexOfScalar(bool, &matched, false) != null) return invalid;
}

fn validateYiExactThumbnails(a: A, doc: Document, raw: []const u8, site: []const u8, ns: *const namespaces.Registry,
    source_core: ?[]const u8, missing: *std.StringHashMapUnmanaged(void)) !bool
{
    const missing_captures = [_]struct { file: []const u8, response: []const u8 }{
        .{ .file = "טעקע:I scream You Scream (Unsplash).jpg", .response = "aec649f8d2200a4b12bea264905c49d6f27140c4afcf269668ec06b017e57aea" },
        .{ .file = "טעקע:Aspirin 20161209 143118.jpg", .response = "1f147fde76d77cee87d808b1e4bde04643431a9fea53cb31bc4996033dd71c88" },
    };
    // A Web/API response may serve a distinct MediaWiki core. These approved
    // bytes certify only the named, explicitly requested thumbnail tuple.
    const CapturedRequest = struct { sha: []const u8, core: []const u8, width: u32 };
    const approved = [_]CapturedRequest{
        .{ .sha = "978d8a1e4bba7c5fb1886ca6a5c87bb528877db9ea9b2a3d9cd0cd37065c9f49", .core = "901a9d48bec3e17bdde40049604019ff62aa4491", .width = 150 },
        .{ .sha = "e0ef94a4dc395bbb73d18e1dbf578635fc6e17c8dea59efcf8b2d3d2f8bc08ee", .core = "266b66b328568a96e095fef97fc148c7cf86bfcc", .width = 150 },
        .{ .sha = "1f7e4a9a61ece9e23e3bfacfb98ad19cb0f82ac97552ec5290ece05e52a8657c", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 40 },
        .{ .sha = "bbeb574cdeaf2193e5ae5385c742ddbeca0587b1c2c74dcd3d59d4eb7f8db2e1", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 130 },
        .{ .sha = "012695dc261169dbfb78f60d679c076fef841e2d9e3ca4da8a632739eef501f3", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 150 },
        .{ .sha = "639e7abc9a2b47b1c097752b2650ed0bf285a4e89081d9bbcf931f0110e59c65", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 180 },
        .{ .sha = "9af09a28275cd928c4029c9a10634c8b25ae326b260e7b034524f164213dad63", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 190 },
        .{ .sha = "e70470978741eeb706253048ea566a236225230c3dddcd911ec6012341272ba5", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 200 },
        .{ .sha = "fe749973904401e15883998be4ffd507200b3018ff8969db01cfbe97abf80a5f", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 200 },
        .{ .sha = "58bf6b6cf188bc4e2f52f0efd4cecbf584049bc0eaa5259f790b39e174ca25fa", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 210 },
        .{ .sha = "bae48630e0ab1afb14e252d00cc47dc8fd1e29ddbb3b1d0cf8040012b4ff78c0", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 220 },
        .{ .sha = "31f4d97586df2ce967b7c34e9eab78e6aeb11bdd3d30426e148bfdb4d88dcc5d", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "d3b1a4a69e849631d7ff4afc7edd82a1629387bb0e80bae192e3f15c8f013983", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "dd2f5f5f3aae5c6e2ded94140bab1725d433a0862a6b7a4285c86a3a371566cd", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "aec649f8d2200a4b12bea264905c49d6f27140c4afcf269668ec06b017e57aea", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "78aa6fee8dc0b65755593b4b36ab333d9b2f95560e2c08d29c84038124ba70d4", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "6ebb7b1587bc4cdbc0a8ec1cb3b9cbfbacca2919b166cf5626f246de4e816d29", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "3451b626b667e0dfa7e1e7acd5c7a387940f3eb61788dac3a453911c1417f40b", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 230 },
        .{ .sha = "1f147fde76d77cee87d808b1e4bde04643431a9fea53cb31bc4996033dd71c88", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 240 },
        .{ .sha = "340863a324e9a6c998cc5da76bfd3b111b4d35ef21e511552bc5f5eb578d284f", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 240 },
        .{ .sha = "d2ea68c2287c2e16dedd0e5c06e4fe395416cb986198ea6ddec7e11ccc91b57f", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 240 },
        .{ .sha = "ae188972ec56d696e96631ad97a282dbfc8476e22650ecc2e4750e6821361de9", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 240 },
        .{ .sha = "fc769b03bf99f71e5947aa08ceb649b0708bd6100b316deb012fba83c3c451a7", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 250 },
        .{ .sha = "ab3a50dfb01493540d846f5737d9ca2e80468979eb7ade5d136e84c856fc76d8", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 260 },
        .{ .sha = "2771289f73c778c57c1fdf428dd5884ba42a70f188f49874f58880eb4fe57210", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 300 },
        .{ .sha = "9d80d189a15a80a3c859a753d92ff317606f387dffef1ced984fcec166f3d2a5", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 300 },
        .{ .sha = "150d377a10d02b840b469cb08d12e69a4531253bf5a8d12ceffa178b4982ed72", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 300 },
        .{ .sha = "533c6e3d6dfe6a60cf5563a243d95826a93840fa010c0fe627ae7e236bd75919", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 340 },
        .{ .sha = "5ade2f56a582e80e85c21551358373d461a8890f931f23d844fb2128e70c8eed", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 150 },
        .{ .sha = "fdc24a3e8e6ff54c3fabd70542fa3d2f4d7caae34b1f539b6df8f792a124800a", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 200 },
        .{ .sha = "90c9d757671241535e167666026059c9aef67f098d20ccaa0714abd541e5eabf", .core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2", .width = 250 },
    };
    const independent_site = "8eef1386e2ebc80a46575c87f3f982d8f9362639ab85b507c69999d4eb5bc08a";
    if (!equal(doc.schema, "wikidict.figure-sizing-source.v1") or !equal(doc.wiki, "yiwiktionary") or !equal(doc.wiki, ns.wiki) or
        !equal(doc.content_language, "yi") or !equal(doc.content_language, ns.content_language) or !equal(ns.dump_date, "20261001") or
        !equal(doc.namespace_registry_sha256, "01a98ddcb3652323f092899682abcdf64c66a11485961766afcd3b15de8d6123") or
        !equal(doc.namespace_registry_sha256, &std.fmt.bytesToHex(ns.source_sha256, .lower)) or
        !equal(doc.core_revision, source_core orelse return invalid) or !equal(doc.generator_sha256, "daddc63a694d90057387325e825a92f4a7406243388e119a79611d640abf8fed") or
        !digestMatches(raw, doc.raw_sha256) or !digestMatches(site, independent_site)) return invalid;
    const source_profile = doc.source_profile;
    if (source_profile != .object or source_profile.object.count() != 2 or
        !equal(try string(source_profile, "site_raw_sha256"), independent_site)) return invalid;
    const observed = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    if (observed != .object or observed.object.count() != 2 or
        !equal(try string(observed, "schema"), "wikidict.exact-thumbnail-response-set.v1")) return invalid;
    const values = try field(observed, "responses");
    if (values != .array or values.array.items.len != approved.len) return invalid;
    var image_sets: [approved.len][]const Value = undefined;
    var observed_times: [approved.len][]const u8 = undefined;
    var latest: []const u8 = "";
    for (approved, values.array.items, &image_sets, &observed_times) |expected, bytes, *images, *instant| {
        if (bytes != .string or !digestMatches(bytes.string, expected.sha)) return invalid;
        const response = try std.json.parseFromSliceLeaky(Value, a, bytes.string, .{ .allocate = .alloc_always });
        const query = try field(response, "query");
        const identity = try field(query, "general");
        if (!equal(try string(identity, "wikiid"), ns.wiki) or !equal(try string(identity, "lang"), ns.content_language) or
            !equal(try string(identity, "git-hash"), expected.core) or !equal(try string(identity, "server"), "//yi.wiktionary.org")) return invalid;
        const pages = try field(query, "pages");
        if (pages != .array or pages.array.items.len == 0 or pages.array.items.len > 20) return invalid;
        instant.* = try string(response, "curtimestamp");
        if ((try timestamp(instant.*)).fraction.len != 0) return invalid;
        if (std.mem.order(u8, latest, instant.*) == .lt) latest = instant.*;
        images.* = pages.array.items;
        for (missing_captures) |capture| if (equal(capture.response, expected.sha)) {
            var count: usize = 0;
            for (images.*) |page| {
                if (!equal(try string(page, "title"), capture.file)) continue;
                const flag = try field(page, "missing");
                if (try positive(page, "ns") != 6 or flag != .bool or !flag.bool or
                    (try string(page, "imagerepository")).len != 0 or hasHidden(page) or
                    page.object.contains("imageinfo") or page.object.contains("known")) return invalid;
                count += 1;
            }
            if (count != 1 or missing.contains(capture.file)) return invalid;
            try missing.put(a, capture.file, {});
        };
    }
    if (missing.count() != missing_captures.len or !equal(doc.observation_utc, latest)) return invalid;
    var rename_observed = false;
    for (doc.records, 0..) |record, index| {
        if (index != 0) {
            const prior = doc.records[index - 1];
            const order = std.mem.order(u8, prior.canonical_file, record.canonical_file);
            if (order == .gt or (order == .eq and prior.width_px >= record.width_px)) return invalid;
        }
        const renamed = equal(record.proof_kind, "observed-exact-renamed-thumbnail-width");
        const default_svg = equal(record.proof_kind, "observed-exact-site-default-svg-thumbnail");
        if (!equal(record.canonical_file, try canonicalFile(a, ns, record.canonical_file)) or
            record.format != .thumbnail or record.sizing != .requested_fit or record.height_px != null or
            (!renamed and !default_svg and !equal(record.proof_kind, "observed-exact-thumbnail-width"))) return invalid;
        if (renamed and (!equal(record.canonical_file, YiObservedThumbnail.renamed_canonical) or
            record.width_px != YiObservedThumbnail.renamed_width)) return invalid;
        if (default_svg and (!equal(record.canonical_file, YiObservedThumbnail.expanded_default_svg) or
            record.width_px != YiObservedThumbnail.default_svg_width)) return invalid;
        const requested = if (renamed) YiObservedThumbnail.renamed_requested else record.canonical_file;
        var count: usize = 0;
        for (approved, image_sets, observed_times) |expected, pages, instant| {
            if (record.width_px != expected.width or
                (renamed and !equal(expected.sha, YiObservedThumbnail.renamed_response)) or
                (default_svg and !equal(expected.sha, YiObservedThumbnail.default_svg_response))) continue;
            for (pages) |page| {
                if (!equal(try string(page, "title"), requested)) continue;
                const repository = try string(page, "imagerepository");
                if (hasHidden(page) or try positive(page, "ns") != 6 or (!equal(repository, "shared") and !equal(repository, "local"))) return invalid;
                const items = try field(page, "imageinfo");
                if (items != .array or items.array.items.len != 1) return invalid;
                const info = items.array.items[0];
                if (!equal(try string(info, "canonicaltitle"), record.canonical_file) or
                    !lowerHex(record.file_sha1, 40) or !equal(try string(info, "sha1"), record.file_sha1) or
                    !equal(try string(info, "timestamp"), record.file_timestamp) or
                    !notAfter(try timestamp(record.file_timestamp), try timestamp(instant)) or
                    try positive(info, "width") != record.original_width or try positive(info, "height") != record.original_height) return invalid;
                try exactObservedThumbnailResource(info, record.original_width, record.original_height, record.width_px, default_svg);
                count += 1;
            }
        }
        if (count != 1) return invalid;
        rename_observed = rename_observed or renamed;
    }
    return rename_observed;
}

fn validateYiObservedSvgSet(a: A, doc: Document, raw: []const u8, site: []const u8, ns: *const namespaces.Registry,
    source_core: ?[]const u8) !void
{
    const retained_site = "8eef1386e2ebc80a46575c87f3f982d8f9362639ab85b507c69999d4eb5bc08a";
    const expected_responses = [_][]const u8{
        "978d8a1e4bba7c5fb1886ca6a5c87bb528877db9ea9b2a3d9cd0cd37065c9f49",
        "e0ef94a4dc395bbb73d18e1dbf578635fc6e17c8dea59efcf8b2d3d2f8bc08ee",
    };
    const response_cores = [_][]const u8{ namespaces.Registry.yi_current_figure_core, "266b66b328568a96e095fef97fc148c7cf86bfcc" };
    if (!equal(doc.schema, "wikidict.figure-sizing-source.v1") or !equal(doc.wiki, "yiwiktionary") or
        !equal(doc.wiki, ns.wiki) or !equal(doc.content_language, "yi") or !equal(doc.content_language, ns.content_language) or
        !equal(ns.dump_date, "20261001") or
        !equal(doc.namespace_registry_sha256, "01a98ddcb3652323f092899682abcdf64c66a11485961766afcd3b15de8d6123") or
        !equal(doc.namespace_registry_sha256, &std.fmt.bytesToHex(ns.source_sha256, .lower)) or
        !equal(doc.core_revision, source_core orelse return invalid) or
        !equal(doc.generator_sha256, "dc2b08eb1f95dab893621589c5f0a2af7eb02eb3187965d7c344a5b30060478a") or !digestMatches(raw, doc.raw_sha256) or
        !digestMatches(site, retained_site) or doc.records.len != expected_responses.len) return invalid;
    const source_profile = doc.source_profile;
    if (source_profile != .object or source_profile.object.count() != 2 or
        !equal(try string(source_profile, "site_raw_sha256"), retained_site)) return invalid;
    const input = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    if (input != .object or input.object.count() != 2 or
        !equal(try string(input, "schema"), "wikidict.observed-svg-response-set.v1")) return invalid;
    const responses = try field(input, "responses");
    if (responses != .array or responses.array.items.len != expected_responses.len) return invalid;
    const old = try std.json.parseFromSliceLeaky(Value, a, site, .{ .allocate = .alloc_always });
    const original = try yiObservedSvgImage(old);
    var latest: []const u8 = "";
    for (responses.array.items, doc.records, expected_responses, response_cores, 0..) |entry, record, sha, observed_core, i| {
        if (entry != .string or !digestMatches(entry.string, sha)) return invalid;
        if (i != 0 and std.mem.order(u8, doc.records[i - 1].canonical_file, record.canonical_file) != .lt) return invalid;
        const response = try std.json.parseFromSliceLeaky(Value, a, entry.string, .{ .allocate = .alloc_always });
        const info = try yiObservedSvgImageAtCore(response, observed_core);
        const observed = try string(response, "curtimestamp");
        try validateYiObservedSvgRecord(a, ns, record, info, observed);
        if (std.mem.order(u8, latest, observed) == .lt) latest = observed;
        if (i == 0) try validateYiObservedSvgOriginal(record, original);
    }
    if (!equal(doc.observation_utc, latest)) return invalid;
}

fn validateYiObservedSvgOriginal(record: Record, original: Value) !void {
    if (!equal(record.canonical_file, try string(original, "canonicaltitle")) or
        !equal(record.file_sha1, try string(original, "sha1")) or !equal(record.file_timestamp, try string(original, "timestamp")) or
        try positive(original, "width") != record.original_width or try positive(original, "height") != record.original_height) return invalid;
}

fn validateYiObservedSvgRecord(a: A, ns: *const namespaces.Registry, record: Record, info: Value, observed: []const u8) !void {
    if ((try timestamp(observed)).fraction.len != 0 or
        !notAfter(try timestamp(record.file_timestamp), try timestamp(observed)) or
        !equal(record.canonical_file, try string(info, "canonicaltitle")) or
        !equal(record.canonical_file, try canonicalFile(a, ns, record.canonical_file)) or
        !lowerHex(record.file_sha1, 40) or !equal(record.file_sha1, try string(info, "sha1")) or
        !equal(record.file_timestamp, try string(info, "timestamp")) or
        try positive(info, "width") != record.original_width or try positive(info, "height") != record.original_height or
        record.format != .thumbnail or record.sizing != .requested_fit or record.height_px != null or
        !equal(record.proof_kind, "observed-svg-thumbnail-width") or record.width_px > record.original_width) return invalid;
    const measured = svgThumbnailObservedWidth(info, try string(info, "mime"), try string(info, "mediatype"),
        record.original_width, record.original_height) orelse return invalid;
    if (record.width_px != measured) return invalid;
}

fn validateYiObservedSvg(a: A, doc: Document, raw: []const u8, site: []const u8, ns: *const namespaces.Registry,
    source_core: ?[]const u8) !void
{
    const raw_sha = "978d8a1e4bba7c5fb1886ca6a5c87bb528877db9ea9b2a3d9cd0cd37065c9f49";
    const site_sha = "8eef1386e2ebc80a46575c87f3f982d8f9362639ab85b507c69999d4eb5bc08a";
    const profile_value = doc.source_profile;
    if (!equal(doc.schema, "wikidict.figure-sizing-source.v1") or !equal(doc.wiki, "yiwiktionary") or
        !equal(doc.wiki, ns.wiki) or !equal(doc.content_language, "yi") or !equal(doc.content_language, ns.content_language) or
        !equal(ns.dump_date, "20261001") or
        !equal(doc.namespace_registry_sha256, "01a98ddcb3652323f092899682abcdf64c66a11485961766afcd3b15de8d6123") or
        !equal(doc.namespace_registry_sha256, &std.fmt.bytesToHex(ns.source_sha256, .lower)) or
        !equal(source_core orelse return invalid, doc.core_revision) or
        !equal(doc.raw_sha256, raw_sha) or !digestMatches(raw, raw_sha) or !digestMatches(site, site_sha) or
        profile_value != .object or profile_value.object.count() != 2 or
        !equal(try string(profile_value, "kind"), "wikimedia-svg-thumbnail-observation-v1") or
        !equal(try string(profile_value, "site_raw_sha256"), site_sha) or doc.records.len != 1) return invalid;
    const expected_generator = "77edebacbcdaea0ae9c5b7850da3f99b09da46d4c9710300f0c76196cf2d4e87";
    if (!equal(doc.generator_sha256, expected_generator)) return invalid;
    const source = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    const old = try std.json.parseFromSliceLeaky(Value, a, site, .{ .allocate = .alloc_always });
    const info = try yiObservedSvgImage(source);
    const original = try yiObservedSvgImage(old);
    const record = doc.records[0];
    if (!equal(doc.observation_utc, try string(source, "curtimestamp"))) return invalid;
    try validateYiObservedSvgRecord(a, ns, record, info, doc.observation_utc);
    try validateYiObservedSvgOriginal(record, original);
}

fn yiObservedSvgImage(response: Value) !Value {
    return yiObservedSvgImageAtCore(response, namespaces.Registry.yi_current_figure_core);
}

fn yiObservedSvgImageAtCore(response: Value, expected_core: []const u8) !Value {
    const query = try field(response, "query");
    const general_info = try field(query, "general");
    const pages = try field(query, "pages");
    if (!equal(try string(general_info, "wikiid"), "yiwiktionary") or
        !equal(try string(general_info, "git-hash"), expected_core) or
        !equal(try string(general_info, "server"), "//yi.wiktionary.org") or
        pages != .array or pages.array.items.len != 1) return invalid;
    const page = pages.array.items[0];
    const items = try field(page, "imageinfo");
    if (try positive(page, "ns") != 6 or !equal(try string(page, "imagerepository"), "shared") or
        hasHidden(page) or items != .array or items.array.items.len != 1) return invalid;
    const info = items.array.items[0];
    if (hasHidden(info) or !equal(try string(info, "mime"), "image/svg+xml") or
        !equal(try string(info, "mediatype"), "DRAWING") or
        !equal(try string(info, "canonicaltitle"), try string(page, "title"))) return invalid;
    return info;
}

pub const Registry = struct {
    arena: std.heap.ArenaAllocator,
    namespace_catalog: *const namespaces.Registry,
    records: []const Record,
    file_authority: bool = false,
    measured_thumbnail_only: bool = false,
    // The file rename enables an exact thumbnail sizing query only. The
    // Registry still withholds resolveCanonicalFile, file and intrinsic roles.
    yi_measured_thumbnail_rename: bool = false,
    reviewed_thumbnail_site: bool = false,
    // Only the ordinary v6 file path validates every batch and the defaults
    // against this same ThumbnailImage implementation.
    description_defaults: ?[32]u8 = null,
    it_inventory: bool = false,
    // Owned independently of the default/Book registry. Only Writer width
    // resolution consults it, so its epoch cannot satisfy Book callbacks.
    width_inventory: ?*Registry = null,
    // Parallel to records; derived only after complete raw file-fact replay.
    resolved_files: []const []const u8 = &.{},
    // Authenticated API missing=true facts only; no geometry or link authority.
    missing_files: std.StringHashMapUnmanaged(void) = .empty,
    // Build-only parallel proof, derived from validated file facts. It is not
    // accepted from either legacy or streamed serialized records.
    height_bound_records: []const HeightBound = &.{},
    // Sorted inventory indices with default-link evidence only. A TIFF
    // thumbnail does not thereby acquire a height or intrinsic-size proof.
    thumbnail_tiff_indices: []const usize = &.{},
    intrinsic_only_jpeg_index: ?usize = null,
    // Exact f458 SVG logical model only, NOT evidence of rasterization.
    // A selected language-qualified transform observation is required separately.
    // Never accepted from serialized records.
    svg_language_file_models: []const bool = &.{},
    height_occurrences: std.StringHashMapUnmanaged(SvgHeightAuthority) = .empty,
    // Build-only proof from the original raw response, independent of unchanged
    // unsupported V4 facts. A later source/context/message check is still needed.
    static_poster_files: std.StringHashMapUnmanaged(*const FileFact) = .empty,
    static_poster_label: ?[]const u8 = null,
    // Message syntax only. A selected observed result must separately establish
    // extension/header precedence; this flag is never a rendering callback.
    image_map_no_link_policy: bool = false,
    image_map_no_link_message: ?[]const u8 = null,

    const or_observed_svg_core = "6b357ea5fbbafe4bde3dcc705aa129afb392fdb2";
    const or_observed_svg_response = "1f7493e549436a3742ec484807d18b67fcfbd8f73e8232949ccd72d321167b21";

    fn orMeasuredThumbnail(doc: Document, raw: []const u8, site: []const u8, ns: *const namespaces.Registry, core: []const u8) !bool {
        if (!equal(doc.core_revision, or_observed_svg_core)) return false;
        const ns_digest = std.fmt.bytesToHex(ns.source_sha256, .lower);
        if (!equal(core, or_observed_svg_core) or !equal(ns.wiki, "orwiktionary") or
            !equal(ns.content_language, "or") or !equal(ns.dump_date, "20261001") or
            !equal(&ns_digest, "2bc14f20d9ac26293fc26503c97fd766f397a9a05d6e777668824b238c974852") or
            !equal(doc.raw_sha256, or_observed_svg_response) or !equal(raw, site) or
            !equal(doc.generator_sha256, "6626b9ee14c445707dfb4d63017de9c8e81370c2d575e654bf934b48991132cb") or
            doc.records.len != 1 or doc.source_profile != .object or doc.source_profile.object.count() != 2 or
            !equal(try string(doc.source_profile, "kind"), "wikidict.or-observed-svg-thumbnail.v1") or
            !equal(try string(doc.source_profile, "site_raw_sha256"), or_observed_svg_response)) return invalid;
        const record = doc.records[0];
        if (!equal(record.canonical_file, "ଫାଇଲ:Orissa in India (disputed hatched).svg") or record.width_px != 250) return invalid;
        return true;
    }

    pub fn init(backing: A, projection: []const u8, raw: []const u8, site: []const u8, ns: *const namespaces.Registry, source_core_revision: ?[]const u8, expected_generator: []const u8) !Registry {
        try preflight(projection, true); try preflight(site, false);
        var arena = std.heap.ArenaAllocator.init(backing); errdefer arena.deinit(); const a = arena.allocator();
        // All retained strings and records belong to this registry's arena;
        // no temporary Parsed arena is destroyed underneath the callback.
        const projection_value = try std.json.parseFromSliceLeaky(Value, a, projection, .{ .allocate = .alloc_always });
        if (equal(try string(projection_value, "schema"), "wikidict.figure-sizing-files.v1"))
            return initFileFacts(&arena, projection_value, raw, site, ns, source_core_revision);
        try preflight(raw, false);
        const record_values = try field(projection_value, "records");
        if (record_values != .array or record_values.array.items.len == 0 or record_values.array.items.len > max_records) return invalid;
        for (record_values.array.items) |record_value| {
            _ = try positive(record_value, "original_width");
            _ = try positive(record_value, "original_height");
            _ = try positive(record_value, "width_px");
            if (try field(record_value, "height_px") != .null) return invalid;
        }
        const doc = try std.json.parseFromValueLeaky(Document, a, projection_value, .{});
        if (equal(doc.wiki, "nahwiktionary") and equal(doc.core_revision, nah_thumbnail_observation_core)) {
            try validateNahDefaultThumbnails(a, doc, raw, site, ns, source_core_revision);
            return .{ .arena = arena, .namespace_catalog = ns, .records = doc.records, .measured_thumbnail_only = true };
        }
        if (equal(doc.core_revision, namespaces.Registry.yi_current_figure_core)) {
            var rename = false;
            var missing: std.StringHashMapUnmanaged(void) = .empty;
            if (doc.source_profile == .object and equal(try string(doc.source_profile, "kind"), "wikimedia-exact-thumbnail-observation-set-v1"))
                rename = try validateYiExactThumbnails(a, doc, raw, site, ns, source_core_revision, &missing)
            else if (doc.source_profile == .object and equal(try string(doc.source_profile, "kind"), "wikimedia-svg-thumbnail-observation-set-v1"))
                try validateYiObservedSvgSet(a, doc, raw, site, ns, source_core_revision)
            else
                try validateYiObservedSvg(a, doc, raw, site, ns, source_core_revision);
            return .{ .arena = arena, .namespace_catalog = ns, .records = doc.records,
                .measured_thumbnail_only = true, .yi_measured_thumbnail_rename = rename, .missing_files = missing };
        }
        const source = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
        const registration = try std.json.parseFromSliceLeaky(Value, a, site, .{ .allocate = .alloc_always });
        const ns_digest = std.fmt.bytesToHex(ns.source_sha256, .lower);
        // Sizing replay and figure defaults are independent source roles. The
        // compiler checks the separately loaded defaults before figure output.
        const source_core = source_core_revision orelse return invalid;
        if (!equal(doc.schema, "wikidict.figure-sizing-source.v1") or !equal(doc.wiki, ns.wiki) or !equal(doc.content_language, ns.content_language) or
            !equal(doc.namespace_registry_sha256, &ns_digest) or !lowerHex(doc.generator_sha256, 64) or
            !digestMatches(raw, doc.raw_sha256) or doc.records.len == 0 or doc.records.len > max_records) return invalid;
        const or_measured = try orMeasuredThumbnail(doc, raw, site, ns, source_core);
        const query = if (or_measured) try field(source, "query") else blk: {
            if (!equal(doc.core_revision, accepted_core) or !equal(source_core, accepted_core) or
                !equal(doc.generator_sha256, expected_generator) or gifProfile(doc.source_profile)) return invalid;
            try profile(doc.source_profile, site, doc.core_revision, ns.wiki, null);
            const server = try officialServer(a, ns.wiki);
            const site_query = try general(registration, ns.wiki, ns.content_language, server, doc.core_revision);
            _ = try mediaRegistration(site_query, try mediaProfileSet(try field(doc.source_profile, "media_extensions")));
            break :blk try general(source, ns.wiki, ns.content_language, server, doc.core_revision);
        };
        const observed = try timestamp(doc.observation_utc);
        if (observed.fraction.len != 0 or !equal(try string(source, "curtimestamp"), doc.observation_utc)) return invalid;
        const site_observed = try timestamp(try string(registration, "curtimestamp"));
        if (site_observed.fraction.len != 0) return invalid;
        const pages = try field(query, "pages");
        if (pages != .array or pages.array.items.len > max_records) return invalid;
        for ([_][]const u8{ "interwiki", "converted" }) |name| {
            if (query.object.get(name)) |unsupported| if (nonempty(unsupported)) return invalid;
        }
        if (source.object.get("continue")) |continuation| {
            if (continuation != .object) return invalid;
            var entries = continuation.object.iterator();
            while (entries.next()) |entry| if (!equal(entry.key_ptr.*, "continue") and !equal(entry.key_ptr.*, "iicontinue") and !equal(entry.key_ptr.*, "iistart")) return invalid;
        }
        var mappings: std.StringHashMapUnmanaged([]const u8) = .empty;
        for ([_][]const u8{ "normalized", "redirects" }) |name| {
            const rows = query.object.get(name) orelse continue;
            if (rows != .array) return invalid;
            for (rows.array.items) |row| {
                const from = try string(row, "from"); const to = try string(row, "to");
                if (row.object.get("tofragment")) |fragment| if (nonempty(fragment)) return invalid;
                const slot = try mappings.getOrPut(a, from);
                if (slot.found_existing and !equal(slot.value_ptr.*, to)) return invalid;
                slot.value_ptr.* = to;
            }
        }
        var by_title: std.StringHashMapUnmanaged(Value) = .empty;
        for (pages.array.items) |page| {
            const title = try string(page, "title");
            const page_ns = try field(page, "ns");
            if (page_ns != .integer or page_ns.integer != 6 or hasHidden(page)) return invalid;
            if (page.object.contains("invalid") or page.object.contains("interwiki")) return invalid;
            const slot = try by_title.getOrPut(a, title);
            if (slot.found_existing) return invalid;
            slot.value_ptr.* = page;
        }
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        var used_pages: std.StringHashMapUnmanaged(void) = .empty;
        var used_titles: std.StringHashMapUnmanaged(void) = .empty;
        for (doc.records, 0..) |record, record_index| {
            if (record_index != 0) {
                const previous = doc.records[record_index - 1];
                const order = std.mem.order(u8, previous.canonical_file, record.canonical_file);
                if (order == .gt or (order == .eq and previous.width_px >= record.width_px)) return invalid;
            }
            if (record.format != .thumbnail or record.sizing != .requested_fit or record.width_px == 0 or record.height_px != null or record.original_width == 0 or record.original_height == 0 or record.width_px > record.original_width or
                !equal(record.proof_kind, "thumbnail-width-not-above-original") or !lowerHex(record.file_sha1, 40) or !notAfter(try timestamp(record.file_timestamp), observed)) return invalid;
            const canonical = try canonicalFile(a, ns, record.canonical_file);
            if (!equal(canonical, record.canonical_file)) return invalid;
            const key = try std.fmt.allocPrint(a, "{s}\n{d}", .{canonical, record.width_px});
            if ((try keys.getOrPut(a, key)).found_existing) return invalid;
            _ = try used_titles.getOrPut(a, canonical);
            var current: []const u8 = canonical;
            var seen: [50][]const u8 = undefined; var count: usize = 0;
            while (mappings.get(current)) |next| {
                if (equal(current, next)) break;
                if (count == seen.len) return invalid;
                for (seen[0..count]) |previous| if (equal(previous, current)) return invalid;
                seen[count] = current; count += 1; current = next;
            }
            const page = by_title.get(current) orelse return invalid;
            _ = try used_pages.getOrPut(a, current);
            const repository = try string(page, "imagerepository");
            if (!equal(repository, "shared") and !equal(repository, "local")) return invalid;
            const info = try field(page, "imageinfo");
            if (info != .array or info.array.items.len != 1) return invalid;
            const image = info.array.items[0];
            if (hasHidden(image)) return invalid;
            const family = handlerFamily(try string(image, "mime")) orelse return invalid;
            const image_canonical = try canonicalFile(a, ns, try string(image, "canonicaltitle"));
            if (!equal(try string(image, "mediatype"), family.mediatype) or
                !equal(image_canonical, canonical) or !equal(try string(image, "sha1"), record.file_sha1) or !equal(try string(image, "timestamp"), record.file_timestamp) or
                try positive(image, "width") != record.original_width or try positive(image, "height") != record.original_height) return invalid;
            if (!nonnegativeInteger(try field(image, "size"))) return invalid;
            if (or_measured and (!equal(family.mime, "image/svg+xml") or
                !equal(repository, "shared") or !equal(try string(image, "thumbmime"), "image/png") or
                try positive(image, "thumbwidth") != record.width_px or try positive(image, "thumbheight") != 269)) return invalid;
            if (equal(family.mime, "image/tiff")) try tiffPageAxes(a, image, record.original_width, record.original_height, false);
        }
        if (used_pages.count() != by_title.count() or pages.array.items.len > used_titles.count()) return invalid;
        return .{ .arena = arena, .namespace_catalog = ns, .records = doc.records };
    }

    // Compatibility only: bounded headers and source profile. Facts, batch
    // payloads and complete digests are still checked by initStream at use.
    pub fn checkStreamCompatibility(backing: A, projection: *StreamInput, raw: *StreamInput, site: []const u8, ns: *const namespaces.Registry, source_core_revision: ?[]const u8) !void {
        return checkStreamCompatibilityWithDefaults(backing, projection, raw, site, ns, .{ .core = source_core_revision });
    }

    pub fn checkStreamCompatibilityWithDefaults(backing: A, projection: *StreamInput, raw: *StreamInput, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource) !void {
        try preflight(site, false);
        var arena = std.heap.ArenaAllocator.init(backing);
        defer arena.deinit();
        const a = arena.allocator();
        const parsed_header = try readStreamHeaders(a, a, projection, raw);
        const header = parsed_header.header;
        _ = try validateFileSource(a, header, header.records_count, header.base_batches + header.observed_batches, site, ns, defaults, parsed_header.contract, parsed_header.response_epochs);
    }

    pub fn initStream(backing: A, projection: *StreamInput, raw: *StreamInput, site: []const u8, ns: *const namespaces.Registry, source_core_revision: ?[]const u8) !Registry {
        return initStreamWithDefaults(backing, projection, raw, site, ns, .{ .core = source_core_revision });
    }

    pub fn initStreamWithDefaults(backing: A, projection: *StreamInput, raw: *StreamInput, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource) !Registry {
        return initStreamWithScratchReset(.retain_capacity, backing, projection, raw, site, ns, defaults);
    }

    fn initStreamWithScratchReset(comptime reset_mode: std.heap.ArenaAllocator.ResetMode, backing: A, projection: *StreamInput, raw: *StreamInput, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource) !Registry {
        var location: FigureStreamFailure = .{};
        return initStreamLocated(reset_mode, backing, projection, raw, site, ns, defaults, &location) catch |err| {
            if (err != error.OutOfMemory) diagnostics.printLine("figure_source stage={s} record={?d} record_offset={d} projection_offset={d} raw_offset={d} error={s}\n", .{ location.stage, location.record, location.record_offset, projection.diagnosticPosition(), raw.diagnosticPosition(), @errorName(err) });
            return err;
        };
    }
    fn initStreamLocated(comptime reset_mode: std.heap.ArenaAllocator.ResetMode, backing: A, projection: *StreamInput, raw: *StreamInput, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource, location: *FigureStreamFailure) !Registry {

        try preflight(site, false);
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(backing);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const parsed_header = try readStreamHeaders(a, temp, projection, raw);
        const header = parsed_header.header;
        const count = std.math.cast(usize, header.base_batches + header.observed_batches) orelse return invalid;
        const fact_count = std.math.cast(usize, header.records_count) orelse return invalid;
        // A packed projection's size is only a decoder ceiling. Grow its fact
        // index from complete rows instead of allocating from the count alone.
        const fact_allocator = if (projection.size_is_bound) backing else a;
        var facts: std.ArrayList(FileFact) = .empty;
        defer facts.deinit(fact_allocator);
        if (!projection.size_is_bound) try facts.ensureTotalCapacityPrecise(a, fact_count);
        location.stage = "projection_records";
        for (0..fact_count) |index| {
            location.record = index;
            location.record_offset = projection.diagnosticPosition();

            const bytes = (try projection.line(temp, stream_fact_limit)) orelse return invalid;
            try preflight(bytes, false);
            const fact = try std.json.parseFromSliceLeaky(FileFact, a, bytes, .{ .allocate = .alloc_always });
            try facts.append(fact_allocator, fact);
            _ = scratch.reset(reset_mode);
        }
        location.* = .{ .stage = "projection_finish" };
        try projection.finish(temp);
        const records = if (projection.size_is_bound)
            try a.dupe(FileFact, facts.items)
        else
            try facts.toOwnedSlice(a);
        location.stage = "fact_batch_replay";
        var batches: StreamBatches = .{ .input = raw, .backing = backing, .count = count,
            .base_count = std.math.cast(usize, header.base_batches) orelse return invalid, .raw_sha256 = header.raw_sha256,
            .allow_tiff_companion = parsed_header.contract or equal(header.generator_sha256, file_generator_sha256),
            .streamed_v6 = parsed_header.streamed_v6,
            .encoded_records = parsed_header.encoded_records,
            .it_inventory = equal(header.core_revision, it_current_core),
            .scratch_reset_mode = switch (reset_mode) { .free_all => .free_all, else => .{ .retain_with_limit = raw_batch_retained_limit } } };
        return validateFileFacts(&arena, .{ .schema = "wikidict.figure-sizing-files.v1", .wiki = header.wiki,
            .content_language = header.content_language, .core_revision = header.core_revision,
            .namespace_registry_sha256 = header.namespace_registry_sha256, .raw_sha256 = header.raw_sha256,
            .generator_sha256 = header.generator_sha256, .source_profile = header.source_profile, .records = records },
            site, ns, defaults, &batches, parsed_header.contract, parsed_header.response_epochs, parsed_header.decimal_tiff_axes, parsed_header.default_tiff_page, parsed_header.decimal_tiff_page);
    }

    fn initFileFacts(arena: *std.heap.ArenaAllocator, value: Value, raw: []const u8, site: []const u8, ns: *const namespaces.Registry, source_core_revision: ?[]const u8) !Registry {
        const a = arena.allocator();
        try preflightFileBatches(raw);
        const contract = try explicitReplayContract(value);
        const doc = try std.json.parseFromValueLeaky(FilesDocument, a, try replayDocumentShape(a, value), .{});
        if (!contract and !observedFileGenerator(doc.generator_sha256)) {
            if (doc.records.len != 0 and !equal(doc.core_revision, accepted_core)) return invalid;
            for (doc.records) |fact| if (fact.observed_svg_width_px != null or fact.observed_batch != null) return invalid;
        }
        var raw_scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
        defer raw_scratch.deinit();
        const raw_value = try std.json.parseFromSliceLeaky(Value, raw_scratch.allocator(), raw, .{ .allocate = .alloc_always });
        const raw_batches = try field(raw_value, "batches");
        if (raw_batches != .array) return invalid;
        for (raw_batches.array.items) |batch_value| try validateTiffCompanionField(batch_value, contract or equal(doc.generator_sha256, file_generator_sha256));
        const batches = try std.json.parseFromValueLeaky(RawFileBatches, a, raw_value, .{ .allocate = .alloc_always });
        if (!equal(batches.schema, "wikidict.figure-sizing-raw-batches.v1") or
            batches.batches.len > max_batches or doc.records.len > max_records or !digestMatches(raw, doc.raw_sha256)) return invalid;
        var input: ArrayBatches = .{ .items = batches.batches, .count = batches.batches.len };
        return validateFileFacts(arena, doc, site, ns, .{ .core = source_core_revision }, &input, contract, responseEpochContract(value),
            contract and (equal(try string(value, "replay_contract"), replay_contract_v4) or (equal(try string(value, "replay_contract"), replay_contract_v6) or equal(try string(value, "replay_contract"), replay_contract_v7))),
            contract and (equal(try string(value, "replay_contract"), replay_contract_v6) or equal(try string(value, "replay_contract"), replay_contract_v7)),
            contract and equal(try string(value, "replay_contract"), replay_contract_v7));
    }

    fn validateFileFacts(arena: *std.heap.ArenaAllocator, doc: FilesDocument, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource, batches: anytype, contract: bool, epochs: bool, decimal_tiff_axes: bool, default_tiff_page: bool, decimal_tiff_page: bool) !Registry {
        var location: FigureReplayFailure = .{};
        return validateFileFactsLocated(arena, doc, site, ns, defaults, batches, contract, epochs, decimal_tiff_axes, default_tiff_page, decimal_tiff_page, &location) catch |err| {
            if (err != error.OutOfMemory) diagnostics.printLine("figure_source stage={s} record={?d} batch={?d} request={?d} file={f} error={s}\n", .{ location.stage, location.record, location.batch, location.request, std.json.fmt(location.file, .{}), @errorName(err) });
            return err;
        };
    }
    fn validateFileFactsLocated(arena: *std.heap.ArenaAllocator, doc: FilesDocument, site: []const u8, ns: *const namespaces.Registry, defaults: DefaultsSource, batches: anytype, contract: bool, epochs: bool, decimal_tiff_axes: bool, default_tiff_page: bool, decimal_tiff_page: bool, location: *FigureReplayFailure) !Registry {
        const a = arena.allocator();
        const server = (try validateFileSource(a, doc, doc.records.len, batches.count, site, ns, defaults, contract, epochs)) orelse {
            try batches.finish();
            return .{ .arena = arena.*, .namespace_catalog = ns, .records = &.{}, .file_authority = true };
        };
        const sd_jpeg = equal(doc.core_revision, selected_jpeg_core) and equal(ns.wiki, "sdwiktionary");
        // validateFileSource and the streaming hash bind the whole exact input.
        const sd_catalogue = sd_jpeg and equal(doc.raw_sha256, sd_catalogue_raw);
        const sd_first = [_][]const u8{if (sd_jpeg) selectedSdJpeg(site) orelse return invalid else ""};
        const jpeg_files: ?[]const []const u8 = if (sd_jpeg) &sd_first else if (
            equal(doc.core_revision, selected_jpeg_core) or equal(doc.core_revision, el_selected_jpeg_core)
        ) selectedJpegFiles(ns.wiki, site) orelse return invalid else null;
        if (jpeg_files) |files| {
            if (!batches.streamed_v6 or doc.records.len < files.len) return invalid;
            // The SD catalogue authenticates its additional records separately.
            // Every selected-page request must own its matching projection row.
            if (!sd_catalogue) for (files, doc.records[0..files.len]) |file, fact| {
                if (!equal(fact.requested_file, file) or !equal(fact.canonical_file, file) or
                    fact.state != .eligible or !equal(fact.mime, "image/jpeg") or !equal(fact.mediatype, "BITMAP")) return invalid;
            };
        }
        const gom_current = gomCurrent(doc.core_revision, ns.wiki);
        const sql_edition = SqlFileEdition.select(doc.core_revision, ns.wiki);
        const wmf9 = equal(doc.core_revision, wmf9_core);
        if ((gom_current or sql_edition != null or wmf9) and !batches.streamed_v6) return invalid;
        const gif = !gom_current and gifProfile(doc.source_profile);
        const webp = webpProfile(doc.source_profile);
        const it_current = equal(doc.core_revision, it_current_core);
        if (it_current and !batches.streamed_v6) return invalid;
        const italian_wmf5_document = batches.streamed_v6 and gif and !webp and equal(doc.core_revision, wmf5_imageinfo_core) and
            equal(ns.wiki, "itwiktionary") and equal(ns.content_language, "it") and equal(ns.dump_date, "20261001");
        const sr_jpeg_document = batches.streamed_v6 and gif and !webp and equal(doc.core_revision, wmf5_imageinfo_core) and
            equal(ns.wiki, "srwiktionary") and equal(ns.content_language, "sr") and equal(ns.dump_date, "20261001");
        // Coverage belongs to each requested file. Keep the index only while
        // replaying the batches; the returned registry borrows the facts themselves.
        const RequestedFact = struct { fact: *const FileFact, base_seen: bool = false, local_png: bool = false };
        var facts: std.StringHashMapUnmanaged(RequestedFact) = .empty;
        defer facts.deinit(arena.child_allocator);
        var name_scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
        defer name_scratch.deinit();
        var declared_heights: std.StringHashMapUnmanaged(*const SvgHeightObservation) = .empty;
        var height_occurrences: std.StringHashMapUnmanaged(SvgHeightAuthority) = .empty;
        var inventory_titles = std.crypto.hash.sha2.Sha256.init(.{});
        for (doc.records, 0..) |*fact, i| {
            location.* = .{ .stage = "fact", .record = i, .file = fact.requested_file };

            if (i != 0 and std.mem.order(u8, doc.records[i - 1].requested_file, fact.requested_file) != .lt) return invalid;
            const name = try canonicalFile(name_scratch.allocator(), ns, fact.requested_file);
            if (!equal(name, fact.requested_file) or fact.batch >= batches.count) return invalid;
            _ = name_scratch.reset(.retain_capacity);
            const slot = try facts.getOrPut(arena.child_allocator, fact.requested_file);
            if (slot.found_existing) return invalid;
            slot.value_ptr.* = .{ .fact = fact };
            if ((it_current or sql_edition != null or wmf9) and
                (fact.observed_svg_width_px != null or fact.observed_batch != null or fact.observed_svg_heights != null)) return invalid;
            if (sql_edition != null) {
                inventory_titles.update(fact.requested_file);
                inventory_titles.update("\n");
            }
            if ((fact.observed_svg_width_px == null) != (fact.observed_batch == null)) return invalid;
            if (fact.observed_batch) |observed_batch| {
                if (observed_batch <= fact.batch or observed_batch >= batches.count or
                    fact.observed_svg_width_px.? <= fact.original_width) return invalid;
            }
            if (fact.observed_svg_heights) |observations| {
                if (!gif or (!contract and !svgOccurrenceGenerator(doc.generator_sha256)) or
                    (!equal(doc.core_revision, current_core) and !equal(doc.core_revision, registration_core) and !equal(doc.core_revision, wmf5_imageinfo_core)) or
                    observations.len == 0 or !equal(fact.requested_file, fact.canonical_file) or
                    fact.state != .eligible or !equal(fact.mime, "image/svg+xml") or !equal(fact.mediatype, "DRAWING")) return invalid;
                for (observations) |*observation| {
                    const fit = svgHeightFit(fact.original_width, fact.original_height, observation.height_px) orelse return invalid;
                    if (!equal(observation.wiki, doc.wiki) or observation.parse_core_binding_proven or
                        observation.batch <= fact.batch or observation.batch >= batches.count or
                        observation.observed_height_px != observation.height_px or observation.observed_width_px != fit) return invalid;
                    const key = try svgHeightKey(a, observation.wiki, observation.title, fact.canonical_file, observation.options, observation.height_px);
                    const height = try declared_heights.getOrPut(a, key);
                    if (height.found_existing) return invalid;
                    height.value_ptr.* = observation;
                }
            }
        }
        if (sql_edition) |edition| {
            var inventory_digest: [32]u8 = undefined;
            inventory_titles.final(&inventory_digest);
            if (!std.mem.eql(u8, &inventory_digest, &edition.titleHash())) return invalid;
        }
        var seen_count: usize = 0;
        var used_observations: std.StringHashMapUnmanaged(u32) = .empty;
        var thumbnail_width_proofs: std.StringHashMapUnmanaged(bool) = .empty;
        var canonical_facts: std.StringHashMapUnmanaged(*const FileFact) = .empty;
        var jpeg_width_proofs: std.StringHashMapUnmanaged(bool) = .empty;
        const JpegEvidence = struct {
            repository: []const u8,
            size: i64,
            omitted: bool = false,
            veto: bool = false,
            supplemented: bool = false,
        };
        var jpeg_evidence: std.StringHashMapUnmanaged(JpegEvidence) = .empty;
        var svg_language_model_proofs: std.StringHashMapUnmanaged(bool) = .empty;
        var static_poster_proofs: std.StringHashMapUnmanaged(bool) = .empty;
        var authorities: std.StringHashMapUnmanaged(Record) = .empty;
        var missing_files: std.StringHashMapUnmanaged(void) = .empty;
        var observing = false;
        var used_vietnamese_svg = false;
        var scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        for (0..batches.count) |batch_index| {
            location.* = .{ .stage = "batch", .batch = batch_index };

            // All borrowed batch values end here; exceptional high-water
            // allocations are released before replaying the next batch.
            _ = scratch.reset(batches.scratch_reset_mode);
            const batch = try batches.next(temp);
            if (batch.requests.len == 0 or batch.requests.len > 50) return invalid;
            const jpeg_supplement = batch.jpeg_metadata_only != null;
            if (jpeg_supplement and (batch.jpeg_metadata_only != true or !contract or !epochs or !gif or
                batch.observed_svg_width_px != null or batch.observed_svg_occurrences != null or
                batch.tiff_metadata_response != null)) return invalid;
            const supplement = batch.observed_svg_width_px != null or batch.observed_svg_occurrences != null or jpeg_supplement;
            if (supplement and equal(doc.core_revision, wmf5_imageinfo_core) and !equal(ns.wiki, "srwiktionary")) {
                if (batch.observed_svg_width_px == null or (!equal(ns.wiki, "thwiktionary") and !equal(ns.wiki, "itwiktionary"))) return invalid;
            }
            if (batch.observed_svg_width_px != null and batch.observed_svg_occurrences != null) return invalid;
            if (batch.observed_svg_width_px) |observed| if (observed == 0) return invalid;
            if (batch.observed_svg_occurrences) |observations| {
                if (!gif or (!contract and !svgOccurrenceGenerator(doc.generator_sha256)) or observations.len == 0 or observations.len > 50) return invalid;
            }
            const sr_occurrences = if (jpeg_supplement and sr_jpeg_document) false else try batch.requiresFreshSvgReceipts(doc.core_revision);
            if (supplement) observing = true else if (observing) return invalid;
            try preflightBounded(batch.response, false, max_file_response);
            const source = try std.json.parseFromSliceLeaky(Value, temp, batch.response, .{ .allocate = .alloc_always });
            const raw_general = try field(try field(source, "query"), "general");
            const batch_core = try string(raw_general, "git-hash");
            // The rollout occurred during three full captures. Only their later ordinary
            // rows may use the new core. The first authenticated registration, defaults
            // and every supplemental observation retain their original source rules.
            const sd_local = sd_jpeg and batch_index == 1;
            const sd_catalogue_batch = sd_catalogue and batch_index >= 2;
            const scope: ImageInfoScope = if (gom_current) scope: {
                if (!equal(batch_core, gom_current_core) or supplement or batch.tiff_metadata_response != null or
                    batch_index >= gom_responses.len) return invalid;
                const expected = gom_responses[batch_index];
                if (batch.requests.len != expected.titles or !digestMatches(batch.response, expected.sha)) return invalid;
                break :scope .gom_current;
            } else if (sql_edition) |edition| scope: {
                if (SqlFileEdition.select(batch_core, ns.wiki) != edition or supplement or batch.tiff_metadata_response != null or
                    (batch_index == 0 and !equal(batch.response, site))) return invalid;
                break :scope .dated_sql;
            } else if (it_current or wmf9) scope: {
                if (!equal(batch_core, doc.core_revision) or supplement or batch.tiff_metadata_response != null or
                    (batch_index == 0 and !equal(batch.response, site))) return invalid;
                break :scope if (wmf9) .wmf9_sql else .it_current;
            } else if (sd_catalogue_batch) scope: {
                if (supplement or batch.tiff_metadata_response != null or !equal(batch_core, sd_local_antenna_core)) return invalid;
                break :scope .sd_current_jpeg;
            } else if (jpeg_files) |files| scope: {
                if (supplement or batch.tiff_metadata_response != null) return invalid;
                if (sd_local) {
                    if (batch.requests.len != 1 or !equal(batch_core, sd_local_antenna_core) or !equal(batch.requests[0], sd_local_antenna) or
                        !digestMatches(batch.response, sd_local_antenna_response)) return invalid;
                } else {
                    if (batch.requests.len != files.len or !equal(batch_core, doc.core_revision) or !equal(batch.response, site)) return invalid;
                    for (batch.requests, files) |actual, expected| if (!equal(actual, expected)) return invalid;
                }
                break :scope if (sd_jpeg) .sd_current_jpeg else .selected_jpeg;
            } else if (equal(doc.core_revision, wmf5_rollout_core)) scope: {
                // validateFileSource already bound this exact Book defaults observation.
                if (!batches.streamed_v6 or !equal(batch_core, wmf5_rollout_core) or supplement) return invalid;
                if (equal(ns.wiki, "mnwwiktionary")) break :scope .mon_current;
                if (batch.tiff_metadata_response != null) return invalid;
                break :scope .sql_current;
            } else if (equal(batch_core, wmf5_rollout_core)) scope: {
                if (batch_index == 0 or !batches.streamed_v6 or !equal(doc.core_revision, wmf5_imageinfo_core) or supplement) return invalid;
                break :scope .rollout_base;
            } else if (batch_index != 0 and batches.streamed_v6 and equal(doc.core_revision, current_core) and equal(batch_core, wmf5_imageinfo_core))
                try historicalObservationScope(batch, ns, doc.source_profile) else .ordinary;
            const sr_jpeg_epoch = sr_jpeg_document and equal(batch_core, wmf5_imageinfo_core);
            if (jpeg_supplement and equal(doc.core_revision, wmf5_imageinfo_core) and !sr_jpeg_epoch) return invalid;
            const vietnamese_svg = scope == .vietnamese_svg;
            used_vietnamese_svg = used_vietnamese_svg or vietnamese_svg;
            // The English V5 WebP model stays anchored to its historical source.
            // The fresh ImageInfo batch supplies only the observed SVG raster.
            if (scope == .ordinary and !d191Profile(batch_core, doc.source_profile)) return invalid;
            if (!equal(batch_core, doc.core_revision) and scope == .ordinary and
                !(epochs and gif and responseEpoch(doc.core_revision) and responseEpoch(batch_core))) return invalid;
            if (batch.observed_svg_occurrences != null and !sr_occurrences and !equal(batch_core, current_core) and !equal(batch_core, registration_core)) return invalid;
            const query = try generalWithEpoch(source, ns.wiki, ns.content_language, server, batch_core, epochs, scope);
            var tiff_companion: ?TiffCompanion = if (batch.tiff_metadata_response) |response| blk: {
                if (supplement or (!contract and !equal(doc.generator_sha256, file_generator_sha256))) return invalid;
                break :blk try TiffCompanion.init(temp, response, ns, server, batch_core, batch.requests.len, epochs,
                    if (scope == .rollout_base or scope == .mon_current) scope else .ordinary, try mediaRegistration(query, null));
            } else null;
            // Both SD capture roles at 2cc57e9 use the exact selected
            // extension set. Keep validation against that whole registration.
            _ = if (sd_local or sd_catalogue_batch) try mediaRegistrationForCore(query, null, selected_jpeg_core) else try mediaRegistration(query, null);
            const observed = try timestamp(try string(source, "curtimestamp"));
            if (observed.fraction.len != 0) return invalid;
            const pages = try field(query, "pages");
            if (pages != .array or pages.array.items.len > batch.requests.len) return invalid;
            for ([_][]const u8{ "interwiki", "converted" }) |name| {
                if (query.object.get(name)) |unsupported| if (nonempty(unsupported)) return invalid;
            }
            if (source.object.get("continue")) |continuation| {
                if (continuation != .object) return invalid;
                var entries = continuation.object.iterator();
                while (entries.next()) |entry| if (!equal(entry.key_ptr.*, "continue") and !equal(entry.key_ptr.*, "iicontinue") and !equal(entry.key_ptr.*, "iistart")) return invalid;
            }
            var mappings: std.StringHashMapUnmanaged([]const u8) = .empty;
            for ([_][]const u8{ "normalized", "redirects" }) |name| {
                const rows = query.object.get(name) orelse continue;
                if (rows != .array) return invalid;
                for (rows.array.items) |row| {
                    const from = try string(row, "from"); const to = try string(row, "to");
                    if (row.object.get("tofragment")) |fragment| if (nonempty(fragment)) return invalid;
                    const slot = try mappings.getOrPut(temp, from);
                    if (slot.found_existing and !equal(slot.value_ptr.*, to)) return invalid;
                    slot.value_ptr.* = to;
                }
            }
            var by_title: std.StringHashMapUnmanaged(Value) = .empty;
            for (pages.array.items) |page| {
                const title = try string(page, "title");
                const page_ns = try field(page, "ns");
                if (page_ns != .integer or page_ns.integer != 6 or hasHidden(page) or
                    page.object.contains("invalid") or page.object.contains("interwiki")) return invalid;
                const slot = try by_title.getOrPut(temp, title);
                if (slot.found_existing) return invalid;
                slot.value_ptr.* = page;
            }
            var used_pages: std.StringHashMapUnmanaged(void) = .empty;
            var used_requests: std.StringHashMapUnmanaged(void) = .empty;
            for (batch.requests, 0..) |requested, request_index| {
                location.* = .{ .stage = "request", .batch = batch_index, .request = request_index };

                const row = if (jpeg_supplement) null else facts.getPtr(requested) orelse return invalid;
                const fact = if (row) |entry| entry.fact else canonical_facts.get(requested) orelse return invalid;
                location.file = fact.requested_file;
                if ((try used_requests.getOrPut(temp, requested)).found_existing) return invalid;
                if (jpeg_supplement) {
                    if (!equal(requested, fact.canonical_file) or !canonical_facts.contains(requested) or
                        fact.state != .eligible or !equal(fact.mime, "image/jpeg") or !equal(fact.mediatype, "BITMAP")) return invalid;
                } else if (batch.observed_svg_width_px != null) {
                    if ((fact.observed_batch orelse return invalid) != batch_index or !row.?.base_seen) return invalid;
                } else if (batch.observed_svg_occurrences != null) {
                    if (!row.?.base_seen or !equal(requested, fact.canonical_file) or
                        fact.state != .eligible or !equal(fact.mime, "image/svg+xml") or !equal(fact.mediatype, "DRAWING")) return invalid;
                } else {
                    if (fact.batch != batch_index or row.?.base_seen) return invalid;
                    row.?.base_seen = true;
                    seen_count += 1;
                }
                var current = requested;
                var seen: [50][]const u8 = undefined;
                var count: usize = 0;
                while (mappings.get(current)) |next| {
                    if (equal(current, next)) break;
                    if (count == seen.len) return invalid;
                    for (seen[0..count]) |prior| if (equal(prior, current)) return invalid;
                    seen[count] = current; count += 1; current = next;
                }
                if (vietnamese_svg and (!equal(requested, current) or !equal(requested, fact.canonical_file))) return invalid;
                const page = by_title.get(current) orelse return invalid;
                _ = try used_pages.getOrPut(temp, current);
                const repository = try string(page, "imagerepository");
                const imageinfo = page.object.get("imageinfo");
                const no_info = imageinfo == null or imageinfo.? == .null;
                const redirect = if (page.object.get("redirect")) |flag| nonempty(flag) else false;
                if (scope == .hungarian_missing_ogg or scope == .greek_audio_ogg) {
                    if (mappings.count() != 0 or redirect or !std.mem.endsWith(u8, requested, ".ogg")) return invalid;
                    if (scope == .hungarian_missing_ogg) {
                        try occurrenceFlag(page, "missing", true);
                        if (!equal(repository, "") or imageinfo != null or page.object.contains("known")) return invalid;
                    } else {
                        try occurrenceFlag(page, "known", true);
                        if (!equal(repository, "shared") or no_info) return invalid;
                    }
                }
                if (equal(repository, "") and no_info and !redirect) {
                    if (supplement) return invalid;
                    if (vietnamese_svg) {
                        const missing = page.object.get("missing") orelse return invalid;
                        if (missing != .bool or !missing.bool or imageinfo != null) return invalid;
                    }
                    const missing_canonical = try canonicalFile(temp, ns, current);
                    if (fact.state != .missing or !equal(fact.canonical_file, missing_canonical) or fact.original_width != 0 or fact.original_height != 0 or
                        fact.file_sha1.len != 0 or fact.file_timestamp.len != 0 or fact.mime.len != 0 or fact.mediatype.len != 0 or fact.observed_svg_width_px != null) return invalid;
                    const prior = try canonical_facts.getOrPut(a, fact.canonical_file);
                    if (prior.found_existing and !sameFileFact(prior.value_ptr.*.*, fact.*)) return invalid;
                    prior.value_ptr.* = fact;
                    // Keep legacy empty-repository replay unchanged, but only an
                    // explicit formatversion=2 missing flag grants this new fact.
                    if (page.object.get("missing")) |missing| {
                        if (missing == .bool and missing.bool) {
                            try missing_files.put(a, fact.requested_file, {});
                            try missing_files.put(a, fact.canonical_file, {});
                        }
                    }
                    continue;
                }
                if ((!equal(repository, "shared") and !equal(repository, "local")) or imageinfo == null) return invalid;
                const info = imageinfo.?;
                if (info != .array or info.array.items.len != 1) return invalid;
                const image = info.array.items[0];
                if (hasHidden(image)) return invalid;
                const width_value = try field(image, "width"); const height_value = try field(image, "height");
                if (width_value != .integer or height_value != .integer) return invalid;
                const width = std.math.cast(u32, width_value.integer) orelse return invalid;
                const height = std.math.cast(u32, height_value.integer) orelse return invalid;
                const original_title = try string(image, "canonicaltitle");
                if (scope == .greek_audio_ogg and (!std.ascii.eqlIgnoreCase(requested, original_title) or
                    width != 0 or height != 0 or !equal(try string(image, "mime"), "application/ogg") or
                    !equal(try string(image, "mediatype"), "AUDIO"))) return invalid;
                if (scope == .selected_jpeg and (!equal(requested, original_title) or
                    !equal(requested, current) or !try jpegUnrotatedMetadata(temp, image))) return invalid;
                const canonical = try canonicalFile(temp, ns, original_title);
                if (!equal(canonical, fact.canonical_file) or !equal(try string(image, "sha1"), fact.file_sha1) or
                    !equal(try string(image, "timestamp"), fact.file_timestamp) or !lowerHex(fact.file_sha1, 40) or
                    !notAfter(try timestamp(fact.file_timestamp), observed) or width != fact.original_width or height != fact.original_height or
                    !equal(try string(image, "mime"), fact.mime) or !equal(try string(image, "mediatype"), fact.mediatype) or
                    !nonnegativeInteger(try field(image, "size"))) return invalid;
                if (fact.mime.len == 0) return invalid;
                if (vietnamese_svg and (!equal(fact.mime, "image/svg+xml") or !equal(fact.mediatype, "DRAWING") or width == 0 or height == 0)) return invalid;
                const media_types = [_][]const u8{ "UNKNOWN", "BITMAP", "DRAWING", "AUDIO", "VIDEO", "MULTIMEDIA", "OFFICE", "TEXT", "EXECUTABLE", "ARCHIVE", "3D" };
                var known_media_type = false;
                for (media_types) |name| if (equal(name, fact.mediatype)) { known_media_type = true; break; };
                if (!known_media_type) return invalid;
                var eligible = width > 0 and height > 0;
                var default_page = false;
                if (if (webp and (equal(batch_core, current_core) or scope == .it_current) and equal(fact.mime, webp_handler.mime)) @as(?HandlerFamily, webp_handler)
                    else if (gif and equal(fact.mime, gif_handler.mime)) @as(?HandlerFamily, gif_handler)
                    else if ((sd_catalogue or gom_current) and equal(fact.mime, "image/tiff")) null else handlerFamily(fact.mime)) |family| {
                    if (!equal(family.mediatype, fact.mediatype)) return invalid;
                    if (equal(fact.mime, "image/webp")) {
                        staticWebPAxes(temp, image, width, height) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => eligible = false,
                        };
                    }
                    if (equal(fact.mime, "image/tiff")) {
                        const tiff_info = if (tiff_companion) |*companion|
                            try companion.matchingInfo(temp, ns, requested, repository, image) else image;
                        tiffPageAxesIn(temp, tiff_info, width, height, decimal_tiff_axes, decimal_tiff_page) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {
                                eligible = false;
                                if (default_tiff_page and width > 0 and height > 0) {
                                    default_page = true;
                                    tiffDefaultPageAxes(temp, tiff_info, width, height) catch |default_err| switch (default_err) {
                                        error.OutOfMemory => return error.OutOfMemory,
                                        else => default_page = false,
                                    };
                                }
                            },
                        };
                    }
                } else eligible = false;
                if (fact.state != (if (eligible) FileState.eligible else if (default_page) FileState.tiff_default_page else FileState.unsupported)) return invalid;
                if (batch.observed_svg_width_px) |observed_width| {
                    if (equal(batch_core, wmf5_imageinfo_core) and !equal(try string(image, "thumbmime"), "image/png")) return invalid;
                    if (!eligible or fact.observed_svg_width_px != observed_width or
                        observedSvgWidth(image, fact.mime, fact.mediatype, width, height) != observed_width) return invalid;
                    const observed_slot = try used_observations.getOrPut(a, fact.canonical_file);
                    if (observed_slot.found_existing) return invalid;
                    observed_slot.value_ptr.* = @intCast(batch_index);
                }
                var shared_key = false;
                if (!supplement and !redirect and equal(current, requested) and fact.state == .eligible and
                    equal(fact.mime, "image/png") and equal(fact.mediatype, "BITMAP") and
                    !(ns.byId(6) orelse return invalid).is_capitalized)
                {
                    if (equal(repository, "local") and equal(canonical, requested) and !page.object.contains("missing")) {
                        if (page.object.get("pageid")) |id| row.?.local_png = id == .integer and id.integer > 0;
                    } else if (equal(repository, "shared") and sharedPngKey(requested, canonical, page)) {
                        if (facts.get(canonical)) |local| shared_key = local.local_png;
                    }
                }
                const prior = try canonical_facts.getOrPut(a, if (shared_key) fact.requested_file else fact.canonical_file);
                if (prior.found_existing and !sameFileFact(prior.value_ptr.*.*, fact.*)) return invalid;
                prior.value_ptr.* = fact;
                if (jpeg_supplement) {
                    const proof = jpeg_evidence.getPtr(fact.canonical_file) orelse return invalid;
                    if (!proof.omitted or proof.veto or proof.supplemented or
                        !equal(proof.repository, repository) or proof.size != (try field(image, "size")).integer or
                        !try jpegUnrotatedMetadata(temp, image)) return invalid;
                    proof.supplemented = true;
                    try jpeg_width_proofs.put(a, fact.canonical_file, true);
                    continue;
                }
                if (supplement) continue;
                if (wmf9 and (equal(fact.mime, "image/x-xcf") or equal(fact.mime, webp_handler.mime))) {
                    const proven = if (equal(fact.mime, webp_handler.mime))
                        try webpThumbnailAxes(temp, fact.*, batch_core, repository, image)
                    else xcfThumbnailAxes(fact.*, batch_core, repository, image);
                    const proof = try thumbnail_width_proofs.getOrPut(a, fact.canonical_file);
                    proof.value_ptr.* = if (proof.found_existing) proof.value_ptr.* and proven else proven;
                }
                if (equal(fact.mime, "application/sla") and equal(fact.mediatype, "3D")) {
                    // mediaRegistration already authenticated the entire set.
                    // Italian WMF5 87f + ThreeD43498 keeps the same STL handler,
                    // thumbnail wrapper, badge and parser style hook as f458 +
                    // ThreeD59f. This covers only the selected static poster.
                    // Simple's WMF9 stream authenticates ThreeD 490b98a8.
                    // Its full-page observation separately proves the PNG,
                    // checked 4:3 box, wrapper, label and stylesheet set.
                    // Same WMF9 ThreeD registration on Shan. The page book
                    // independently checks its three stylesheets and label.
                    const poster_epoch = equal(batch_core, current_core) or
                        (wmf9 and equal(batch_core, wmf9_core) and shanThumbnailSite(ns) and equal(ns.content_language, "shn")) or
                        (italian_wmf5_document and equal(batch_core, wmf5_imageinfo_core)) or
                        (wmf9 and equal(batch_core, wmf9_core) and equal(ns.wiki, "simplewiktionary") and
                            equal(ns.content_language, "en"));
                    const proven = gif and poster_epoch and
                        fact.state == .unsupported and width == 5120 and height == 2880 and
                        std.ascii.endsWithIgnoreCase(fact.canonical_file, ".stl");
                    const proof = try static_poster_proofs.getOrPut(a, fact.canonical_file);
                    proof.value_ptr.* = if (proof.found_existing) proof.value_ptr.* and proven else proven;
                }
                if (equal(fact.mime, "image/svg+xml") and equal(fact.mediatype, "DRAWING")) {
                    // validateFileSource already checked the independent defaults
                    // epoch. This model belongs to the authenticated file profile
                    // and each base response; Book binds actual defaults and raster.
                    // WMF9 changes only the metadata conversion table storage in
                    // SvgHandler. Require every batch to match the same revision.
                    const proven = eligible and gif and equal(batch_core, doc.core_revision) and
                        (equal(doc.core_revision, current_core) or equal(doc.core_revision, wmf9_core));
                    const proof = try svg_language_model_proofs.getOrPut(a, fact.canonical_file);
                    // An alias cannot hide a response from an unproved epoch.
                    proof.value_ptr.* = if (proof.found_existing) proof.value_ptr.* and proven else proven;
                }
                if (!eligible and !default_page) continue;
                const jpeg_epoch = scope == .wmf9_sql or scope == .dated_sql or scope == .it_current or scope == .sd_current_jpeg or sr_jpeg_epoch or equal(batch_core, current_core) or (epochs and responseEpoch(batch_core)) or
                    (italian_wmf5_document and equal(batch_core, wmf5_imageinfo_core) and scope == .ordinary);
                if ((jpeg_epoch or italian_wmf5_document) and equal(fact.mime, "image/jpeg")) {
                    // Keep every IT alias in the existing AND proof, even if
                    // a future admitted base epoch cannot supply JPEG authority.
                    const proven = jpeg_epoch and try jpegUnrotatedMetadata(temp, image);
                    if (scope == .sd_current_jpeg and !sd_catalogue_batch and
                        (!proven or !equal(repository, if (sd_local) "local" else "shared"))) return invalid;
                    const evidence = try jpeg_evidence.getOrPut(a, fact.canonical_file);
                    const size = (try field(image, "size")).integer;
                    if (evidence.found_existing) {
                        if (!equal(evidence.value_ptr.repository, repository) or evidence.value_ptr.size != size) return invalid;
                    } else evidence.value_ptr.* = .{ .repository = try a.dupe(u8, repository), .size = size };
                    evidence.value_ptr.omitted = evidence.value_ptr.omitted or !image.object.contains("metadata");
                    evidence.value_ptr.veto = evidence.value_ptr.veto or (image.object.contains("metadata") and !proven);
                    // This epoch requires a separate, matched positive JPEG receipt.
                    if (!sr_jpeg_epoch) {
                        const proof = try jpeg_width_proofs.getOrPut(a, fact.canonical_file);
                        // Ordinary rows keep the original all-alias rule. Only a
                        // separate exact-file supplement can fill omitted metadata;
                        // a present malformed/rotated map always vetoes that route.
                        proof.value_ptr.* = if (proof.found_existing) proof.value_ptr.* and proven else proven;
                    }
                }
                for ([_][]const u8{ fact.requested_file, fact.canonical_file }) |key| {
                    if (shared_key and equal(key, fact.canonical_file)) continue;
                    const record: Record = .{ .canonical_file = key, .file_sha1 = fact.file_sha1,
                        .file_timestamp = fact.file_timestamp, .original_width = width, .original_height = height,
                        .format = .thumbnail, .width_px = fact.observed_svg_width_px orelse width, .height_px = null, .sizing = .requested_fit,
                        .proof_kind = if (default_page) "file-tiff-default-first-page-width-bound" else if (fact.observed_svg_width_px != null) "file-svg-observed-thumbnail-width" else "file-logical-axes-width-bound" };
                    const slot = try authorities.getOrPut(a, key);
                    if (slot.found_existing and (slot.value_ptr.original_width != width or slot.value_ptr.original_height != height or
                        slot.value_ptr.width_px != record.width_px or !equal(slot.value_ptr.proof_kind, record.proof_kind) or
                        !equal(slot.value_ptr.file_sha1, fact.file_sha1) or !equal(slot.value_ptr.file_timestamp, fact.file_timestamp))) return invalid;
                    slot.value_ptr.* = record;
                }
            }
            location.* = .{ .stage = "batch_finish", .batch = batch_index };
            if (tiff_companion) |*companion| try companion.finish();
            if (used_pages.count() != by_title.count()) return invalid;
            if (batch.observed_svg_occurrences) |observations| {
                const binding = if (sr_occurrences) SvgHeightReceiptBinding.init(batch.response, observed) else null;
                var observed_files: std.StringHashMapUnmanaged(void) = .empty;
                for (observations) |raw_observation| {
                    const parsed = try parseSvgHeightObservation(temp, ns, server, raw_observation, binding);
                    if (!used_requests.contains(parsed.canonical_file)) return invalid;
                    const fact = (facts.get(parsed.canonical_file) orelse return invalid).fact;
                    if (!equal(fact.requested_file, fact.canonical_file)) return invalid;
                    const key = try svgHeightKey(temp, doc.wiki, parsed.title, parsed.canonical_file, parsed.options, parsed.height);
                    const declared = declared_heights.get(key) orelse return invalid;
                    if (declared.batch != batch_index) return invalid;
                    const width = observedSvgHtml(temp, ns, parsed.html, fact.canonical_file, fact.original_width, fact.original_height, parsed.height) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory, else => return invalid,
                    };
                    if (width != declared.observed_width_px) return invalid;
                    const slot = try height_occurrences.getOrPut(a, try a.dupe(u8, key));
                    if (slot.found_existing) return invalid;
                    slot.value_ptr.* = .{ .width_bound = svgHeightWidthBound(fact.original_width, fact.original_height, parsed.height) orelse return invalid, .observation = declared };
                    _ = try observed_files.getOrPut(temp, fact.requested_file);
                }
                if (observed_files.count() != used_requests.count()) return invalid;
            }
        }
        _ = scratch.reset(.free_all);
        location.* = .{ .stage = "coverage" };
        try batches.finish();
        if (used_vietnamese_svg != vietnameseDefaults(doc.source_profile, doc.core_revision) or
            seen_count != facts.count() or declared_heights.count() != height_occurrences.count()) return invalid;
        for (doc.records, 0..) |fact, index| {
            location.* = .{ .stage = "fact_consistency", .record = index, .file = fact.requested_file };

            if (fact.observed_batch) |observed_batch| {
                if (used_observations.get(fact.canonical_file) != observed_batch) return invalid;
            }
            if (canonical_facts.get(fact.requested_file)) |canonical| {
                if (!sameFileFact(canonical.*, fact)) return invalid;
            }
        }
        location.* = .{ .stage = "resolved_records" };
        var static_poster_files: std.StringHashMapUnmanaged(*const FileFact) = .empty;
        for (doc.records) |*fact| {
            // Wait for all aliases to agree. The unsupported state keeps the
            // parallel height/intrinsic classification at .none.
            if (thumbnail_width_proofs.get(fact.canonical_file) orelse false) {
                for ([_][]const u8{ fact.requested_file, fact.canonical_file }) |key| {
                    const suffix: []const u8 = if (equal(fact.mime, webp_handler.mime)) ".webp" else ".xcf";
                    if (!std.ascii.endsWithIgnoreCase(key, suffix)) continue;
                    const slot = try authorities.getOrPut(a, key);
                    if (!slot.found_existing) slot.value_ptr.* = boundedThumbnailRecord(fact.*, key);
                }
            }
            if (!(static_poster_proofs.get(fact.canonical_file) orelse false)) continue;
            try static_poster_files.put(a, fact.requested_file, fact);
            try static_poster_files.put(a, fact.canonical_file, fact);
        }
        var records: std.ArrayList(Record) = .empty;
        var values = authorities.valueIterator();
        while (values.next()) |record| try records.append(a, record.*);
        std.mem.sort(Record, records.items, {}, struct {
            fn less(_: void, left: Record, right: Record) bool { return std.mem.order(u8, left.canonical_file, right.canonical_file) == .lt; }
        }.less);
        const resolved_files = try a.alloc([]const u8, records.items.len);
        const height_bounds = try a.alloc(HeightBound, records.items.len);
        var thumbnail_tiffs: std.ArrayList(usize) = .empty;
        const svg_languages = try a.alloc(bool, records.items.len);
        const nah_exact_original = jpeg_files != null and equal(ns.wiki, "nahwiktionary") and
            digestMatches(site, "4b6c093bbc67754eef25200429e394ffceda7abcc2a222fd936799f9e25eb448");
        var intrinsic_only_jpeg_index: ?usize = null;
        for (records.items, resolved_files, height_bounds, svg_languages, 0..) |record, *resolved, *bound, *svg_language, index| {
            const fact = if (facts.get(record.canonical_file)) |entry| entry.fact else canonical_facts.get(record.canonical_file) orelse return invalid;
            resolved.* = fact.canonical_file;
            // The selected replay already validated unrotated metadata and
            // original axes. The exact Commons original confirms only
            // intrinsic size, leaving width and framed proofs separate.
            if (nah_exact_original and equal(record.canonical_file, fact.canonical_file) and
                equal(fact.file_sha1, "66a41324e5716562516050505ce4b279e335380a")) intrinsic_only_jpeg_index = index;
            svg_language.* = svg_language_model_proofs.get(fact.canonical_file) orelse false;
            if (tiffAnchorSite(ns) and fact.state == .eligible and
                equal(fact.mime, "image/tiff") and equal(fact.mediatype, "BITMAP"))
                try thumbnail_tiffs.append(a, index);
            // GIFHandler inherits bitmap dimensions. Animation frame selection
            // does not change this box; no animation or pixel authority is stored.
            // The ordinary SVG resolver retains its redundant-height rule.
            // The separate authored-box callback requires its own numeric
            // proof; this classification grants no height-only sizing or cap.
            bound.* = if (fact.state != .eligible) .none
                else if (equal(fact.mime, "image/svg+xml") and equal(fact.mediatype, "DRAWING")) .svg_redundant_height
                else if (!equal(fact.mediatype, "BITMAP")) .none
                else if (equal(fact.mime, "image/png")) .png
                else if (equal(fact.mime, "image/jpeg")) (if (jpeg_width_proofs.get(fact.canonical_file) orelse false) .jpeg_unrotated else .bitmap)
                else if (gif and equal(fact.mime, "image/gif")) .gif
                else if (webp and equal(fact.mime, "image/webp")) .webp else .none;
        }
        location.* = .{ .stage = "image_map_policy" };
        // Finish arena-backed policy parsing before transferring its state.
        const image_map_no_link_policy = equal(doc.core_revision, "f45897451256aa3799aecc5d7ee320ade22beaec") and
            try imageMapNoLinkPolicy(a, site, ns);
        return .{ .arena = arena.*, .namespace_catalog = ns, .records = records.items,
            .file_authority = true, .it_inventory = it_current, .resolved_files = resolved_files, .missing_files = missing_files, .height_bound_records = height_bounds, .height_occurrences = height_occurrences,
            .static_poster_files = static_poster_files, .svg_language_file_models = svg_languages,
            .intrinsic_only_jpeg_index = intrinsic_only_jpeg_index,
            .thumbnail_tiff_indices = thumbnail_tiffs.items,
            .description_defaults = if (wmf9 and batches.streamed_v6 and gif and !webp and doc.records.len != 0) defaults.sha256 else null,
            .reviewed_thumbnail_site = if (equal(ns.dump_date, "20261201"))
                equal(doc.core_revision, wmf9_core) and
                ((equal(ns.wiki, "gdwiktionary") and digestMatches(site, "ff506d78b2f1e40e260333834552e32b71b803458886e093c7493dc3271d5271")) or
                 (equal(ns.wiki, "tlwiktionary") and digestMatches(site, "66aa6fd6c8822cee3057ca7d4d06e7c07398ae7cafa5148d8353a403e55b8b7f")) or
                 (equal(ns.wiki, "shnwiktionary") and digestMatches(site, "43b7282c15b3296cf71c065b983524e377bd14cf9fab46b50e8d46e6f2afe2d3")) or
                 (equal(ns.wiki, "ckbwiktionary") and digestMatches(site, "c2513500fbcc6187675931c7e5fbfc50442168ef5738b821020669ac3f71dcce")) or
                 (equal(ns.wiki, "hsbwiktionary") and digestMatches(site, "60e67d10cc2725635695d245b8b50ccbf8d637689db477b1c7b613131a433535")))
            else equal(ns.dump_date, "20261001") and
                ((equal(doc.core_revision, current_core) and equal(ns.wiki, "viwiktionary") and
                digestMatches(site, "57cd978150654f7298d9343d8cf6c69d3c1f03b160cbb042589774b17c02b83c")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "enwiktionary") and
                digestMatches(site, "99425e39c3331add2841a05ab45fa3731506476f5e8d83bc6486bbaa321bd94b")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "thwiktionary") and
                digestMatches(site, "58bf6d924f40fbdee627df562b1f9da69b17e62e01a95184698c50ac0a7f44be")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "ckbwiktionary") and
                digestMatches(site, "8873ba247fcc951ab30227c35190226e3ed9a057f57d2c5b9a10ea4fa852f62b")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "gdwiktionary") and
                digestMatches(site, "8d1b3d078bf7794bcdef807dace9f67b3f7ad163af7a417d87e5fcc877692ccc")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "tlwiktionary") and
                digestMatches(site, "af534660d40b828fdbd8d40407477f7be3baf93643f675b90973bf981c50230b")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "shnwiktionary") and
                digestMatches(site, "c68f439890bf5695a8e8796820adff6ad6b90213e7e0a445d38b568166d389a1")) or
                (equal(doc.core_revision, wmf9_core) and equal(ns.wiki, "hsbwiktionary") and
                digestMatches(site, "985ea9335c0ee8a9264ec3db783dbf46e3e8e6e21a22e369e7bd82ab38ed86d8"))),
            .image_map_no_link_policy = image_map_no_link_policy };
    }
    // This does not authorize an upload destination, placeholder dimensions,
    // stylesheet effects, or a successful image. Those need separate evidence.
    pub fn isMissingFile(raw: ?*const anyopaque, a: A, file: []const u8) A.Error!bool {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return false));
        if (!self.file_authority and !self.measured_thumbnail_only) return false;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer a.free(canonical);
        return self.missing_files.contains(canonical);
    }
    // This checks only the source/file model. It must not be installed as a
    // producer callback: Book must first prove the actual language raster.
    pub fn resolveSvgLanguageModel(raw: ?*const anyopaque, a: A, file: []const u8, language: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.FigureSizingPolicy {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (!self.file_authority or format_value != .thumbnail or width == null or width.? == 0 or
            !encoder.presentation_compile.validSvgRasterLanguage(language)) return null;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory, else => return null,
        };
        defer a.free(canonical);
        var lo: usize = 0; var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid].canonical_file, canonical) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo >= self.records.len or lo >= self.svg_language_file_models.len or !self.svg_language_file_models[lo] or
            !equal(self.records[lo].canonical_file, canonical) or width.? > self.records[lo].original_width) return null;
        // Language selects raster content, not logical axes. Never reuse an
        // unqualified observed upfit for another language; ordinary bounds,
        // including the redundant-height restriction, still apply below.
        return resolveScoped(raw, a, file, format_value, width, height, false, false);
    }

    pub fn resolveHeightOccurrence(raw: ?*const anyopaque, a: A, wiki: []const u8, title: []const u8, file: []const u8, format_value: types.FigureFormat, options: []const u8, height: u32) A.Error!?u32 {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (!self.file_authority or format_value != .thumbnail or !equal(wiki, self.namespace_catalog.wiki)) return null;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory, else => return null };
        defer a.free(canonical);
        const key = svgHeightKey(a, wiki, title, canonical, options, height) catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory, else => return null };
        defer a.free(key);
        const authority = self.height_occurrences.get(key) orelse return null;
        return authority.width_bound;
    }
    // The full original index binds the dated namespace-zero source scope.
    // The selected deployment, hashed source roles and both renderer paths are
    // identified by the site/profile evidence; a new source stays unqualified.
    pub fn defaultThumbnailPageIndex(self: *const Registry, page_index: []const u8, defaults_sha256: ?[32]u8) bool {
        if (!self.reviewed_thumbnail_site or !self.file_authority) return false;
        const defaults = defaults_sha256 orelse return false;
        // The three JPEG description links in Gaelic bean r67307 all
        // carry class and href only, with no Cite rel attribute.
        if (equal(self.namespace_catalog.wiki, "gdwiktionary") and equal(self.namespace_catalog.dump_date, "20261201"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "ba371ca4821670275fd408a28971f4fc579e18654965c7c9cece4e241b106b5e") and
                digestMatches(page_index, "20c2983ed69f7ae4738aca5f679944721ea0568f1116a05d12f7281fe0a4479c");
        if (equal(self.namespace_catalog.wiki, "gdwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "2b8545f7461001048ed05a3ead79de72fdd8074bf118b1495bac041f91e25743") and
                digestMatches(page_index, "ab967359ff4899ad26e4863718563eef6a2288459f5f9ab7a5cb5f44543cfefd");
        // Tagalog simbahan r161761 has a default description link with
        // only class and href. Bind the dated defaults and index together.
        if (equal(self.namespace_catalog.wiki, "tlwiktionary") and equal(self.namespace_catalog.dump_date, "20261201"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "cc171dd74fb31b84b4207e409203f1b5d7c534bb368e80df816044ebcbb72c49") and
                digestMatches(page_index, "ca9af49bd7cee424bf4dc1f0fedcbd269b33c08d064e1f95d222c0c90de6a799");
        if (equal(self.namespace_catalog.wiki, "tlwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "5d1f92c77da2ccdb88c5ac16b5fd42de11425a6b28873ac8918ca23fbab3638f") and
                digestMatches(page_index, "165ca373c5fbab351541c143e852ad344a6d181eaab3d4fbf5f6c1109fa8ac1a");
        // HSB has the same Cite selector. The pinned maćeršćina r18318
        // thumbnail links to Dataja:Ana_Dili.JPG without a rel attribute.
        if (equal(self.namespace_catalog.wiki, "hsbwiktionary") and equal(self.namespace_catalog.dump_date, "20261201"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "6731bc9ad45f720489de43d72850ef394c3727e29887f95efcc796a386558f97") and
                digestMatches(page_index, "d000b178685fa9ebb21b9c19e99f809f7806964e7a17be7c70f16b26fbd2d8fa");
        if (equal(self.namespace_catalog.wiki, "hsbwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "0386c91998e8eb9fb45e39ac3ae2f3e65ecae66a27bb292a3affb07320b45b21") and
                digestMatches(page_index, "043b8e8eda895156e8ee28689948751f73dfc9d947f6f43a199e2b6ccb3eacd7");
        // Shan r247255 (right) and r247161 (default) both have a
        // description link with class and href only, without Cite rel.
        if (equal(self.namespace_catalog.wiki, "shnwiktionary") and equal(self.namespace_catalog.dump_date, "20261201"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "529ec33cd296caed64816f3787e527c2a19e40532f5643bd47727c1e1cd1689c") and
                digestMatches(page_index, "02ce891029d4daab2fa04fdc4fd3a231e0d029a84152d9afe12dcddeaf6df424");
        // Shan uses the same core description-link path and Cite selector.
        if (equal(self.namespace_catalog.wiki, "shnwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "01d5ecf5fc1dae1c6851b15c6ac54ead72baf79bc9c0fff2d27c296926d080df") and
                digestMatches(page_index, "b8ad1bd9f0446a730a82fb9b7f0097d579157376758477dd3054e2c6a5953ba6");
        // English Gadget-Site.css r89309668 targets a[ rel="mw:referencedBy"]::before.
        // At WMF9, the ordinary thumbnail description link omits rel, as
        // observed on portmanteau r92932270 (Belber Doctor Bag.jpg).
        if (equal(self.namespace_catalog.wiki, "enwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "6a4f4f88556c4709159e2eb8836e6e8e74f5ed22cfb73e9c0e8b47b872e0d7db") and
                digestMatches(page_index, "862826e2c07d3d0af5efb0e47eb331f86c0609866e77a8dacddc6ef8bf5c33ee");
        // Thai Gadget-Site.css r5760257 selects Cite rel and button role.
        // Bind the default raster description link to this exact source.
        if (equal(self.namespace_catalog.wiki, "thwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "0b0a2cbad130729410e8cfbc2a267c6c4c26a3d83e7f62ba49b3275bfcf80600") and
                digestMatches(page_index, "148324bfbcfe569c0dce452c7eb70ab180b76b0a7a5373fc100df8156aad01d6");
        // CKB Common.css tests a[rel="mw:referencedBy"]::before. At core
        // 1926376d, ThumbnailImage::toHtml and getDescLinkAttribs omit rel
        // on ordinary description links. Confirmed on Anemone r39105,
        // bento r44425 and Isthmus r40076 (JPEG, PNG and SVG).
        if (equal(self.namespace_catalog.wiki, "ckbwiktionary") and equal(self.namespace_catalog.dump_date, "20261201"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "ba13114ca92e9abb92ab881e95b3bfc026a65743713cf0d7638bc527c929afdd") and
                digestMatches(page_index, "fb3535109df758124302682bca1a4b46a9f426f89b60c8a0a07f907a9c20947e");
        if (equal(self.namespace_catalog.wiki, "ckbwiktionary"))
            return equal(&std.fmt.bytesToHex(defaults, .lower), "c2762e77bfd6358c1a44d2f0137f72b8352dabedf4e5900da8f96b526a168d17") and
                digestMatches(page_index, "c258ccc94e31fa3f3dbb796e63cbaad3efb24acfe294415411438b4a82f271bb");
        return equal(&std.fmt.bytesToHex(defaults, .lower), "eb0dd59011bfb846be294843217806fa3c2de3eeec75d24fb9960eb083d19efc") and
            digestMatches(page_index, "c5194890c97c8b6412ba9fb4aee75834c9bd30c29db56c4519d27bbacfb40690");
    }

    // Shan r238573 (SVG) and r82041 (TIFF) also emit class + href
    // only. This proves the description link, never media dimensions.
    fn tiffAnchorSite(ns: *const namespaces.Registry) bool {
        return equal(ns.wiki, "ckbwiktionary") or shanThumbnailSite(ns) or
            (equal(ns.wiki, "tlwiktionary") and equal(ns.dump_date, "20261201") and equal(ns.content_language, "tl"));
    }

    fn shanThumbnailSite(ns: *const namespaces.Registry) bool {
        return equal(ns.wiki, "shnwiktionary") and equal(ns.dump_date, "20261201");
    }

    pub fn defaultThumbnailFile(raw: ?*const anyopaque, a: A, file: []const u8) A.Error!bool {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return false));
        if (!self.reviewed_thumbnail_site) return false;
        return self.thumbnailFile(a, file, false);
    }

    pub fn descriptionDefaultsMatch(self: *const Registry, digest: ?[32]u8) bool {
        return self.file_authority and std.mem.eql(u8, &(self.description_defaults orelse return false), &(digest orelse return false));
    }

    pub fn descriptionFile(raw: ?*const anyopaque, a: A, file: []const u8) A.Error!bool {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return false));
        if (self.description_defaults == null) return false;
        return self.thumbnailFile(a, file, true);
    }

    fn thumbnailFile(self: *const Registry, a: A, file: []const u8, ordinary: bool) A.Error!bool {
        if (!self.file_authority or self.height_bound_records.len != self.records.len) return false;
        const key = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory, else => return false,
        };
        defer a.free(key);
        var lo: usize = 0;
        var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.records[mid].canonical_file, key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return switch (self.height_bound_records[mid]) {
                    // GD Ierland r67014 and Alba r88843 also emit default
                    // SVG description links with only href and class.
                    .svg_redundant_height => ordinary or shanThumbnailSite(self.namespace_catalog) or equal(self.namespace_catalog.wiki, "ckbwiktionary") or
                        (equal(self.namespace_catalog.wiki, "tlwiktionary") and equal(self.namespace_catalog.dump_date, "20261201")) or
                        equal(self.namespace_catalog.wiki, "gdwiktionary") or equal(self.namespace_catalog.wiki, "hsbwiktionary"),
                    // Shan cropped uses the WMF9 WebP width-only replay.
                    // Keep .none for all intrinsic and height queries.
                    .none => if (ordinary) false else (tiffAnchorSite(self.namespace_catalog) and
                        std.mem.indexOfScalar(usize, self.thumbnail_tiff_indices, mid) != null) or
                        (shanThumbnailSite(self.namespace_catalog) and equal(self.records[mid].proof_kind, "file-webp-thumbnail-width-bound")),
                    .webp => false,
                    .bitmap, .jpeg_unrotated, .png, .gif => true,
                },
            }
        }
        return false;
    }

    pub fn resolveHeightOnlyWidth(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, height: u32) A.Error!?u32 {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (self.it_inventory) return null;
        if (!self.file_authority or format_value != .thumbnail or height == 0) return null;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory, else => return null,
        };
        defer a.free(canonical);
        var lo: usize = 0; var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid].canonical_file, canonical) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo < self.records.len and lo < self.height_bound_records.len and self.height_bound_records[lo] != .none and
            self.height_bound_records[lo] != .svg_redundant_height and
            equal(self.records[lo].canonical_file, canonical)) return self.records[lo].original_width;
        return null;
    }
    fn rasterGeometryIndex(self: *const Registry, a: A, file: []const u8, allow_intrinsic_only: bool) A.Error!?usize {
        if (self.it_inventory) return null;
        if (!self.file_authority) return null;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory, else => return null,
        };
        defer a.free(canonical);
        var lo: usize = 0; var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid].canonical_file, canonical) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo < self.records.len and lo < self.height_bound_records.len and (self.height_bound_records[lo] == .png or self.height_bound_records[lo] == .gif or self.height_bound_records[lo] == .webp or self.height_bound_records[lo] == .jpeg_unrotated or
            (allow_intrinsic_only and self.intrinsic_only_jpeg_index == lo)) and
            equal(self.records[lo].canonical_file, canonical)) return lo;
        return null;
    }

    pub fn resolveWidthLimit(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat) A.Error!?u32 {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (format_value != .thumbnail) return null;
        const i = try self.rasterGeometryIndex(a, file, false) orelse return null;
        return self.records[i].original_width;
    }

    pub fn resolveIntrinsicSize(raw: ?*const anyopaque, a: A, file: []const u8) A.Error!?types.FigureIntrinsicSize {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (self.height_bound_records.len != self.records.len) return null;
        const format = types.figureRasterFormat(file) orelse return null;
        const i = try self.rasterGeometryIndex(a, file, format == .jpeg) orelse return null;
        const evidence: HeightBound = switch (format) { .jpeg => .jpeg_unrotated, .png => .png, .gif => .gif, .webp => .webp };
        if (self.height_bound_records[i] != evidence and
            !(format == .jpeg and self.intrinsic_only_jpeg_index == i)) return null;
        const record = self.records[i];
        const size: types.FigureIntrinsicSize = .{ .width_px = record.original_width, .height_px = record.original_height };
        return if (size.valid()) size else null;
    }
    // The normal loader supplies an authenticated, already-resolved content-
    // language message. Null remains distinct from an intentionally empty V row.
    pub fn bindStaticPosterLabel(self: *Registry, label: []const u8) A.Error!void {
        self.static_poster_label = try self.arena.allocator().dupe(u8, label);
    }
    // Resolve only an explicitly present content-language row or its recorded
    // ordered fallback rows. Missing rows are not equivalent to explicit M;
    // no implicit English/default label is created. The selected full-page
    // observation must independently match this exact plain label later.
    pub fn bindStaticPosterMessages(self: *Registry, a: A, message_bytes: []const u8, fallback_bytes: []const u8) !void {
        self.static_poster_label = null;
        const rows = namespaces.interface_messages;
        const identity: rows.Identity = .{ .wiki = self.namespace_catalog.wiki,
            .dump_date = self.namespace_catalog.dump_date, .content_language = self.namespace_catalog.content_language };
        var messages = try rows.parseAlloc(a, message_bytes, identity, true);
        defer rows.deinit(a, &messages);
        var fallbacks = try rows.parseFallbacksAlloc(a, fallback_bytes, identity);
        defer rows.deinitFallbacks(a, &fallbacks);
        const languages = fallbacks.get(identity.content_language) orelse return error.InterfaceMessageSnapshotMissing;
        var index: usize = 0;
        while (index <= languages.len) : (index += 1) {
            const language = if (index == 0) identity.content_language else languages[index - 1];
            const key = try rows.lookupKeyAlloc(a, language, "3d-badge-text");
            defer a.free(key);
            const entry = messages.get(key) orelse return error.InterfaceMessageSnapshotMissing;
            if (entry.source_raw) |label| {
                // This closed literal branch cannot emulate message expansion,
                // escaped TSV text, HTML, or parameter/grammar substitution.
                if (!std.unicode.utf8ValidateSlice(label) or std.mem.indexOfAny(u8, label, "\\{}$<>&") != null)
                    return error.UnsupportedStaticPosterMessage;
                for (label) |byte| if (byte < 0x20 or byte == 0x7f) return error.UnsupportedStaticPosterMessage;
                try self.bindStaticPosterLabel(label);
                return;
            }
        }
        return error.InterfaceMessageSnapshotMissing;
    }
    // DC78 ImageMap::render checks bracket-link syntax before coordinates;
    // error() uses the selected interface message and the physical input line.
    // The full source body is pinned independently of file-handler registration.
    fn imageMapNoLinkPolicy(a: A, site: []const u8, ns: *const namespaces.Registry) !bool {
        const F = struct {
            fn matches(object: Value, key: []const u8, expected: []const u8) bool {
                if (object != .object) return false;
                const value = object.object.get(key) orelse return false;
                return value == .string and equal(value.string, expected);
            }
        };
        const parsed = try std.json.parseFromSlice(Value, a, site, .{});
        defer parsed.deinit();
        const query = try field(parsed.value, "query");
        const site_general = try field(query, "general");
        if (!equal(try string(site_general, "wikiid"), ns.wiki) or
            !equal(try string(site_general, "lang"), ns.content_language) or
            !equal(try string(site_general, "git-hash"), "f45897451256aa3799aecc5d7ee320ade22beaec")) return false;
        const extensions = query.object.get("extensions") orelse return false;
        if (extensions != .array) return false;
        var found = false;
        for (extensions.array.items) |extension| {
            if (extension != .object) return false;
            const name = extension.object.get("name") orelse continue;
            if (name != .string or !equal(name.string, "ImageMap")) continue;
            if (found or !F.matches(extension, "type", "parserhook") or
                !F.matches(extension, "vcs-system", "git") or
                !F.matches(extension, "vcs-version", "dc78b25afe049c3a5fa449489ed666ebb35fc2be")) return false;
            found = true;
        }
        return found;
    }

    pub fn bindImageMapMessages(self: *Registry, a: A, message_bytes: []const u8, fallback_bytes: []const u8) !void {
        self.image_map_no_link_message = null;
        if (!self.file_authority or !self.image_map_no_link_policy) return;
        const rows = namespaces.interface_messages;
        const identity: rows.Identity = .{ .wiki = self.namespace_catalog.wiki,
            .dump_date = self.namespace_catalog.dump_date, .content_language = self.namespace_catalog.content_language };
        var messages = try rows.parseAlloc(a, message_bytes, identity, true);
        defer rows.deinit(a, &messages);
        var fallbacks = try rows.parseFallbacksAlloc(a, fallback_bytes, identity);
        defer rows.deinitFallbacks(a, &fallbacks);
        const languages = fallbacks.get(identity.content_language) orelse return;
        var index: usize = 0;
        while (index <= languages.len) : (index += 1) {
            const language = if (index == 0) identity.content_language else languages[index - 1];
            const key = try rows.lookupKeyAlloc(a, language, "imagemap_no_link");
            defer a.free(key);
            const entry = messages.get(key) orelse return;
            if (entry.source_raw) |message| {
                // This capability represents a plain localized sentence with
                // one numeric parameter. Other message grammar stays unsupported.
                if (message.len > 4096 or !std.unicode.utf8ValidateSlice(message) or
                    std.mem.count(u8, message, "$1") != 1 or
                    std.mem.indexOfAny(u8, message, "\\{}<>&[]") != null) return;
                if (message.len == 0 or message[0] == ':' or std.mem.indexOf(u8, message, "''") != null) return;
                for (message, 0..) |byte, at| {
                    // wfMessage(...)->parse() must remain a plain sentence:
                    // refuse ASCII wiki/URL syntax rather than suppressing it.
                    if (byte < 0x80 and !std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, " .,!?-()':$", byte) == null) return;
                    if (byte == ':' and at + 1 < message.len and message[at + 1] != ' ') return;
                    if (byte < 0x20 or byte == 0x7f) return;
                    if (byte == '$' and (at + 1 == message.len or message[at + 1] != '1' or
                        (at + 2 < message.len and std.ascii.isDigit(message[at + 2])))) return;
                }
                self.image_map_no_link_message = try self.arena.allocator().dupe(u8, message);
                return;
            }
        }
    }

    // Formatting authenticated message text is not permission to recover any
    // extension. The Book compares it to the exact normal returned occurrence.
    pub fn imageMapNoLinkText(self: *const Registry, a: A, line: usize) A.Error!?[]const u8 {
        if (!self.file_authority or !self.image_map_no_link_policy or line == 0) return null;
        const message = self.image_map_no_link_message orelse return null;
        const parameter = std.mem.indexOf(u8, message, "$1") orelse return null;
        return try std.fmt.allocPrint(a, "{s}{d}{s}", .{ message[0..parameter], line, message[parameter + 2 ..] });
    }

    pub fn resolveStaticPoster(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.StaticPoster {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (!self.file_authority or format_value != .thumbnail or width == null or width.? == 0 or
            width.? > 5120 or height != null) return null;
        const label = self.static_poster_label orelse return null;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer a.free(canonical);
        const fact = self.static_poster_files.get(canonical) orelse return null;
        const poster: types.StaticPoster = .{ .policy = .three_d_stl_v1, .label = label,
            .file_sha1 = fact.file_sha1, .file_timestamp = fact.file_timestamp };
        // Structural data validation is separate from the source/cascade proof
        // performed by the compiler before this image can reach Stored output.
        if (!types.validInlineImage(.{ .file = canonical, .width_px = width, .height_px = types.staticPosterHeight(width.?), .static_poster = poster })) return null;
        return poster;
    }
    fn authenticatedFileIndex(self: *const Registry, a: A, file: []const u8) A.Error!?usize {
        if (!self.file_authority or self.resolved_files.len != self.records.len) return null;
        const key = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory, else => return null,
        };
        defer a.free(key);
        var lo: usize = 0;
        var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.records[mid].canonical_file, key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }

    // Return the authenticated imageinfo identity, never a guessed title repair.
    // Caller ownership keeps this independent of page-arena and Registry lifetime.
    pub fn resolveCanonicalFile(raw: ?*const anyopaque, a: A, file: []const u8) A.Error!?[]const u8 {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        const index = (try self.authenticatedFileIndex(a, file)) orelse return null;
        return try a.dupe(u8, self.namespace_catalog.ofTitle(self.resolved_files[index]).text);
    }

    pub const InlineSvgFile = struct { file: []const u8, axes: types.FigureIntrinsicSize };

    // Borrow the Registry's canonical file for an independently observed
    // occurrence. The requested alias and canonical row must prove one SVG.
    pub fn observedInlineSvgFile(self: *const Registry, a: A, authored: []const u8) A.Error!?InlineSvgFile {
        if (self.height_bound_records.len != self.records.len) return null;
        const requested = (try self.authenticatedFileIndex(a, authored)) orelse return null;
        const resolved = self.resolved_files[requested];
        const canonical = if (equal(self.records[requested].canonical_file, resolved)) requested else
            (try self.authenticatedFileIndex(a, resolved)) orelse return null;
        if (self.height_bound_records[requested] != .svg_redundant_height or
            self.height_bound_records[canonical] != .svg_redundant_height or
            !equal(resolved, self.resolved_files[canonical])) return null;
        const left = self.records[requested];
        const right = self.records[canonical];
        if (!equal(left.file_sha1, right.file_sha1) or !equal(left.file_timestamp, right.file_timestamp) or
            left.original_width != right.original_width or left.original_height != right.original_height) return null;
        const axes: types.FigureIntrinsicSize = .{ .width_px = left.original_width, .height_px = left.original_height };
        return if (axes.valid()) .{ .file = self.namespace_catalog.ofTitle(resolved).text, .axes = axes } else null;
    }
    // Writer-only identity from the independently replayed width inventory.
    // Ordinary/Book callbacks keep their primary-registry authority unchanged.
    pub fn resolveWriterCanonicalFile(raw: ?*const anyopaque, a: A, file: []const u8) A.Error!?[]const u8 {
        if (try resolveCanonicalFile(raw, a, file)) |canonical| return canonical;
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        const fact = (try self.supplementalWidthRecord(a, file)) orelse return null;
        return try a.dupe(u8, self.namespace_catalog.ofTitle(fact.canonical_file).text);
    }

    pub fn attachWidthInventory(self: *Registry, inventory: Registry) !void {
        if (!self.file_authority or self.it_inventory or self.width_inventory != null or !inventory.it_inventory or
            self.namespace_catalog != inventory.namespace_catalog) return invalid;
        const owned = try self.arena.allocator().create(Registry);
        owned.* = inventory;
        self.width_inventory = owned;
    }

    pub fn deinit(self: *Registry) void {
        if (self.width_inventory) |inventory| inventory.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    fn fileRecordIndex(self: *const Registry, key: []const u8) ?usize {
        var lo: usize = 0;
        var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.records[mid].canonical_file, key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }

    const SupplementalWidth = struct { record: Record, handler: HeightBound, canonical_file: []const u8 };

    fn sameWidthIdentity(left: Record, right: Record) bool {
        return equal(left.file_sha1, right.file_sha1) and equal(left.file_timestamp, right.file_timestamp) and
            left.original_width == right.original_width and left.original_height == right.original_height;
    }

    fn supplementalWidthRecord(self: *const Registry, a: A, file: []const u8) A.Error!?SupplementalWidth {
        const inventory = self.width_inventory orelse return null;
        if (!self.file_authority or self.it_inventory or !inventory.file_authority or !inventory.it_inventory or
            self.namespace_catalog != inventory.namespace_catalog or self.resolved_files.len != self.records.len or
            inventory.resolved_files.len != inventory.records.len or inventory.height_bound_records.len != inventory.records.len) return null;
        const key = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer a.free(key);
        if (self.fileRecordIndex(key) != null or self.missing_files.contains(key)) return null;
        const index = inventory.fileRecordIndex(key) orelse return null;
        const record = inventory.records[index];
        if (!equal(record.proof_kind, "file-logical-axes-width-bound")) return null;
        const canonical = inventory.resolved_files[index];
        const canonical_index = inventory.fileRecordIndex(canonical) orelse return null;
        const canonical_record = inventory.records[canonical_index];
        // initFileFacts replays every normalized/redirect mapping and ImageInfo
        // identity against the raw response. Both keys must retain that same
        // final file, hash, timestamp and logical axes; no title guessing.
        if (!equal(inventory.resolved_files[canonical_index], canonical) or
            !equal(canonical_record.proof_kind, record.proof_kind) or !sameWidthIdentity(record, canonical_record) or
            inventory.height_bound_records[index] != inventory.height_bound_records[canonical_index] or
            inventory.missing_files.contains(key) or inventory.missing_files.contains(canonical) or
            self.missing_files.contains(canonical)) return null;
        // A newer supplemental alias cannot bridge contradictory primary
        // evidence, including a different physical revision of its target.
        if (self.fileRecordIndex(canonical)) |primary_index| {
            if (!equal(self.resolved_files[primary_index], canonical) or
                !sameWidthIdentity(record, self.records[primary_index])) return null;
        }
        return .{ .record = record, .handler = inventory.height_bound_records[index], .canonical_file = canonical };
    }

    pub fn resolveWriter(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.FigureSizingPolicy {
        if (try resolveScoped(raw, a, file, format_value, width, height, false, true)) |policy| return policy;
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (format_value != .thumbnail or height != null or width == null or width.? == 0) return null;
        const fact = (try self.supplementalWidthRecord(a, file)) orelse return null;
        // The reviewed SvgHandler preserves the existing logical fit while
        // choosing a separate physical raster size.
        return if (width.? <= fact.record.original_width or
            (fact.handler == .svg_redundant_height and sourceSvgRasterLogicalWidth(fact.record, width.?, height))) .requested_fit else null;
    }

    pub fn resolveWriterWidthLimit(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat) A.Error!?u32 {
        if (try resolveWidthLimit(raw, a, file, format_value)) |width| return width;
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (format_value != .thumbnail) return null;
        // The shared JPEG in Georgian r124725 and r138227 has Orientation=0.
        // Both oldid renders use the original 189x172 logical axes. Scope
        // that evidence to the exact file and writer thumbnail cap only.
        if (self.file_authority and !self.it_inventory and equal(self.namespace_catalog.wiki, "kawiktionary") and
            (equal(self.namespace_catalog.dump_date, "20261001") or equal(self.namespace_catalog.dump_date, "20261201"))) {
            const key = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            defer a.free(key);
            const i = self.fileRecordIndex(key) orelse return null;
            const record = self.records[i];
            if (i < self.height_bound_records.len and self.height_bound_records[i] == .bitmap and
                i < self.resolved_files.len and equal(key, self.resolved_files[i]) and
                equal(record.file_sha1, "60cfeaa51493bd2c003a679348ac2fab082f2114") and
                equal(record.file_timestamp, "2013-01-18T12:31:04Z") and
                record.original_width == 189 and record.original_height == 172) return record.original_width;
        }
        const fact = (try self.supplementalWidthRecord(a, file)) orelse return null;
        return switch (fact.handler) {
            .png, .gif, .webp, .jpeg_unrotated => fact.record.original_width,
            else => null,
        };
    }
    pub fn resolve(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.FigureSizingPolicy {
        return resolveScoped(raw, a, file, format_value, width, height, false, false);
    }
    // Separate authored two-axis source capability. The ordinary resolver and
    // observed height-only callbacks retain their original refusal domains.
    pub fn resolveSvgExplicitBox(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.FigureSizingPolicy {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (self.it_inventory) return null;
        if (!self.file_authority or format_value != .thumbnail or width == null or height == null or width.? == 0 or height.? == 0) return null;
        const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory, else => return null };
        defer a.free(canonical);
        var lo: usize = 0;
        var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.records[mid].canonical_file, canonical) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo >= self.records.len or lo >= self.height_bound_records.len or self.height_bound_records[lo] != .svg_redundant_height or
            !equal(self.records[lo].canonical_file, canonical) or sourceSvgRasterExplicitBox(self.records[lo], width.?, height.?) == null) return null;
        return .requested_fit;
    }
    // The compiler calls this only after proving no page/lossy option exists.
    // These records never grant ordinary or height-bound sizing authority.
    pub fn resolveDefaultTiffPage(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.FigureSizingPolicy {
        if (height != null or width == null or width.? == 0 or width.? > 65535) return null;
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (!self.file_authority) return null;
        return resolveScoped(raw, a, file, format_value, width, height, true, false);
    }
    fn resolveScoped(raw: ?*const anyopaque, a: A, file: []const u8, format_value: types.FigureFormat, width: ?u32, height: ?u32, default_page: bool, writer: bool) A.Error!?types.FigureSizingPolicy {
        const self: *const Registry = @ptrCast(@alignCast(raw orelse return null));
        if (self.it_inventory) return null;
        // Linker uses File.getUnscaledThumb for a bare frame. Keep this
        // bare-frame grant separate from authored dimensions and all thumbnail
        // bounds. The parallel classification is derived only by full file
        // fact replay; legacy measured-point records cannot supply it.
        if (format_value == .framed) {
            if (!self.file_authority or (width != null and !writer) or height != null) return null;
            const canonical = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory, else => return null };
            defer a.free(canonical);
            var lo: usize = 0; var hi = self.records.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (std.mem.order(u8, self.records[mid].canonical_file, canonical) == .lt) lo = mid + 1 else hi = mid;
            }
            if (lo >= self.records.len or lo >= self.height_bound_records.len or
                !equal(self.records[lo].canonical_file, canonical)) return null;
            // An explicit SVG width equal to its native width has the same
            // logical axes as the bare frame (Malayalam revision 552734).
            if (width) |requested| {
                if (self.height_bound_records[lo] != .svg_redundant_height or requested != self.records[lo].original_width) return null;
            }
            return switch (self.height_bound_records[lo]) {
                .png, .gif, .jpeg_unrotated => .intrinsic,
                // File.getUnscaledThumb selects the original logical width.
                // SVG stepping/capping changes raster backing, not these client axes.
                .svg_redundant_height => if (sourceSvgRasterExplicitBox(self.records[lo],
                    self.records[lo].original_width, self.records[lo].original_height) != null) .intrinsic else null,
                else => null,
            };
        }
        if (format_value != .thumbnail or width == null or width.? == 0 or (height != null and height.? == 0)) return null;
        const key = canonicalFile(a, self.namespace_catalog, file) catch |err| switch (err) { error.OutOfMemory => return error.OutOfMemory, else => return null };
        defer a.free(key);
        const canonical = if (self.yi_measured_thumbnail_rename and height == null and
            width.? == YiObservedThumbnail.renamed_width and equal(key, YiObservedThumbnail.renamed_requested))
            YiObservedThumbnail.renamed_canonical else key;
        var lo: usize = 0; var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const record = self.records[mid];
            const order = std.mem.order(u8, record.canonical_file, canonical);
            if (order == .lt or (!self.file_authority and order == .eq and record.width_px < width.?)) lo = mid + 1 else hi = mid;
        }
        if (lo < self.records.len) {
            const record = self.records[lo];
            if (default_page != equal(record.proof_kind, "file-tiff-default-first-page-width-bound")) return null;
            if (height != null and (!self.file_authority or lo >= self.height_bound_records.len or self.height_bound_records[lo] == .none)) return null;
            if (height) |height_px| {
                if (self.height_bound_records[lo] == .svg_redundant_height) {
                    // ImageHandler::normaliseParams discards this height before
                    // SVG stepping/capping when it cannot constrain the width.
                    // Compare exact u32 products in u64, without rounding.
                    if (width.? > record.original_width or record.original_width == 0 or record.original_height == 0 or
                        @as(u64, width.?) * record.original_height > @as(u64, height_px) * record.original_width) return null;
                }
            }
            if (equal(record.canonical_file, canonical) and
                (if (self.file_authority) (width.? <= record.original_width or
                    observedSvgRasterLogicalWidth(record, width.?, height) or
                    (lo < self.height_bound_records.len and self.height_bound_records[lo] == .svg_redundant_height and
                        sourceSvgRasterLogicalWidth(record, width.?, height))) else record.width_px == width.?)) return record.sizing;
        }
        return null;
    }
};

const FileTestSource = struct {
    const Fixture = struct { projection: []const u8, raw: []const u8 };
    fn make(a: A, ns: *const namespaces.Registry, empty: bool) !Fixture {
        const site = try std.json.parseFromSliceLeaky(Value, a, TestSource.site, .{ .allocate = .alloc_always });
        var response = try std.json.parseFromSliceLeaky(Value, a, TestSource.raw, .{ .allocate = .alloc_always });
        try response.object.getPtr("query").?.object.put(a, "extensions", (try field(site, "query")).object.get("extensions").?);
        const response_bytes = try std.json.Stringify.valueAlloc(a, response, .{});
        const batches = [_]RawFileBatch{.{ .requests = &.{TestSource.file}, .response = response_bytes }};
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{
            .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = if (empty) &.{} else &batches,
        }, .{});
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        const records = [_]FileFact{.{
            .requested_file = TestSource.file, .canonical_file = TestSource.file, .state = .eligible, .batch = 0,
            .file_sha1 = "44a4d04788825a486a53b417a469d95b98113018", .file_timestamp = "2025-04-18T12:52:57Z",
            .original_width = 512, .original_height = 420, .mime = "image/svg+xml", .mediatype = "DRAWING",
        }};
        const projection = try std.json.Stringify.valueAlloc(a, FilesDocument{
            .schema = "wikidict.figure-sizing-files.v1", .wiki = ns.wiki, .content_language = ns.content_language,
            .core_revision = accepted_core, .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower),
            .raw_sha256 = &std.fmt.bytesToHex(hash, .lower), .generator_sha256 = file_generator_sha256,
            .source_profile = if (empty) .null else try TestSource.profileValue(a, TestSource.site),
            .records = if (empty) &.{} else &records,
        }, .{});
        return .{ .projection = projection, .raw = raw };
    }
};


test "selected empty Yiddish file facts sharing the current Italian core stay ordinary" {
    const backing = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();
    var stream: std.Io.Reader = .fixed(@embedFile("testdata/yi-sun-standalone/selected-book.json.gz"));
    var inflater: std.compress.flate.Decompress = .init(&stream, .gzip, &.{});
    const snapshot = try inflater.reader.allocRemaining(a, .limited(512 * 1024));
    try std.testing.expect(inflater.err == null and inflater.state == .end);
    const input = try std.json.parseFromSliceLeaky(struct {
        book: []const u8,
        namespace: []const u8,
        defaults: []const u8,
    }, a, snapshot, .{});
    var ns = try namespaces.Registry.init(backing, input.namespace);
    defer ns.deinit();
    const document = try std.json.parseFromSliceLeaky(Value, a, input.defaults, .{});
    const site = try std.json.Stringify.valueAlloc(a, .{ .query = try field(document, "query") }, .{});
    const raw = "{\"schema\":\"wikidict.figure-sizing-raw-batches.v1\",\"batches\":[]}";
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
    try std.testing.expect(equal(namespaces.Registry.yi_current_figure_core, it_current_core));
    const facts: FilesDocument = .{
        .schema = "wikidict.figure-sizing-files.v1", .wiki = ns.wiki, .content_language = ns.content_language,
        .core_revision = namespaces.Registry.yi_current_figure_core,
        .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower),
        .raw_sha256 = &std.fmt.bytesToHex(hash, .lower), .generator_sha256 = file_generator_sha256,
        .source_profile = .null, .records = &.{},
    };
    const projection = try std.json.Stringify.valueAlloc(a, facts, .{});
    var registry = try Registry.init(backing, projection, raw, site, &ns, facts.core_revision, generator_sha256);
    defer registry.deinit();
    try std.testing.expect(registry.file_authority and !registry.it_inventory and registry.records.len == 0);
    try std.testing.expectError(invalid, Registry.init(backing, projection, raw, site, &ns, accepted_core, generator_sha256));
    try std.testing.expectError(invalid, validateFileSource(a, facts, 0, 1, site, &ns, .{ .core = facts.core_revision }, true, true));
    try std.testing.expectError(invalid, validateFileSource(a, facts, 1, 1, site, &ns, .{ .core = facts.core_revision }, true, true));
}

test "figure file axes authorize only bounded thumbnail widths without computing heights" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var input_arena = std.heap.ArenaAllocator.init(a);
    var input_live = true; defer if (input_live) input_arena.deinit();
    const input = try FileTestSource.make(input_arena.allocator(), &ns, false);
    var registry = try Registry.init(a, input.projection, input.raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    input_arena.deinit(); input_live = false;
    for ([_]u32{ 1, 399, 400, 401, 511, 512, 513, std.math.maxInt(u32) }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, null));
    // This source/config also proves width-only SVG upscale; absent/zero
    // requests and every existing explicit-height/format guard stay closed.
    for ([_]?u32{ null, 0 }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, null));
    for ([_]u32{ 0, 1, 327, 328 }) |height|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 400, height));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, 400, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Missing.svg", .thumbnail, 400, null));
}

test "SVG redundant explicit height preserves bounded width policy without height-only or upfit authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var input_arena = std.heap.ArenaAllocator.init(a); defer input_arena.deinit();
    const input = try FileTestSource.make(input_arena.allocator(), &ns, false);
    var registry = try Registry.init(a, input.projection, input.raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    // The replayed test fixture is 512 by 420: 128 by 105 is exact.
    for ([_]u32{ 105, 106, std.math.maxInt(u32) }) |height| {
        try std.testing.expectEqual(try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 128, null),
            try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 128, height));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
            try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 128, height));
    }
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 400, 420));
    for ([_]u32{ 0, 1, 104 }) |height|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 128, height));
    for ([_]?u32{ null, 0, 513, std.math.maxInt(u32) }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, 128, 105));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Missing.svg", .thumbnail, 128, 105));
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&registry, a, TestSource.file, .thumbnail, 105));
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, TestSource.file, .thumbnail));
    registry.file_authority = false;
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 128, 105));
    registry.file_authority = true;
    registry.height_bound_records = &.{};
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 128, 105));
}

test "figure file axes replay rejects changed facts and unproved empty authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try FileTestSource.make(arena.allocator(), &ns, false);
    for (0..9) |case| {
        var value = try std.json.parseFromSliceLeaky(Value, arena.allocator(), input.projection, .{ .allocate = .alloc_always });
        const record = &value.object.getPtr("records").?.array.items[0];
        switch (case) {
            0 => try record.object.put(arena.allocator(), "original_width", .{ .integer = 513 }),
            1 => try record.object.put(arena.allocator(), "original_height", .{ .integer = 419 }),
            2 => try record.object.put(arena.allocator(), "file_sha1", .{ .string = "0000000000000000000000000000000000000000" }),
            3 => try record.object.put(arena.allocator(), "file_timestamp", .{ .string = "2026-01-01T00:00:00Z" }),
            4 => try record.object.put(arena.allocator(), "mime", .{ .string = "image/png" }),
            5 => try record.object.put(arena.allocator(), "state", .{ .string = "missing" }),
            6 => try record.object.put(arena.allocator(), "batch", .{ .integer = 1 }),
            7 => try value.object.put(arena.allocator(), "source_profile", .null),
            8 => value.object.getPtr("records").?.array.clearRetainingCapacity(),
            else => unreachable,
        }
        const changed = try std.json.Stringify.valueAlloc(arena.allocator(), value, .{});
        try std.testing.expectError(invalid, Registry.init(a, changed, input.raw, TestSource.site, &ns, accepted_core, generator_sha256));
    }
    const empty = try FileTestSource.make(arena.allocator(), &ns, true);
    var registry = try Registry.init(a, empty.projection, empty.raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 0), registry.records.len);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 1, null));
}

test "figure file axes allocation failures preserve registry ownership" {
    const Check = struct {
        fn replay(a: A, input: FileTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try Registry.init(a, input.projection, input.raw, TestSource.site, ns, accepted_core, generator_sha256);
            defer registry.deinit();
            _ = try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 401, null);
        }
    };
    var ns = try TestSource.namespace(std.testing.allocator); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const input = try FileTestSource.make(arena.allocator(), &ns, false);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.replay, .{ input, &ns });
}

test "figure file aliases require consistent facts and each response timestamp" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for (0..5) |case| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const scratch = arena.allocator();
        const input = try FileTestSource.make(scratch, &ns, false);
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, scratch, input.raw, .{ .allocate = .alloc_always });
        var batches: [2]RawFileBatch = undefined;
        var records: [2]FileFact = undefined;
        const aliases = [_][]const u8{ "Sary:A.svg", "Sary:B.svg" };
        for (aliases, 0..) |alias, index| {
            var response = try std.json.parseFromSliceLeaky(Value, scratch, original.batches[0].response, .{ .allocate = .alloc_always });
            const query = response.object.getPtr("query").?;
            const redirects = try std.json.Stringify.valueAlloc(scratch, .{.{ .from = alias, .to = TestSource.file }}, .{});
            try query.object.put(scratch, "redirects", try std.json.parseFromSliceLeaky(Value, scratch, redirects, .{ .allocate = .alloc_always }));
            const doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, input.projection, .{ .allocate = .alloc_always });
            records[index] = doc.records[0];
            records[index].requested_file = alias; records[index].batch = @intCast(index);
            if (index == 1 and case == 1) {
                try query.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0].object.put(scratch, "width", .{ .integer = 513 });
                records[index].original_width = 513;
            }
            if (index == 1 and (case == 2 or case == 4)) {
                // A canonical name cannot simultaneously be an explicit miss.
                records[index] = .{ .requested_file = if (case == 4) alias else TestSource.file, .canonical_file = TestSource.file,
                    .state = .missing, .batch = 1, .file_sha1 = "", .file_timestamp = "",
                    .original_width = 0, .original_height = 0, .mime = "", .mediatype = "" };
                const pages = try std.json.Stringify.valueAlloc(scratch, .{.{ .title = TestSource.file, .ns = 6, .imagerepository = "", .missing = true }}, .{});
                if (case == 2) _ = query.object.swapRemove("redirects");
                try query.object.put(scratch, "pages", try std.json.parseFromSliceLeaky(Value, scratch, pages, .{ .allocate = .alloc_always }));
            }
            if (index == 0 and case == 3) try response.object.put(scratch, "curtimestamp", .{ .string = "2020-01-01T00:00:00Z" });
            const request = try scratch.alloc([]const u8, 1);
            request[0] = records[index].requested_file;
            batches[index] = .{ .requests = request, .response = try std.json.Stringify.valueAlloc(scratch, response, .{}) };
        }
        const raw = try std.json.Stringify.valueAlloc(scratch, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &batches }, .{});
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, input.projection, .{ .allocate = .alloc_always });
        const raw_digest = std.fmt.bytesToHex(hash, .lower);
        doc.records = &records; doc.raw_sha256 = &raw_digest;
        const projection = try std.json.Stringify.valueAlloc(scratch, doc, .{});
        if (case != 0) {
            try std.testing.expectError(invalid, Registry.init(a, projection, raw, TestSource.site, &ns, accepted_core, generator_sha256));
        } else {
            var registry = try Registry.init(a, projection, raw, TestSource.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
            for ([_][]const u8{ aliases[0], aliases[1], TestSource.file }) |name|
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, 401, null));
        }
    }
}

const TestSource = struct {
    const raw = @embedFile("testdata/figure-sizing/mg-map-site-sizing.raw.json");
    const site = @embedFile("testdata/figure-sizing/wmf-svg-site-extensions.raw.json");
    const ns_bytes = @embedFile("testdata/figure-sizing/mg-namespace-registry.tsv");
    const file = "Sary:MapOfAinuLanguage-Milk.svg";

    fn namespace(a: A) !namespaces.Registry {
        var ns = try namespaces.Registry.init(a, ns_bytes);
        // Controlled source-context input. The full Writer test separately
        // exercises the real site-info loader and generated auxiliary trio.
        ns.figure_source_defaults = .{ .rtl = false };
        return ns;
    }
    fn profileValue(a: A, site_bytes: []const u8) !Value {
        var result: Value = .{ .object = .empty };
        for (profile_strings) |pair| try result.object.put(a, pair[0], .{ .string = pair[1] });
        var families: Value = .{ .object = .empty };
        for (handler_families) |family| {
            var item: Value = .{ .object = .empty };
            try item.object.put(a, "handler_class", .{ .string = family.handler_class });
            try item.object.put(a, "mediatype", .{ .string = family.mediatype });
            try families.object.put(a, family.mime, item);
        }
        try result.object.put(a, "handler_families", families);
        var extensions: Value = .{ .object = .empty };
        for (media_extensions) |pair| try extensions.object.put(a, pair[0], .{ .string = pair[1] });
        try result.object.put(a, "media_extensions", extensions);
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(site_bytes, &hash, .{});
        try result.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        return result;
    }
    fn projection(a: A, ns: *const namespaces.Registry, raw_bytes: []const u8, site_bytes: []const u8) ![]u8 {
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw_bytes, &hash, .{});
        const records = [_]Record{.{
            .canonical_file = file, .file_sha1 = "44a4d04788825a486a53b417a469d95b98113018", .file_timestamp = "2025-04-18T12:52:57Z",
            .original_width = 512, .original_height = 420, .format = .thumbnail, .width_px = 400,
            .height_px = null, .sizing = .requested_fit, .proof_kind = "thumbnail-width-not-above-original",
        }};
        return std.json.Stringify.valueAlloc(a, Document{
            .schema = "wikidict.figure-sizing-source.v1", .wiki = ns.wiki, .content_language = ns.content_language, .core_revision = accepted_core,
            .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower), .observation_utc = "2026-11-08T05:38:08Z",
            .raw_sha256 = &std.fmt.bytesToHex(hash, .lower), .generator_sha256 = generator_sha256,
            .source_profile = try profileValue(a, site_bytes), .records = &records,
        }, .{});
    }
    fn record(value: *Value) !*Value {
        const rows = value.object.getPtr("records") orelse return invalid;
        if (rows.* != .array or rows.array.items.len != 1) return invalid;
        return &rows.array.items[0];
    }
};

test "figure sizing source owns exact occurrence authority after input arena release" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source_arena = std.heap.ArenaAllocator.init(a);
    var source_live = true; defer if (source_live) source_arena.deinit();
    const input = source_arena.allocator();
    const raw = try input.dupe(u8, TestSource.raw);
    const site = try input.dupe(u8, TestSource.site);
    const projection = try TestSource.projection(input, &ns, raw, site);
    var registry = try Registry.init(a, projection, raw, site, &ns, accepted_core, generator_sha256); defer registry.deinit();
    source_arena.deinit(); source_live = false;
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, "MapOfAinuLanguage-Milk.svg", .thumbnail, 400, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 401, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, 400, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 400, 328));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Different.svg", .thumbnail, 400, null));
    try std.testing.expectEqual(@as(u32, 512), registry.records[0].original_width);
    try std.testing.expectEqual(@as(u32, 420), registry.records[0].original_height);
    try std.testing.expectEqualStrings("2025-04-18T12:52:57Z", registry.records[0].file_timestamp);
    try std.testing.expectEqualStrings(TestSource.file, registry.records[0].canonical_file);
}

test "figure sizing replay refuses rehashed false numeric source profile and occurrence records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const original = try TestSource.projection(a, &ns, TestSource.raw, TestSource.site);
    for (0..10) |case| {
        var value = try std.json.parseFromSliceLeaky(Value, a, original, .{ .allocate = .alloc_always });
        const row = try TestSource.record(&value);
        switch (case) {
            0 => try row.object.put(a, "width_px", .{ .number_string = "400.0" }),
            1 => try row.object.put(a, "width_px", .{ .bool = true }),
            2 => try row.object.put(a, "original_width", .{ .integer = 513 }),
            3 => try row.object.put(a, "height_px", .{ .integer = 328 }),
            4 => try row.object.put(a, "canonical_file", .{ .string = "Sary:Other.svg" }),
            5 => try row.object.put(a, "file_timestamp", .{ .string = "2026-11-08T05:38:08.0000001Z" }),
            6 => try value.object.put(a, "namespace_registry_sha256", .{ .string = "changed" }),
            7 => try value.object.put(a, "generator_sha256", .{ .string = "changed" }),
            8 => try value.object.getPtr("source_profile").?.object.getPtr("handler_families").?.object.getPtr("image/svg+xml").?.object.put(a, "handler_class", .{ .string = "OtherHandler" }),
            9 => try value.object.put(a, "wiki", .{ .string = "enwiktionary" }),
            else => unreachable,
        }
        const changed = try std.json.Stringify.valueAlloc(a, value, .{});
        if (case == 0) {
            var lexical = try std.json.parseFromSliceLeaky(Value, a, changed, .{ .parse_numbers = false });
            const token = (try TestSource.record(&lexical)).object.get("width_px").?;
            try std.testing.expect(token == .number_string);
            try std.testing.expectEqualStrings("400.0", token.number_string);
        }
        try std.testing.expectError(error.InvalidFigureSizingSource, Registry.init(a, changed, TestSource.raw, TestSource.site, &ns, accepted_core, generator_sha256));
    }
    for ([_][]const u8{ "filehidden", "suppressed", "filemissing" }) |flag| {
        var raw = try std.json.parseFromSliceLeaky(Value, a, TestSource.raw, .{ .allocate = .alloc_always });
        const query = raw.object.getPtr("query").?;
        const page = &query.object.getPtr("pages").?.array.items[0];
        try page.object.put(a, flag, .{ .bool = true });
        const raw_bytes = try std.json.Stringify.valueAlloc(a, raw, .{});
        const projection = try TestSource.projection(a, &ns, raw_bytes, TestSource.site);
        try std.testing.expectError(error.InvalidFigureSizingSource, Registry.init(a, projection, raw_bytes, TestSource.site, &ns, accepted_core, generator_sha256));
    }
    for ([_]?[]const u8{ null, "79b81ba96674efc8a803fc956bc501d347d440d2", "unproved" }) |source_revision|
        try std.testing.expectError(error.InvalidFigureSizingSource, Registry.init(a, original, TestSource.raw, TestSource.site, &ns, source_revision, generator_sha256));
    ns.figure_source_defaults = null;
    // The explicit independent source role is required; namespace defaults
    // alone no longer stand in for that proof.
    try std.testing.expectError(error.InvalidFigureSizingSource, Registry.init(a, original, TestSource.raw, TestSource.site, &ns, null, generator_sha256));
}

test "figure sizing source timestamps compare exact decimal precision and reject noncanonical dates" {
    const observed = try timestamp("2026-11-08T05:38:08Z");
    try std.testing.expect(!notAfter(try timestamp("2026-11-08T05:38:08.0000001Z"), observed));
    try std.testing.expect(notAfter(try timestamp("2026-11-08T05:38:08.0000000Z"), observed));
    try std.testing.expect(notAfter(try timestamp("2026-11-08T05:38:07.999999999999999999Z"), observed));
    try std.testing.expect(notAfter(try timestamp("2024-02-29T23:59:59Z"), observed));
    for ([_][]const u8{ "2026-02-29T00:00:00Z", "20261108T05:38:08Z", "2026-W45-7T05:38:08Z", "2026-11-08 05:38:08Z", "2026-11-08T05:38:08.Z", "2026-11-08T05:38:60Z" }) |value|
        try std.testing.expectError(error.InvalidFigureSizingSource, timestamp(value));
}

test "figure sizing source initialization and immutable lookup preserve allocation failure" {
    const Check = struct {
        fn init(a: A, projection: []const u8, ns: *const namespaces.Registry) !void {
            var registry = try Registry.init(a, projection, TestSource.raw, TestSource.site, ns, accepted_core, generator_sha256);
            defer registry.deinit();
            const policy = try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 400, null);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), policy);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const projection = try TestSource.projection(a, &ns, TestSource.raw, TestSource.site);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.init, .{ projection, &ns });
}


test "figure sizing preflight limits large file metadata to a single batch" {
    const bytes = try std.testing.allocator.alloc(u8, max_file_response + 1);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, ' ');
    bytes[0] = '{';
    bytes[1] = '}';
    try preflightBounded(bytes[0..max_file_response], false, max_file_response);
    try std.testing.expectError(error.InvalidFigureSizingSource, preflightBounded(bytes, false, max_file_response));
    try std.testing.expectError(error.InvalidFigureSizingSource, preflight(bytes[0 .. max_response + 1], false));
}

test "figure sizing preflight bounds scalar record arrays before materialization" {
    const a = std.testing.allocator;
    const prefix = "{\"records\":[";
    const suffix = "]}";
    const item = "null,";
    const bytes = try a.alloc(u8, prefix.len + item.len * max_records + 4 + suffix.len);
    defer a.free(bytes);
    @memcpy(bytes[0..prefix.len], prefix);
    for (0..max_records) |i| @memcpy(bytes[prefix.len + i * item.len ..][0..item.len], item);
    @memcpy(bytes[prefix.len + max_records * item.len ..][0..4], "null");
    @memcpy(bytes[bytes.len - suffix.len ..], suffix);
    try std.testing.expectError(error.InvalidFigureSizingSource, preflight(bytes, true));
}

const JpegTestSource = struct {
    const raw = @embedFile("testdata/figure-sizing/uz-jpeg-site.raw.json");
    const ns_bytes = @embedFile("testdata/figure-sizing/uz-namespace-registry.tsv");
    const files = [_][]const u8{ "Fayl:Lao Textile Museum 5.jpg", "Fayl:Length of woven silk MET TP208.jpg" };
    const records = [_]Record{
        .{ .canonical_file = files[0], .file_sha1 = "1c478170a0eafc8ecb0fa598417b796af55a9633", .file_timestamp = "2020-02-21T14:17:03Z", .original_width = 4096, .original_height = 3072, .format = .thumbnail, .width_px = 250, .height_px = null, .sizing = .requested_fit, .proof_kind = "thumbnail-width-not-above-original" },
        .{ .canonical_file = files[1], .file_sha1 = "d28aa7c07e80e2d67a4b6afe75b32ace57fcd915", .file_timestamp = "2017-06-22T15:07:25Z", .original_width = 2251, .original_height = 2899, .format = .thumbnail, .width_px = 250, .height_px = null, .sizing = .requested_fit, .proof_kind = "thumbnail-width-not-above-original" },
    };
    fn namespace(a: A) !namespaces.Registry {
        var ns = try namespaces.Registry.init(a, ns_bytes);
        // Controlled context only; full UZ Writer uses the normal site-info loader.
        ns.figure_source_defaults = .{ .rtl = false };
        return ns;
    }
    fn projection(a: A, ns: *const namespaces.Registry, raw_bytes: []const u8) ![]u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw_bytes, &hash, .{});
        // A controlled native replay fixture, not a claimed normal helper output.
        return std.json.Stringify.valueAlloc(a, Document{
            .schema = "wikidict.figure-sizing-source.v1", .wiki = ns.wiki, .content_language = ns.content_language, .core_revision = accepted_core,
            .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower), .observation_utc = "2026-11-08T16:32:44Z",
            .raw_sha256 = &std.fmt.bytesToHex(hash, .lower), .generator_sha256 = generator_sha256,
            .source_profile = try TestSource.profileValue(a, raw_bytes), .records = &records,
        }, .{});
    }
};

test "figure sizing replays actual normal SVG and JPEG projections without cross site authority" {
    const a = std.testing.allocator;
    var mg = try TestSource.namespace(a); defer mg.deinit();
    var uz = try JpegTestSource.namespace(a); defer uz.deinit();
    // These are unchanged normal helper outputs, separate from the controlled
    // mutation fixtures. Namespace defaults remain a controlled input here;
    // full Writer controls exercise the normal site-info loader.
    const mg_projection = @embedFile("testdata/figure-sizing/figure-sizing.json");
    const uz_projection = @embedFile("testdata/figure-sizing/uz-figure-sizing.json");
    var svg = try Registry.init(a, mg_projection, TestSource.raw, TestSource.site, &mg, accepted_core, generator_sha256);
    defer svg.deinit();
    var jpeg = try Registry.init(a, uz_projection, JpegTestSource.raw, JpegTestSource.raw, &uz, accepted_core, generator_sha256);
    defer jpeg.deinit();
    try std.testing.expectEqual(@as(usize, 2), svg.records.len);
    try std.testing.expectEqual(@as(usize, 2), jpeg.records.len);
    for (svg.records, [_]u32{ 250, 400 }) |actual, width| {
        try std.testing.expectEqualStrings(TestSource.file, actual.canonical_file);
        try std.testing.expectEqualStrings("44a4d04788825a486a53b417a469d95b98113018", actual.file_sha1);
        try std.testing.expectEqual(@as(u32, 512), actual.original_width);
        try std.testing.expectEqual(@as(u32, 420), actual.original_height);
        try std.testing.expectEqual(width, actual.width_px);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&svg, a, actual.canonical_file, .thumbnail, width, null));
    }
    for (jpeg.records, JpegTestSource.records) |actual, expected| {
        try std.testing.expectEqualStrings(expected.canonical_file, actual.canonical_file);
        try std.testing.expectEqualStrings(expected.file_sha1, actual.file_sha1);
        try std.testing.expectEqualStrings(expected.file_timestamp, actual.file_timestamp);
        try std.testing.expectEqual(expected.original_width, actual.original_width);
        try std.testing.expectEqual(expected.original_height, actual.original_height);
        try std.testing.expectEqual(expected.width_px, actual.width_px);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&jpeg, a, actual.canonical_file, .thumbnail, 250, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&svg, a, actual.canonical_file, .thumbnail, 250, null));
    }
    try std.testing.expectError(invalid, Registry.init(a, uz_projection, JpegTestSource.raw, JpegTestSource.raw, &mg, accepted_core, generator_sha256));
    try std.testing.expectError(invalid, Registry.init(a, mg_projection, TestSource.raw, TestSource.site, &uz, accepted_core, generator_sha256));
    try std.testing.expectError(invalid, Registry.init(a, mg_projection, TestSource.raw, JpegTestSource.raw, &mg, accepted_core, generator_sha256));
}

test "figure sizing replay does not borrow defaults or conversion from the namespace role" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, JpegTestSource.ns_bytes); defer ns.deinit();
    try std.testing.expect(ns.figure_source_defaults == null and ns.manual_conversion_context == null);
    const projection = @embedFile("testdata/figure-sizing/uz-figure-sizing.json");
    var registry = try Registry.init(a, projection, JpegTestSource.raw, JpegTestSource.raw, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 2), registry.records.len);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, JpegTestSource.files[0], .thumbnail, 250, null));
    try std.testing.expectError(invalid, Registry.init(a, projection, JpegTestSource.raw, JpegTestSource.raw, &ns, null, generator_sha256));
    try std.testing.expectError(invalid, Registry.init(a, projection, JpegTestSource.raw, JpegTestSource.raw, &ns, "79b81ba96674efc8a803fc956bc501d347d440d2", generator_sha256));
    try std.testing.expect(ns.figure_source_defaults == null and ns.manual_conversion_context == null);
}

test "figure sizing JPEG replay retains two exact logical source axes and occurrence ownership" {
    const a = std.testing.allocator;
    var ns = try JpegTestSource.namespace(a); defer ns.deinit();
    var source_arena = std.heap.ArenaAllocator.init(a);
    var source_live = true; defer if (source_live) source_arena.deinit();
    const raw = try source_arena.allocator().dupe(u8, JpegTestSource.raw);
    const projection = try JpegTestSource.projection(source_arena.allocator(), &ns, raw);
    var registry = try Registry.init(a, projection, raw, raw, &ns, accepted_core, generator_sha256); defer registry.deinit();
    source_arena.deinit(); source_live = false;
    try std.testing.expectEqual(@as(usize, 2), registry.records.len);
    for (registry.records, JpegTestSource.records) |actual, expected| {
        try std.testing.expectEqualStrings(expected.canonical_file, actual.canonical_file);
        try std.testing.expectEqualStrings(expected.file_sha1, actual.file_sha1);
        try std.testing.expectEqualStrings(expected.file_timestamp, actual.file_timestamp);
        try std.testing.expectEqual(expected.original_width, actual.original_width);
        try std.testing.expectEqual(expected.original_height, actual.original_height);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, actual.canonical_file, .thumbnail, 250, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, actual.canonical_file, .thumbnail, 251, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, actual.canonical_file, .thumbnail, 250, 100));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, actual.canonical_file, .framed, 250, null));
    }
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Other.jpg", .thumbnail, 250, null));
}

test "figure sizing compound profile refuses legacy unknown and changed handler families" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const original = try TestSource.profileValue(a, JpegTestSource.raw);
    const bytes = try std.json.Stringify.valueAlloc(a, original, .{});
    try profile(original, JpegTestSource.raw, accepted_core, "", null);
    for (0..7) |case| {
        var value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        const families = value.object.getPtr("handler_families").?;
        switch (case) {
            0 => { _ = families.object.swapRemove("image/jpeg"); },
            1 => try families.object.put(a, "image/png", families.object.get("image/jpeg").?),
            2 => try families.object.getPtr("image/jpeg").?.object.put(a, "handler_class", .{ .string = "OtherHandler" }),
            3 => try families.object.getPtr("image/jpeg").?.object.put(a, "mediatype", .{ .string = "DRAWING" }),
            4 => try families.object.getPtr("image/svg").?.object.put(a, "extra", .null),
            5 => try value.object.put(a, "jpeg_handler_sha256", .{ .string = "changed" }),
            6 => {
                _ = value.object.swapRemove("handler_families");
                try value.object.put(a, "kind", .{ .string = "wikimedia-svg-imagehandler-v1" });
                try value.object.put(a, "handler_class", .{ .string = "MediaWiki\\Media\\SvgHandler" });
                try value.object.put(a, "mime_types", .{ .array = std.array_list.Managed(Value).init(a) });
            },
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidFigureSizingSource, profile(value, JpegTestSource.raw, accepted_core, "", null));
    }
}

test "Thai thumbnail anchor requires the dated index and eligible raster" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a,
        "# wikidict-namespace-registry-v1\n" ++
        "# wiki\tthwiktionary\n" ++
        "# dump-date\t20261001\n" ++
        "# content-language\tth\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tdictionary_entries\n" ++
        "6\tไฟล์\tFile\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\tImage\tภาพ\n" ++
        "10\tแม่แบบ\tTemplate\tcase-sensitive\t1\t0\t0\t\tcompile_only\tstandard_build_input\n" ++
        "14\tหมวดหมู่\tCategory\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\n");
    defer ns.deinit();
    const file = "ไฟล์:Maisons au bord du Khlong Bangkok Noi 2.jpg";
    const record: Record = .{ .canonical_file = file, .file_sha1 = "88ae44094797b702362e5f48aa4e18f3c7540f30",
        .file_timestamp = "2023-07-17T11:53:30Z", .original_width = 3580, .original_height = 1568,
        .format = .thumbnail, .width_px = 250, .height_px = null, .sizing = .requested_fit,
        .proof_kind = "thumbnail-width-not-above-original" };
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = &.{record}, .file_authority = true, .height_bound_records = &.{.bitmap} };
    defer registry.deinit();
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
    const digest: [32]u8 = @splat(1);
    try std.testing.expect(!registry.descriptionDefaultsMatch(digest));
    try std.testing.expect(!try Registry.descriptionFile(&registry, a, file));
    registry.description_defaults = digest;
    try std.testing.expect(registry.descriptionDefaultsMatch(digest));
    try std.testing.expect(!registry.descriptionDefaultsMatch(@as([32]u8, @splat(2))));
    try std.testing.expect(try Registry.descriptionFile(&registry, a, file));
    try std.testing.expect(!try Registry.descriptionFile(&registry, a, "Absent.png"));
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
    registry.reviewed_thumbnail_site = true;
    try std.testing.expect(try Registry.defaultThumbnailFile(&registry, a, file));
    try std.testing.expect(!registry.defaultThumbnailPageIndex("other index", null));
    var defaults: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&defaults, "0b0a2cbad130729410e8cfbc2a267c6c4c26a3d83e7f62ba49b3275bfcf80600");
    try std.testing.expect(!registry.defaultThumbnailPageIndex("other index", defaults));
    registry.height_bound_records = &.{.none};
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
}

test "CKB thumbnail anchor evidence admits an inventoried SVG only after site and file review" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a,
        "# wikidict-namespace-registry-v1\n# wiki\tckbwiktionary\n# dump-date\t20261001\n# content-language\tckb\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tdictionary_entries\n" ++
        "6\tپەڕگە\tFile\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\tImage\n" ++
        "10\tداڕێژە\tTemplate\tcase-sensitive\t1\t0\t0\t\tcompile_only\tstandard_build_input\tقاڵب\n" ++
        "14\tپۆل\tCategory\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\n");
    defer ns.deinit();
    const file = "پەڕگە:Isthmus (general).svg";
    const record: Record = .{ .canonical_file = file, .file_sha1 = "aeb6de0cb9decf9c43197169692ba56e30a96a66",
        .file_timestamp = "2013-05-19T11:59:34Z", .original_width = 744, .original_height = 744,
        .format = .thumbnail, .width_px = 250, .height_px = null, .sizing = .requested_fit,
        .proof_kind = "thumbnail-width-not-above-original" };
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = &.{record}, .file_authority = true, .height_bound_records = &.{.svg_redundant_height} };
    defer registry.deinit();
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
    registry.reviewed_thumbnail_site = true;
    try std.testing.expect(try Registry.defaultThumbnailFile(&registry, a, file));
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, "Other.svg"));
    try std.testing.expect(!registry.defaultThumbnailPageIndex("other index", @as([32]u8, @splat(0))));
    registry.file_authority = false;
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
}

test "CKB thumbnail anchor evidence for TIFF grants no sizing authority" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a,
        "# wikidict-namespace-registry-v1\n# wiki\tckbwiktionary\n# dump-date\t20261001\n# content-language\tckb\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tdictionary_entries\n" ++
        "6\tپەڕگە\tFile\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\tImage\n" ++
        "10\tداڕێژە\tTemplate\tcase-sensitive\t1\t0\t0\t\tcompile_only\tstandard_build_input\tقاڵب\n" ++
        "14\tپۆل\tCategory\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\n");
    defer ns.deinit();
    const file = "پەڕگە:Yamaha Horn YHR-667V.tif";
    const record: Record = .{ .canonical_file = file, .file_sha1 = "65c5c7bcb59e18b4999e2b7312bb01a462d3dbb6",
        .file_timestamp = "2017-02-20T19:43:51Z", .original_width = 1589, .original_height = 1019,
        .format = .thumbnail, .width_px = 1589, .height_px = null, .sizing = .requested_fit,
        .proof_kind = "file-logical-axes-width-bound" };
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = &.{record}, .file_authority = true, .height_bound_records = &.{.none}, .reviewed_thumbnail_site = true };
    defer registry.deinit();
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
    registry.thumbnail_tiff_indices = &.{0};
    try std.testing.expect(try Registry.defaultThumbnailFile(&registry, a, file));
    try std.testing.expect(try Registry.resolveHeightOnlyWidth(&registry, a, file, .thumbnail, 100) == null);
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, "Other.tif"));
    registry.reviewed_thumbnail_site = false;
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
}

test "Tagalog thumbnail anchor evidence requires dated page index and eligible raster" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a,
        "# wikidict-namespace-registry-v1\n# wiki\ttlwiktionary\n# dump-date\t20261001\n# content-language\ttl\n" ++
        "0\t\t\tcase-sensitive\t0\t1\t0\t\tmain\tdictionary_entries\n" ++
        "6\tTalaksan\tFile\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\tImage\n" ++
        "10\tPadron\tTemplate\tcase-sensitive\t1\t0\t0\t\tcompile_only\tstandard_build_input\tSuleras\n" ++
        "14\tKategorya\tCategory\tcase-sensitive\t0\t0\t0\t\tcompile_only\tstandard_build_input\tKaurian\n");
    defer ns.deinit();
    const file = "Talaksan:St Mary's Catherdral, Perth.JPG";
    const record: Record = .{ .canonical_file = file, .file_sha1 = "30706e3f093b9913ddce7af7366b340b5f81af8f",
        .file_timestamp = "2006-07-12T08:30:29Z", .original_width = 1403, .original_height = 1659,
        .format = .thumbnail, .width_px = 250, .height_px = null, .sizing = .requested_fit,
        .proof_kind = "thumbnail-width-not-above-original" };
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = &.{record}, .file_authority = true, .height_bound_records = &.{.bitmap} };
    defer registry.deinit();
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
    registry.reviewed_thumbnail_site = true;
    try std.testing.expect(try Registry.defaultThumbnailFile(&registry, a, file));
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, "Other.JPG"));
    try std.testing.expect(!registry.defaultThumbnailPageIndex("other index", @as([32]u8, @splat(0))));
    var defaults_sha: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&defaults_sha, "5d1f92c77da2ccdb88c5ac16b5fd42de11425a6b28873ac8918ca23fbab3638f");
    try std.testing.expect(!registry.defaultThumbnailPageIndex("other index", defaults_sha));
    registry.file_authority = false;
    try std.testing.expect(!try Registry.defaultThumbnailFile(&registry, a, file));
}

test "intrinsic raster axes require the matching canonical record and independent file evidence" {
    const a = std.testing.allocator;
    var ns = try JpegTestSource.namespace(a);
    defer ns.deinit();
    const actual = JpegTestSource.records[0];
    var record = actual;
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = (&record)[0..1], .file_authority = true, .height_bound_records = &.{.jpeg_unrotated} };
    defer registry.deinit();
    const size = (try Registry.resolveIntrinsicSize(&registry, a, actual.canonical_file)).?;
    try std.testing.expectEqual(actual.original_width, size.width_px);
    try std.testing.expectEqual(actual.original_height, size.height_px);
    try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, JpegTestSource.files[1]) == null);
    for ([_]HeightBound{ .bitmap, .none, .png, .gif, .webp, .svg_redundant_height }) |classification| {
        registry.height_bound_records = (&classification)[0..1];
        try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, actual.canonical_file) == null);
    }
    registry.height_bound_records = &.{};
    try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, actual.canonical_file) == null);
    registry.height_bound_records = &.{.jpeg_unrotated};
    registry.file_authority = false;
    try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, actual.canonical_file) == null);
    registry.file_authority = true;
    for ([_]u32{ 0, 2147483648 }) |invalid_axis| {
        record.original_height = invalid_axis;
        try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, actual.canonical_file) == null);
        record = actual;
        record.original_width = invalid_axis;
        try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, actual.canonical_file) == null);
        record = actual;
    }
}

test "figure sizing JPEG replay rejects rehashed MIME axes and file identity substitutions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var ns = try JpegTestSource.namespace(a); defer ns.deinit();
    for (0..8) |case| {
        var value = try std.json.parseFromSliceLeaky(Value, a, JpegTestSource.raw, .{ .allocate = .alloc_always });
        const page = &value.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        const image_value = &page.object.getPtr("imageinfo").?.array.items[0];
        switch (case) {
            0 => try image_value.object.put(a, "mime", .{ .string = "image/gif" }),
            1 => try image_value.object.put(a, "mediatype", .{ .string = "DRAWING" }),
            2 => try image_value.object.put(a, "width", .{ .integer = 2899 }),
            3 => try image_value.object.put(a, "height", .{ .integer = 2251 }),
            4 => try image_value.object.put(a, "sha1", .{ .string = JpegTestSource.records[0].file_sha1 }),
            5 => try image_value.object.put(a, "width", .{ .number_string = "2251.0" }),
            6 => try image_value.object.put(a, "timestamp", .{ .string = "2026-11-08T16:32:44.0000001Z" }),
            7 => { _ = page.object.swapRemove("imageinfo"); },
            else => unreachable,
        }
        const raw = try std.json.Stringify.valueAlloc(a, value, .{});
        if (case == 5) {
            const lexical = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false });
            const token = lexical.object.get("query").?.object.get("pages").?.array.items[0].object.get("imageinfo").?.array.items[0].object.get("width").?;
            try std.testing.expect(token == .number_string);
            try std.testing.expectEqualStrings("2251.0", token.number_string);
        }
        const projection = try JpegTestSource.projection(a, &ns, raw);
        try std.testing.expectError(error.InvalidFigureSizingSource, Registry.init(a, projection, raw, raw, &ns, accepted_core, generator_sha256));
    }
}

test "figure sizing compound profile preserves the full record preallocation boundary" {
    const a = std.testing.allocator;
    const prefix = "{\"source_profile\":{\"handler_families\":{\"image/svg+xml\":{},\"image/svg\":{},\"image/jpeg\":{},\"image/png\":{},\"image/tiff\":{}},\"media_extensions\":{}},\"records\":[";
    var bytes: std.ArrayList(u8) = .empty; defer bytes.deinit(a);
    try bytes.appendSlice(a, prefix);
    for (0..max_records) |i| {
        if (i != 0) try bytes.append(a, ',');
        try bytes.appendSlice(a, "{}");
    }
    try bytes.appendSlice(a, "]}");
    try preflight(bytes.items, true);
    bytes.shrinkRetainingCapacity(bytes.items.len - 2);
    try bytes.appendSlice(a, ",{}]}");
    try std.testing.expectError(error.InvalidFigureSizingSource, preflight(bytes.items, true));
}

const TiffTestSource = struct {
    const raw = @embedFile("testdata/figure-sizing/eo-png-tiff-site.raw.json");
    fn image(a: A) !Value {
        const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
        const query = try field(root, "query");
        const pages = try field(query, "pages");
        for (pages.array.items) |page| {
            const images = try field(page, "imageinfo");
            const item = images.array.items[0];
            if (equal(try string(item, "mime"), "image/tiff")) return item;
        }
        return error.TestUnexpectedResult;
    }
    fn named(list: *Value, name: []const u8) !*Value {
        if (list.* != .array) return error.TestUnexpectedResult;
        for (list.array.items) |*node| if (equal(try string(node.*, "name"), name))
            return node.object.getPtr("value") orelse error.TestUnexpectedResult;
        return error.TestUnexpectedResult;
    }
};

test "figure sizing PNG and single page TIFF retain exact handler axes and reject ambiguous metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(digestMatches(TiffTestSource.raw, "b6c16369227849d5824c31ef26f52daa50f4d2fc38ddcd8704e10316ac738d06"));
    // This exact response has depth12,399 objects and33 arrays; the existing
    // response byte/depth bounds remain unchanged by the metadata replay.
    try preflight(TiffTestSource.raw, false);
    try std.testing.expectEqualStrings("MediaWiki\\Media\\PNGHandler", (handlerFamily("image/png") orelse return error.TestUnexpectedResult).handler_class);
    try std.testing.expectEqualStrings("MediaWiki\\Extension\\PagedTiffHandler\\PagedTiffHandler", (handlerFamily("image/tiff") orelse return error.TestUnexpectedResult).handler_class);
    try std.testing.expect(handlerFamily("image/gif") == null);
    const original = try TiffTestSource.image(a);
    try std.testing.expectEqual(@as(u32, 2420), try positive(original, "width"));
    try std.testing.expectEqual(@as(u32, 3000), try positive(original, "height"));
    try tiffPageAxes(a, original, 2420, 3000, false);
    var string_page = try TiffTestSource.image(a);
    const string_metadata = string_page.object.getPtr("metadata").?;
    const string_pages = try TiffTestSource.named(string_metadata, "page_data");
    try string_pages.array.items[0].object.put(a, "name", .{ .string = "1" });
    try tiffPageAxes(a, string_page, 2420, 3000, false);
    for (0..17) |case| {
        var image = try TiffTestSource.image(a);
        const metadata = image.object.getPtr("metadata").?;
        const pages = try TiffTestSource.named(metadata, "page_data");
        const page = pages.array.items[0].object.getPtr("value").?;
        switch (case) {
            0 => try image.object.put(a, "pagecount", .{ .integer = 2 }),
            1 => try image.object.put(a, "pagecount", .{ .bool = true }),
            2 => (try TiffTestSource.named(metadata, "page_count")).* = .{ .float = 1.0 },
            3 => (try TiffTestSource.named(metadata, "first_page")).* = .{ .integer = 0 },
            4 => (try TiffTestSource.named(metadata, "last_page")).* = .{ .integer = 2 },
            5 => (try TiffTestSource.named(metadata, "TIFF_METADATA_VERSION")).* = .{ .string = "1.3" },
            6 => try pages.array.append(pages.array.items[0]),
            7 => try pages.array.items[0].object.put(a, "name", .{ .string = "01" }),
            8 => try pages.array.items[0].object.put(a, "name", .{ .bool = true }),
            9 => (try TiffTestSource.named(page, "page")).* = .{ .integer = 2 },
            10 => (try TiffTestSource.named(page, "width")).* = .{ .integer = 3000 },
            11 => (try TiffTestSource.named(page, "height")).* = .{ .bool = true },
            12 => try metadata.array.append(metadata.array.items[0]),
            13 => try page.array.append(page.array.items[0]),
            14 => try metadata.array.items[0].object.put(a, "extra", .null),
            15 => try metadata.array.items[1].object.put(a, "name", .{ .string = "errors" }),
            16 => try metadata.array.items[1].object.put(a, "name", .{ .string = "_error" }),
            else => unreachable,
        }
        try std.testing.expectError(invalid, tiffPageAxes(a, image, 2420, 3000, false));
    }
    var oversized: Value = .{ .array = std.array_list.Managed(Value).init(a) };
    try oversized.array.appendNTimes(.null, 4097);
    try std.testing.expectError(invalid, metadataFields(a, oversized));
}

test "figure sizing TIFF metadata map ownership preserves allocation failure cleanup" {
    const Check = struct {
        fn replay(a: A, image: Value) !void { try tiffPageAxes(a, image, 2420, 3000, false); }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const image = try TiffTestSource.image(arena.allocator());
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.replay, .{image});
}

test "figure sizing replays actual normal PNG TIFF and JPEG tuples with strict single page metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-sizing/eo-namespace-registry.tsv")); defer ns.deinit();
    const projection = @embedFile("testdata/figure-sizing/eo-figure-sizing.json");
    const raw = TiffTestSource.raw;
    var registry = try Registry.init(a, projection, raw, raw, &ns, accepted_core, generator_sha256); defer registry.deinit();
    // Expected identities/axes come from the retained source response, not the
    // projection generator. All six selected occurrences request200/noheight.
    const Expected = struct { file: []const u8, sha1: []const u8, timestamp: []const u8, width: u32, height: u32 };
    const expected = [_]Expected{
        .{ .file = "Dosiero:A close-up view of a five-yard dipper on electric shovel - NARA - 294280.tif", .sha1 = "31903129101b972514e4d035cdda76a3e51ef8bb", .timestamp = "2011-09-19T18:18:35Z", .width = 2420, .height = 3000 },
        .{ .file = "Dosiero:A view of rental buckets for devotees in Siththar Temple, Salem.JPG", .sha1 = "d5ffe47b311d3b99f34fbde18702da4a6ae956b6", .timestamp = "2011-12-26T20:05:49Z", .width = 3648, .height = 2736 },
        .{ .file = "Dosiero:Abortkübel.jpg", .sha1 = "72441fb532bb052269a857c0164aee981dafe39a", .timestamp = "2011-07-25T09:54:32Z", .width = 1500, .height = 1125 },
        .{ .file = "Dosiero:Balde.PNG", .sha1 = "9048d45172267cefa0366a1f8cecc47e1852467b", .timestamp = "2022-03-03T07:41:54Z", .width = 202, .height = 226 },
        .{ .file = "Dosiero:Closet Abortkuebel.jpg", .sha1 = "288424568b9920a151445c8031865d91643c3195", .timestamp = "2011-02-25T21:38:26Z", .width = 2800, .height = 2100 },
        .{ .file = "Dosiero:River cane soaking, Cherokee Camp, Colonial Williamsburg - Stierch.jpg", .sha1 = "a6164c05d93f0703f8e6f428ce8e41eb1284afa0", .timestamp = "2010-06-10T02:01:28Z", .width = 768, .height = 1024 },
    };
    try std.testing.expectEqual(expected.len, registry.records.len);
    for (registry.records, expected) |record, source| {
        try std.testing.expectEqualStrings(source.file, record.canonical_file);
        try std.testing.expectEqualStrings(source.sha1, record.file_sha1);
        try std.testing.expectEqualStrings(source.timestamp, record.file_timestamp);
        try std.testing.expectEqual(source.width, record.original_width);
        try std.testing.expectEqual(source.height, record.original_height);
        try std.testing.expectEqual(@as(u32, 200), record.width_px);
        try std.testing.expectEqual(@as(?u32, null), record.height_px);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, source.file, .thumbnail, 200, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, source.file, .thumbnail, 201, null));
    }
    try std.testing.expectError(invalid, Registry.init(a, projection, raw, raw, &ns, null, generator_sha256));
    var other = try TestSource.namespace(a); defer other.deinit();
    try std.testing.expectError(invalid, Registry.init(a, projection, raw, raw, &other, accepted_core, generator_sha256));
    for (0..4) |case| {
        var changed = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
        const pages = changed.object.getPtr("query").?.object.getPtr("pages").?;
        var selected: ?*Value = null;
        for (pages.array.items) |*page| {
            const image = &page.object.getPtr("imageinfo").?.array.items[0];
            if (equal(try string(image.*, "mime"), "image/tiff")) selected = image;
        }
        const image = selected orelse return error.TestUnexpectedResult;
        const metadata = image.object.getPtr("metadata").?;
        const page_data = try TiffTestSource.named(metadata, "page_data");
        const page = page_data.array.items[0].object.getPtr("value").?;
        switch (case) {
            0 => try image.object.put(a, "pagecount", .{ .number_string = "1.0" }),
            1 => (try TiffTestSource.named(page, "width")).* = .{ .number_string = "2420.0" },
            2 => try metadata.array.append(metadata.array.items[0]),
            3 => try page_data.array.items[0].object.put(a, "name", .{ .string = "01" }),
            else => unreachable,
        }
        const changed_raw = try std.json.Stringify.valueAlloc(a, changed, .{});
        if (case < 2) {
            const lexical = try std.json.parseFromSliceLeaky(Value, a, changed_raw, .{ .parse_numbers = false });
            const lexical_pages = (try field(try field(lexical, "query"), "pages")).array.items;
            var checked = false;
            for (lexical_pages) |item| {
                var candidate = (try field(item, "imageinfo")).array.items[0];
                if (!equal(try string(candidate, "mime"), "image/tiff")) continue;
                var token = try field(candidate, "pagecount");
                if (case == 1) {
                    const fields = candidate.object.getPtr("metadata").?;
                    const data = try TiffTestSource.named(fields, "page_data");
                    token = (try TiffTestSource.named(data.array.items[0].object.getPtr("value").?, "width")).*;
                }
                try std.testing.expect(token == .number_string);
                try std.testing.expectEqualStrings(if (case == 0) "1.0" else "2420.0", token.number_string);
                checked = true;
            }
            try std.testing.expect(checked);
        }
        var changed_projection = try std.json.parseFromSliceLeaky(Value, a, projection, .{ .allocate = .alloc_always });
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(changed_raw, &hash, .{});
        const digest = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
        try changed_projection.object.put(a, "raw_sha256", .{ .string = digest });
        try changed_projection.object.getPtr("source_profile").?.object.put(a, "site_raw_sha256", .{ .string = digest });
        const changed_bytes = try std.json.Stringify.valueAlloc(a, changed_projection, .{});
        try std.testing.expectError(invalid, Registry.init(a, changed_bytes, changed_raw, changed_raw, &ns, accepted_core, generator_sha256));
    }
}

const ObservedSvgTestSource = struct {
    const Fixture = struct { projection: []const u8, raw: []const u8, site: []const u8 };
    fn make(a: A, ns: *const namespaces.Registry, mode: usize) !Fixture {
        const input = try FileTestSource.make(a, ns, false);
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, input.projection, .{ .allocate = .alloc_always });
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{ .allocate = .alloc_always });
        var base = try std.json.parseFromSliceLeaky(Value, a, original.batches[0].response, .{ .allocate = .alloc_always });
        var site = try std.json.parseFromSliceLeaky(Value, a, TestSource.site, .{ .allocate = .alloc_always });
        try base.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = compatible_core });
        try site.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = compatible_core });
        var fact = doc.records[0];
        fact.original_width = 103; fact.original_height = 94;
        fact.observed_svg_width_px = 250; fact.observed_batch = 1;
        const base_image = &base.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        try base_image.object.put(a, "width", .{ .integer = 103 });
        try base_image.object.put(a, "height", .{ .integer = 94 });
        if (mode == 1) {
            fact.mime = "image/jpeg"; fact.mediatype = "BITMAP";
            try base_image.object.put(a, "mime", .{ .string = fact.mime });
            try base_image.object.put(a, "mediatype", .{ .string = fact.mediatype });
        }
        const base_bytes = try std.json.Stringify.valueAlloc(a, base, .{});
        var observed = try std.json.parseFromSliceLeaky(Value, a, base_bytes, .{ .allocate = .alloc_always });
        const image_value = &observed.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        try image_value.object.put(a, "thumbwidth", .{ .integer = if (mode == 8) 251 else 250 });
        try image_value.object.put(a, "thumbheight", .{ .integer = if (mode == 2) 229 else 228 });
        try image_value.object.put(a, "url", .{ .string = "https://upload.wikimedia.org/original.svg?utm_content=original" });
        try image_value.object.put(a, "thumburl", .{ .string = if (mode == 4)
            "https://upload.wikimedia.org/original.svg?utm_content=thumbnail" else "https://thumb.wikimedia.org/rendered.png?utm_content=thumbnail" });
        const attributes = try std.json.Stringify.valueAlloc(a, .{ .width = @as(u32, 250), .height = @as(u32, if (mode == 3) 229 else 228) }, .{});
        if (mode != 5) try image_value.object.put(a, "thumbattribs", try std.json.parseFromSliceLeaky(Value, a, attributes, .{}));
        if (mode == 6) try image_value.object.put(a, "sha1", .{ .string = "0000000000000000000000000000000000000000" });
        if (mode == 7) try observed.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = accepted_core });
        if (mode == 10) try image_value.object.put(a, "thumberror", .{ .string = "conversion failed" });
        if (mode == 11) try image_value.object.put(a, "thumburl", .{ .string = "https://user@thumb.wikimedia.org/rendered.png" });
        const observed_bytes = try std.json.Stringify.valueAlloc(a, observed, .{});
        const batches = [_]RawFileBatch{
            .{ .requests = &.{TestSource.file}, .response = base_bytes },
            .{ .requests = &.{TestSource.file}, .response = observed_bytes, .observed_svg_width_px = if (mode == 9) null else 250 },
        };
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &batches }, .{});
        const site_bytes = try std.json.Stringify.valueAlloc(a, site, .{});
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        doc.raw_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
        doc.core_revision = compatible_core;
        doc.source_profile = try TestSource.profileValue(a, site_bytes);
        doc.records = &.{fact};
        return .{ .projection = try std.json.Stringify.valueAlloc(a, doc, .{}), .raw = raw, .site = site_bytes };
    }
};

test "observed SVG upscale is exact width corroboration with independent default source identity" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
    const input = try ObservedSvgTestSource.make(arena.allocator(), &ns, 0);
    var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    arena.deinit(); live = false;
    // The measured250 fact also attests width-independent raster mode.
    for ([_]u32{ 1, 103, 104, 249, 250, 251, 500, std.math.maxInt(u32) }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, null));
    for ([_]?u32{ null, 0 }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, 228));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, 250, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Missing.svg", .thumbnail, 250, null));
    // Source-compatible cores do not relabel either the file or defaults observation.
    for ([_][]const u8{ accepted_core, compatible_core, current_core }) |file_core| {
        var family_arena = std.heap.ArenaAllocator.init(a); defer family_arena.deinit();
        const scratch = family_arena.allocator();
        const original = try ObservedSvgTestSource.make(scratch, &ns, 0);
        const family_raw = try std.mem.replaceOwned(u8, scratch, original.raw, compatible_core, file_core);
        const family_site = try std.mem.replaceOwned(u8, scratch, original.site, compatible_core, file_core);
        var family_doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, original.projection, .{});
        family_doc.core_revision = file_core;
        var family_hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(family_raw, &family_hash, .{});
        family_doc.raw_sha256 = try scratch.dupe(u8, &std.fmt.bytesToHex(family_hash, .lower));
        family_doc.source_profile = try TestSource.profileValue(scratch, family_site);
        const family_projection = try std.json.Stringify.valueAlloc(scratch, family_doc, .{});
        for ([_][]const u8{ accepted_core, compatible_core, current_core }) |default_core| {
            var family_registry = try Registry.init(a, family_projection, family_raw, family_site, &ns, default_core, generator_sha256);
            defer family_registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&family_registry, a, TestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&family_registry, a, TestSource.file, .thumbnail, 251, null));
        }
        try std.testing.expectError(invalid, Registry.init(a, family_projection, family_raw, family_site, &ns, "ffffffffffffffffffffffffffffffffffffffff", generator_sha256));
        family_doc.core_revision = "ffffffffffffffffffffffffffffffffffffffff";
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(scratch, family_doc, .{}), family_raw, family_site, &ns, file_core, generator_sha256));
    }
    // An old generator's empty document grants no widths. Its original
    // matching source/site core contract remains valid outside the policy cores.
    for ([_][]const u8{ compatible_core, "0000000000000000000000000000000000000000" }) |empty_core| {
        var empty_arena = std.heap.ArenaAllocator.init(a); defer empty_arena.deinit();
        const scratch = empty_arena.allocator();
        const empty = try FileTestSource.make(scratch, &ns, true);
        var empty_doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, empty.projection, .{});
        empty_doc.core_revision = empty_core;
        empty_doc.generator_sha256 = "5275665a3638480185984f0702b4248bc42ba8cb5a24428ea01a8eb1e6f0c550";
        var empty_site = try std.json.parseFromSliceLeaky(Value, scratch, TestSource.site, .{ .allocate = .alloc_always });
        try empty_site.object.getPtr("query").?.object.getPtr("general").?.object.put(scratch, "git-hash", .{ .string = empty_core });
        var empty_registry = try Registry.init(a, try std.json.Stringify.valueAlloc(scratch, empty_doc, .{}),
            empty.raw, try std.json.Stringify.valueAlloc(scratch, empty_site, .{}), &ns, empty_core, generator_sha256);
        defer empty_registry.deinit();
        try std.testing.expectEqual(@as(usize, 0), empty_registry.records.len);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&empty_registry, a, TestSource.file, .thumbnail, 250, null));
    }
}

test "observed SVG supplement rejects bitmap stale identity native URL incomplete axes and ordinary duplicates" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for (1..12) |mode| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const input = try ObservedSvgTestSource.make(arena.allocator(), &ns, mode);
        try std.testing.expectError(invalid, Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256));
    }
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try ObservedSvgTestSource.make(arena.allocator(), &ns, 0);
    for ([_]?[]const u8{ null, "79b81ba96674efc8a803fc956bc501d347d440d2" }) |source_core|
        try std.testing.expectError(invalid, Registry.init(a, input.projection, input.raw, input.site, &ns, source_core, generator_sha256));
}

test "observed SVG corroboration preserves allocation failure ownership" {
    const Check = struct {
        fn replay(a: A, input: ObservedSvgTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try Registry.init(a, input.projection, input.raw, input.site, ns, accepted_core, generator_sha256);
            defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
        }
    };
    var ns = try TestSource.namespace(std.testing.allocator); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const input = try ObservedSvgTestSource.make(arena.allocator(), &ns, 0);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.replay, .{ input, &ns });
}

const StreamTestSource = struct {
    const Fixture = ObservedSvgTestSource.Fixture;
    const Slice = struct {
        bytes: []const u8,
        chunk: usize = 65536,
        fn readAt(context: *anyopaque, out: []u8, offset: u64) !usize {
            const self: *Slice = @ptrCast(@alignCast(context));
            if (offset >= self.bytes.len) return 0;
            const start: usize = @intCast(offset);
            const n = @min(out.len, self.chunk, self.bytes.len - start);
            @memcpy(out[0..n], self.bytes[start..][0..n]);
            return n;
        }
        fn input(self: *Slice) StreamInput { return .{ .context = self, .read_at = readAt, .size = self.bytes.len }; }
    };
    fn append(a: A, out: *std.ArrayList(u8), value: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(bytes);
        try out.appendSlice(a, bytes);
        try out.append(a, '\n');
    }
    fn parts(a: A, doc: FilesDocument, batches: []const RawFileBatch, site: []const u8) !Fixture {
        var observed: usize = 0;
        for (batches) |batch| if (batch.observed_svg_width_px != null or batch.observed_svg_occurrences != null or batch.jpeg_metadata_only != null) { observed += 1; };
        var raw: std.ArrayList(u8) = .empty;
        try append(a, &raw, RawStreamHeader{ .schema = raw_stream_schema, .wiki = doc.wiki,
            .core_revision = doc.core_revision, .namespace_registry_sha256 = doc.namespace_registry_sha256,
            .base_batches = batches.len - observed, .observed_batches = observed, .records_count = doc.records.len });
        for (batches) |batch| try append(a, &raw, batch);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw.items, &hash, .{});
        var projection: std.ArrayList(u8) = .empty;
        try append(a, &projection, StreamHeader{ .schema = stream_schema, .wiki = doc.wiki,
            .content_language = doc.content_language, .core_revision = doc.core_revision,
            .namespace_registry_sha256 = doc.namespace_registry_sha256,
            .raw_sha256 = &std.fmt.bytesToHex(hash, .lower), .generator_sha256 = file_generator_sha256,
            .source_profile = doc.source_profile, .records_count = doc.records.len,
            .base_batches = batches.len - observed, .observed_batches = observed, .raw_bytes = raw.items.len });
        for (doc.records) |fact| try append(a, &projection, fact);
        return .{ .projection = try projection.toOwnedSlice(a), .raw = try raw.toOwnedSlice(a), .site = site };
    }
    fn convert(a: A, input: Fixture) !Fixture {
        const doc = try std.json.parseFromSliceLeaky(FilesDocument, a, input.projection, .{});
        const batches = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{});
        return parts(a, doc, batches.batches, input.site);
    }
    fn init(a: A, fixture: Fixture, ns: *const namespaces.Registry, chunk: usize) !Registry {
        var p: Slice = .{ .bytes = fixture.projection, .chunk = chunk };
        var r: Slice = .{ .bytes = fixture.raw, .chunk = chunk };
        var projection = p.input(); var raw = r.input();
        var result = try Registry.initStream(a, &projection, &raw, fixture.site, ns, accepted_core);
        errdefer result.deinit();
        try std.testing.expect(projection.digest != null and raw.digest != null);
        return result;
    }
    fn initFreshScratch(a: A, fixture: Fixture, ns: *const namespaces.Registry, chunk: usize) !Registry {
        var p: Slice = .{ .bytes = fixture.projection, .chunk = chunk };
        var r: Slice = .{ .bytes = fixture.raw, .chunk = chunk };
        var projection = p.input(); var raw = r.input();
        var result = try Registry.initStreamWithScratchReset(.free_all, a, &projection, &raw, fixture.site, ns, .{ .core = accepted_core });
        errdefer result.deinit();
        try std.testing.expect(projection.digest != null and raw.digest != null);
        return result;
    }
};

test "streamed Figure facts preserve legacy policies and exact SVG supplements after source release" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
    const input = try ObservedSvgTestSource.make(arena.allocator(), &ns, 0);
    const streamed = try StreamTestSource.convert(arena.allocator(), input);
    var legacy = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256);
    defer legacy.deinit();
    var old_doc = try std.json.parseFromSliceLeaky(FilesDocument, arena.allocator(), input.projection, .{});
    old_doc.generator_sha256 = "ed4aade60ba51fe013fa99a53f4e190d0958a54bb4be5a8811082bda99be5783";
    const old_projection = try std.json.Stringify.valueAlloc(arena.allocator(), old_doc, .{});
    var old_legacy = try Registry.init(a, old_projection, input.raw, input.site, &ns, accepted_core, generator_sha256);
    defer old_legacy.deinit();
    try std.testing.expectEqualDeep(legacy.records, old_legacy.records);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&old_legacy, a, TestSource.file, .thumbnail, 250, null));
    for ([_][]const u8{ "5275665a3638480185984f0702b4248bc42ba8cb5a24428ea01a8eb1e6f0c550", "0000000000000000000000000000000000000000000000000000000000000000" }) |unproved| {
        old_doc.generator_sha256 = unproved;
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(arena.allocator(), old_doc, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256));
    }
    const header_end = std.mem.indexOfScalar(u8, streamed.projection, '\n').?;
    var old_header = try std.json.parseFromSliceLeaky(StreamHeader, arena.allocator(), streamed.projection[0..header_end], .{});
    old_header.generator_sha256 = "ed4aade60ba51fe013fa99a53f4e190d0958a54bb4be5a8811082bda99be5783";
    const old_stream = try std.mem.concat(arena.allocator(), u8, &.{ try std.json.Stringify.valueAlloc(arena.allocator(), old_header, .{}), streamed.projection[header_end..] });
    try std.testing.expectError(invalid, StreamTestSource.init(a, .{ .projection = old_stream, .raw = streamed.raw, .site = streamed.site }, &ns, 7));
    // The prior qualified producer remains an exact supported source contract.
    old_doc.generator_sha256 = previous_stream_generator_sha256;
    var previous_legacy = try Registry.init(a, try std.json.Stringify.valueAlloc(arena.allocator(), old_doc, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256);
    defer previous_legacy.deinit();
    old_header.generator_sha256 = previous_stream_generator_sha256;
    const previous_projection = try std.mem.concat(arena.allocator(), u8, &.{ try std.json.Stringify.valueAlloc(arena.allocator(), old_header, .{}), streamed.projection[header_end..] });
    var previous_stream = try StreamTestSource.init(a, .{ .projection = previous_projection, .raw = streamed.raw, .site = streamed.site }, &ns, 7);
    defer previous_stream.deinit();
    old_header.generator_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
    const unknown_projection = try std.mem.concat(arena.allocator(), u8, &.{ try std.json.Stringify.valueAlloc(arena.allocator(), old_header, .{}), streamed.projection[header_end..] });
    try std.testing.expectError(invalid, StreamTestSource.init(a, .{ .projection = unknown_projection, .raw = streamed.raw, .site = streamed.site }, &ns, 7));
    var registry = try StreamTestSource.init(a, streamed, &ns, 7); defer registry.deinit();
    arena.deinit(); live = false;
    try std.testing.expectEqualDeep(legacy.records, previous_legacy.records);
    try std.testing.expectEqualDeep(legacy.records, previous_stream.records);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&previous_legacy, a, TestSource.file, .thumbnail, 250, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&previous_stream, a, TestSource.file, .thumbnail, 250, null));
    try std.testing.expectEqualDeep(legacy.records, registry.records);
    // Stream replay retains the same validated raster-mode proof as the JSON
    // file-facts path; serialization does not narrow its logical-width policy.
    for ([_]u32{ 1, 103, 104, 249, 250, 251, 500, std.math.maxInt(u32) }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, null));
    for ([_]?u32{ null, 0 }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, width, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, 228));
}

test "streamed Figure authority rejects truncated trailing corrupt and inconsistent records before return" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const input = try ObservedSvgTestSource.make(temp, &ns, 0);
    const good = try StreamTestSource.convert(temp, input);
    for (0..9) |mode| {
        var fixture = good;
        switch (mode) {
            0 => fixture.projection = good.projection[0 .. good.projection.len - 1],
            1 => fixture.raw = good.raw[0 .. good.raw.len - 1],
            2 => fixture.projection = try std.mem.concat(temp, u8, &.{ good.projection, "{}\n" }),
            3 => fixture.raw = try std.mem.concat(temp, u8, &.{ good.raw, "{}\n" }),
            else => {
                const end = std.mem.indexOfScalar(u8, good.projection, '\n').?;
                var header = try std.json.parseFromSliceLeaky(StreamHeader, temp, good.projection[0..end], .{});
                switch (mode) {
                    4 => header.raw_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
                    5 => header.records_count += 1,
                    6 => header.raw_bytes += 1,
                    7 => { header.base_batches = 2; header.observed_batches = 0; },
                    8 => header.namespace_registry_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
                    else => unreachable,
                }
                const first = try std.json.Stringify.valueAlloc(temp, header, .{});
                fixture.projection = try std.mem.concat(temp, u8, &.{ first, good.projection[end..] });
            },
        }
        if (mode == 1 or mode == 3) {
            // Keep the external length/hash coherent so these cases reach the
            // final-line and extra-record checks, not just the digest guard.
            const end = std.mem.indexOfScalar(u8, fixture.projection, '\n').?;
            var header = try std.json.parseFromSliceLeaky(StreamHeader, temp, fixture.projection[0..end], .{});
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(fixture.raw, &digest, .{});
            header.raw_bytes = fixture.raw.len;
            header.raw_sha256 = try temp.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
            const first = try std.json.Stringify.valueAlloc(temp, header, .{});
            fixture.projection = try std.mem.concat(temp, u8, &.{ first, fixture.projection[end..] });
        }
        try std.testing.expectError(invalid, StreamTestSource.init(a, fixture, &ns, 13));
    }
    for (1..12) |mode| {
        const bad = try ObservedSvgTestSource.make(temp, &ns, mode);
        const streamed = try StreamTestSource.convert(temp, bad);
        try std.testing.expectError(invalid, StreamTestSource.init(a, streamed, &ns, 29));
    }
}

test "streamed Figure records preserve empty authority and bounded line EOF semantics" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const empty = try FileTestSource.make(arena.allocator(), &ns, true);
    const input = try StreamTestSource.convert(arena.allocator(), .{ .projection = empty.projection, .raw = empty.raw, .site = TestSource.site });
    var registry = try StreamTestSource.init(a, input, &ns, 1); defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 0), registry.records.len);
    var slice: StreamTestSource.Slice = .{ .bytes = "12345\n", .chunk = 2 };
    var stream = slice.input();
    try std.testing.expectError(invalid, stream.line(a, 5));
    slice.bytes = "1234\r\n"; stream = slice.input();
    try std.testing.expectError(invalid, stream.line(a, 6));
    slice.bytes = "1234\n"; stream = slice.input();
    const line = (try stream.line(a, 5)).?; defer a.free(line);
    try std.testing.expectEqualStrings("1234", line);
    try stream.finish(a);
    try std.testing.expect(stream.digest != null);
}

test "streamed Figure batch scratch retains only compact facts beyond the old aggregate limit" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit(); const temp = arena.allocator();
    const initial = try FileTestSource.make(temp, &ns, false);
    var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, initial.projection, .{});
    const original = try std.json.parseFromSliceLeaky(RawFileBatches, temp, initial.raw, .{});
    const padding = try temp.alloc(u8, 1024 * 1024); @memset(padding, ' ');
    const facts = try temp.alloc(FileFact, 65);
    const batches = try temp.alloc(RawFileBatch, facts.len);
    for (facts, batches, 0..) |*fact, *batch, i| {
        const title = try std.fmt.allocPrint(temp, "Sary:Stream-{d:0>3}.svg", .{i});
        fact.* = doc.records[0]; fact.requested_file = title; fact.canonical_file = title; fact.batch = @intCast(i);
        var response = try std.json.parseFromSliceLeaky(Value, temp, original.batches[0].response, .{ .allocate = .alloc_always });
        const page = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        try page.object.put(temp, "title", .{ .string = title });
        try page.object.getPtr("imageinfo").?.array.items[0].object.put(temp, "canonicaltitle", .{ .string = title });
        const encoded = try std.json.Stringify.valueAlloc(temp, response, .{});
        const requests = try temp.alloc([]const u8, 1); requests[0] = title;
        batch.* = .{ .requests = requests, .response = try std.mem.concat(temp, u8, &.{ encoded, padding }) };
    }
    doc.records = facts;
    const fixture = try StreamTestSource.parts(temp, doc, batches, TestSource.site);
    try std.testing.expect(fixture.raw.len > max_metadata);
    var counted = std.testing.FailingAllocator.init(a, .{});
    var registry = try StreamTestSource.init(counted.allocator(), fixture, &ns, 65536);
    defer registry.deinit();
    arena.deinit(); live = false;
    try std.testing.expectEqual(@as(usize, 65), registry.records.len);
    // This checks retained allocations, not a claim about measured peak RSS.
    try std.testing.expect(counted.allocated_bytes - counted.freed_bytes < 4 * 1024 * 1024);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, "Sary:Stream-064.svg", .thumbnail, 512, null));
}

test "streamed Figure ownership propagates every allocation failure" {
    const Check = struct {
        fn replay(a: A, input: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.initFreshScratch(a, input, ns, 37); defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try ObservedSvgTestSource.make(arena.allocator(), &ns, 0);
    const streamed = try StreamTestSource.convert(arena.allocator(), input);
    try Check.replay(a, streamed, &ns);
    // Optional capacity preheating is not a required allocation. Sweep the
    // same reader with fresh scratch and deterministic allocation fallback.
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.replay, .{ streamed, &ns });
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "streamed figure file aliases require consistent facts and each response timestamp" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for (0..5) |case| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const scratch = arena.allocator();
        const input = try FileTestSource.make(scratch, &ns, false);
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, scratch, input.raw, .{ .allocate = .alloc_always });
        var batches: [2]RawFileBatch = undefined;
        var records: [2]FileFact = undefined;
        const aliases = [_][]const u8{ "Sary:A.svg", "Sary:B.svg" };
        for (aliases, 0..) |alias, index| {
            var response = try std.json.parseFromSliceLeaky(Value, scratch, original.batches[0].response, .{ .allocate = .alloc_always });
            const query = response.object.getPtr("query").?;
            const redirects = try std.json.Stringify.valueAlloc(scratch, .{.{ .from = alias, .to = TestSource.file }}, .{});
            try query.object.put(scratch, "redirects", try std.json.parseFromSliceLeaky(Value, scratch, redirects, .{ .allocate = .alloc_always }));
            const doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, input.projection, .{ .allocate = .alloc_always });
            records[index] = doc.records[0];
            records[index].requested_file = alias; records[index].batch = @intCast(index);
            if (index == 1 and case == 1) {
                try query.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0].object.put(scratch, "width", .{ .integer = 513 });
                records[index].original_width = 513;
            }
            if (index == 1 and (case == 2 or case == 4)) {
                // A canonical name cannot simultaneously be an explicit miss.
                records[index] = .{ .requested_file = if (case == 4) alias else TestSource.file, .canonical_file = TestSource.file,
                    .state = .missing, .batch = 1, .file_sha1 = "", .file_timestamp = "",
                    .original_width = 0, .original_height = 0, .mime = "", .mediatype = "" };
                const pages = try std.json.Stringify.valueAlloc(scratch, .{.{ .title = TestSource.file, .ns = 6, .imagerepository = "", .missing = true }}, .{});
                if (case == 2) _ = query.object.swapRemove("redirects");
                try query.object.put(scratch, "pages", try std.json.parseFromSliceLeaky(Value, scratch, pages, .{ .allocate = .alloc_always }));
            }
            if (index == 0 and case == 3) try response.object.put(scratch, "curtimestamp", .{ .string = "2020-01-01T00:00:00Z" });
            const request = try scratch.alloc([]const u8, 1);
            request[0] = records[index].requested_file;
            batches[index] = .{ .requests = request, .response = try std.json.Stringify.valueAlloc(scratch, response, .{}) };
        }
        const raw = try std.json.Stringify.valueAlloc(scratch, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &batches }, .{});
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, input.projection, .{ .allocate = .alloc_always });
        const raw_digest = std.fmt.bytesToHex(hash, .lower);
        doc.records = &records; doc.raw_sha256 = &raw_digest;
        const projection = try std.json.Stringify.valueAlloc(scratch, doc, .{});
        if (case != 0) {
            try std.testing.expectError(invalid, StreamTestSource.init(a, try StreamTestSource.convert(scratch, .{ .projection = projection, .raw = raw, .site = TestSource.site }), &ns, 19));
        } else {
            var registry = try StreamTestSource.init(a, try StreamTestSource.convert(scratch, .{ .projection = projection, .raw = raw, .site = TestSource.site }), &ns, 19); defer registry.deinit();
            for ([_][]const u8{ aliases[0], aliases[1], TestSource.file }) |name|
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, 401, null));
        }
    }
}

test "height-only bitmap thumbnails retain original width bounds without source or rounding guesses" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const Case = struct { mime: []const u8, width: u32, height: u32, bound: u32 };
    // Existing requested_fit keeps these bounds: landscape356x200,
    // portrait112x200, square200x200, and no-upscale550x550. MediaHandler
    // fitBoxWidth and ImageHandler retain the authored height when it binds.
    for ([_]Case{
        .{ .mime = "image/png", .width = 180, .height = 180, .bound = 250 },
        .{ .mime = "image/png", .width = 1600, .height = 900, .bound = 200 },
        .{ .mime = "image/jpeg", .width = 900, .height = 1600, .bound = 200 },
        .{ .mime = "image/png", .width = 550, .height = 550, .bound = 200 },
        .{ .mime = "image/jpeg", .width = 550, .height = 550, .bound = 1000 },
        .{ .mime = "image/png", .width = 1, .height = 1000, .bound = 1 },
        .{ .mime = "image/png", .width = 4, .height = 3, .bound = 2 },
        .{ .mime = "image/jpeg", .width = 3, .height = 4, .bound = 2 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
        const temp = arena.allocator();
        const initial = try FileTestSource.make(temp, &ns, false);
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, initial.projection, .{});
        const raw_doc = try std.json.parseFromSliceLeaky(RawFileBatches, temp, initial.raw, .{});
        var response = try std.json.parseFromSliceLeaky(Value, temp, raw_doc.batches[0].response, .{ .allocate = .alloc_always });
        const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        try image.object.put(temp, "width", .{ .integer = case.width });
        try image.object.put(temp, "height", .{ .integer = case.height });
        try image.object.put(temp, "mime", .{ .string = case.mime });
        try image.object.put(temp, "mediatype", .{ .string = "BITMAP" });
        var fact = doc.records[0]; fact.mime = case.mime; fact.mediatype = "BITMAP";
        fact.original_width = case.width; fact.original_height = case.height; doc.records = &.{fact};
        const response_bytes = try std.json.Stringify.valueAlloc(temp, response, .{});
        const batches = [_]RawFileBatch{.{ .requests = raw_doc.batches[0].requests, .response = response_bytes }};
        const raw_bytes = try std.json.Stringify.valueAlloc(temp, RawFileBatches{ .schema = raw_doc.schema, .batches = &batches }, .{});
        var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw_bytes, &digest, .{});
        doc.raw_sha256 = try temp.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        const projection = try std.json.Stringify.valueAlloc(temp, doc, .{});
        var registry = try Registry.init(a, projection, raw_bytes, TestSource.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
        const streamed = try StreamTestSource.convert(temp, .{ .projection = projection, .raw = raw_bytes, .site = TestSource.site });
        var stream_registry = try StreamTestSource.init(a, streamed, &ns, 7); defer stream_registry.deinit();
        arena.deinit(); live = false;
        try std.testing.expectEqual(@as(?u32, case.width), try Registry.resolveHeightOnlyWidth(&registry, a, TestSource.file, .thumbnail, case.bound));
        try std.testing.expectEqual(@as(?u32, case.width), try Registry.resolveHeightOnlyWidth(&stream_registry, a, TestSource.file, .thumbnail, case.bound));
        try std.testing.expectEqualDeep(registry.records, stream_registry.records);
        // Linker clamps thumbnail width before ImageHandler fits any height.
        // The retained 丄 case requests250 from an authenticated180px PNG.
        for ([_]*const Registry{ &registry, &stream_registry }) |source| {
            const allowed_limit = try Registry.resolveWidthLimit(source, a, TestSource.file, .thumbnail);
            if (equal(case.mime, "image/jpeg")) {
                // EXIF rotation can make mustRender true; no unproved logical clamp.
                try std.testing.expectEqual(@as(?u32, null), allowed_limit);
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .thumbnail, case.width + 1, null));
                continue;
            }
            const limit = allowed_limit orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(case.width, limit);
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, TestSource.file, .framed));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, "Missing.png", .thumbnail));
            for ([_]u32{ 1, 100, 250, 1000 }) |requested| {
                const bounded = @min(requested, limit);
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, bounded, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, bounded, case.bound));
            }
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .thumbnail, case.width + 1, null));
        }
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, case.width, case.bound));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, case.width + 1, case.bound));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, case.width, 0));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&registry, a, TestSource.file, .thumbnail, 0));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&registry, a, TestSource.file, .framed, case.bound));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&registry, a, "Missing.png", .thumbnail, case.bound));
    }
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const svg = try FileTestSource.make(arena.allocator(), &ns, false);
    var svg_registry = try Registry.init(a, svg.projection, svg.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer svg_registry.deinit();
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&svg_registry, a, TestSource.file, .thumbnail, 200));
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&svg_registry, a, TestSource.file, .thumbnail));
    const old_projection = try TestSource.projection(arena.allocator(), &ns, TestSource.raw, TestSource.site);
    var old_registry = try Registry.init(a, old_projection, TestSource.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer old_registry.deinit();
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&old_registry, a, TestSource.file, .thumbnail, 200));
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&old_registry, a, TestSource.file, .thumbnail));
}

const ObservedSvgBatchTestSource = struct {
    const Mode = enum { valid, bitmap, stale_second, missing_axes, wrong_width, unknown_request, duplicate_request, duplicate_canonical, over_limit };
    fn make(a: A, ns: *const namespaces.Registry, count: usize, mode: Mode) !ObservedSvgTestSource.Fixture {
        std.debug.assert(count >= 2 and count <= 50);
        const input = try ObservedSvgTestSource.make(a, ns, 0);
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, input.projection, .{ .allocate = .alloc_always });
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{ .allocate = .alloc_always });
        const facts = try a.alloc(FileFact, count);
        const requests = try a.alloc([]const u8, count);
        const canonical = try a.alloc([]const u8, count);
        for (0..count) |i| {
            requests[i] = try std.fmt.allocPrint(a, "Sary:Alias-{d:0>3}.svg", .{i});
            canonical[i] = try std.fmt.allocPrint(a, "Sary:Target-{d:0>3}.svg", .{i});
            facts[i] = doc.records[0];
            facts[i].requested_file = requests[i];
            facts[i].canonical_file = canonical[i];
            // Different original aspect ratios require separate returned heights
            // under the same 250px request, including after alias resolution.
            if (i != 0) { facts[i].original_width = 48; facts[i].original_height = 48; }
            if (i == 1 and mode == .bitmap) { facts[i].mime = "image/jpeg"; facts[i].mediatype = "BITMAP"; }
        }
        if (mode == .duplicate_canonical) {
            facts[1] = facts[0]; facts[1].requested_file = requests[1]; canonical[1] = canonical[0];
        }
        var batches: [2]RawFileBatch = undefined;
        for (0..2) |batch_index| {
            var response = try std.json.parseFromSliceLeaky(Value, a, original.batches[batch_index].response, .{ .allocate = .alloc_always });
            const query = response.object.getPtr("query").?;
            const template = try std.json.Stringify.valueAlloc(a, query.object.getPtr("pages").?.array.items[0], .{});
            var pages: Value = .{ .array = std.json.Array.init(a) };
            var redirects: Value = .{ .array = std.json.Array.init(a) };
            for (facts, 0..) |fact, i| {
                const mapping = try std.json.Stringify.valueAlloc(a, .{ .from = requests[i], .to = canonical[i] }, .{});
                try redirects.array.append(try std.json.parseFromSliceLeaky(Value, a, mapping, .{}));
                if (mode == .duplicate_canonical and i == 1) continue;
                var page = try std.json.parseFromSliceLeaky(Value, a, template, .{ .allocate = .alloc_always });
                try page.object.put(a, "title", .{ .string = canonical[i] });
                const info = &page.object.getPtr("imageinfo").?.array.items[0];
                try info.object.put(a, "canonicaltitle", .{ .string = canonical[i] });
                try info.object.put(a, "width", .{ .integer = fact.original_width });
                try info.object.put(a, "height", .{ .integer = fact.original_height });
                try info.object.put(a, "mime", .{ .string = fact.mime });
                try info.object.put(a, "mediatype", .{ .string = fact.mediatype });
                if (batch_index == 1) {
                    const height: u32 = if (i == 0) 228 else 250;
                    try info.object.put(a, "thumbheight", .{ .integer = height });
                    try info.object.getPtr("thumbattribs").?.object.put(a, "height", .{ .integer = height });
                    if (i == 1) switch (mode) {
                        .stale_second => try info.object.put(a, "sha1", .{ .string = "0000000000000000000000000000000000000000" }),
                        .missing_axes => { _ = info.object.swapRemove("thumbwidth"); },
                        .wrong_width => try info.object.put(a, "thumbwidth", .{ .integer = 251 }),
                        else => {},
                    };
                }
                try pages.array.append(page);
            }
            try query.object.put(a, "pages", pages);
            try query.object.put(a, "redirects", redirects);
            const batch_requests = try a.alloc([]const u8, if (batch_index == 1 and mode == .over_limit) 51 else count);
            for (batch_requests, 0..) |*request, i| request.* = requests[i % count];
            if (batch_index == 1) switch (mode) {
                .unknown_request => batch_requests[1] = "Sary:Unknown.svg",
                .duplicate_request => batch_requests[1] = batch_requests[0],
                else => {},
            };
            batches[batch_index] = .{ .requests = batch_requests, .response = try std.json.Stringify.valueAlloc(a, response, .{}),
                .observed_svg_width_px = if (batch_index == 1) 250 else null };
        }
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &batches }, .{});
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        doc.raw_sha256 = &std.fmt.bytesToHex(hash, .lower);
        doc.records = facts;
        return .{ .projection = try std.json.Stringify.valueAlloc(a, doc, .{}), .raw = raw, .site = input.site };
    }
};

test "same width observed SVG batches retain per file alias identity and exact geometry authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for ([_]usize{ 2, 50 }) |count| {
        var source = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) source.deinit();
        const input = try ObservedSvgBatchTestSource.make(source.allocator(), &ns, count, .valid);
        const streamed = try StreamTestSource.convert(source.allocator(), input);
        var legacy = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
        var registry = try StreamTestSource.init(a, streamed, &ns, 37); defer registry.deinit();
        source.deinit(); live = false;
        try std.testing.expectEqual(count * 2, registry.records.len);
        try std.testing.expectEqualDeep(legacy.records, registry.records);
        for (0..count) |i| {
            var name_buffer: [64]u8 = undefined;
            for ([_][]const u8{ "Alias", "Target" }) |prefix| {
                const name = try std.fmt.bufPrint(&name_buffer, "Sary:{s}-{d:0>3}.svg", .{ prefix, i });
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, 250, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, 249, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, 251, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, name, .thumbnail, 250, 250));
                try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&registry, a, name, .thumbnail, 250));
            }
        }
        for (registry.records) |record| {
            const first = std.mem.indexOf(u8, record.canonical_file, "000") != null;
            try std.testing.expectEqual(@as(u32, if (first) 103 else 48), record.original_width);
            try std.testing.expectEqual(@as(u32, if (first) 94 else 48), record.original_height);
            try std.testing.expectEqual(@as(u32, 250), record.width_px);
            try std.testing.expectEqual(@as(?u32, null), record.height_px);
            try std.testing.expectEqualStrings("file-svg-observed-thumbnail-width", record.proof_kind);
        }
    }
}

test "same width observed SVG batches reject mixed stale incomplete duplicate and excessive requests" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for ([_]ObservedSvgBatchTestSource.Mode{ .bitmap, .stale_second, .missing_axes, .wrong_width, .unknown_request, .duplicate_request, .duplicate_canonical, .over_limit }) |mode| {
        var source = std.heap.ArenaAllocator.init(a); defer source.deinit();
        const input = try ObservedSvgBatchTestSource.make(source.allocator(), &ns, 2, mode);
        try std.testing.expectError(invalid, Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256));
        const streamed = try StreamTestSource.convert(source.allocator(), input);
        try std.testing.expectError(invalid, StreamTestSource.init(a, streamed, &ns, 37));
    }
}

test "same width observed SVG batches preserve allocation failure ownership" {
    const Check = struct {
        fn replay(a: A, input: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.initFreshScratch(a, input, ns, 37); defer registry.deinit();
            try std.testing.expectEqual(@as(usize, 4), registry.records.len);
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit();
    const input = try ObservedSvgBatchTestSource.make(source.allocator(), &ns, 2, .valid);
    const streamed = try StreamTestSource.convert(source.allocator(), input);
    try Check.replay(a, streamed, &ns);
    // Optional capacity preheating is not a required allocation. Sweep the
    // same reader with fresh scratch and deterministic allocation fallback.
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.replay, .{ streamed, &ns });
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

const GifGeometryTestSource = struct {
    // Keep the synthetic source filename's SVG suffix: eligibility comes from
    // authenticated MIME/handler facts, never the spelling of the filename.
    const Options = struct {
        v4: bool = true, width: u32 = 100, height: u32 = 100,
        mime: []const u8 = "image/gif", mediatype: []const u8 = "BITMAP",
        metadata: []const u8 = "[]", state: FileState = .eligible, core: []const u8 = current_core,
    };
    fn make(a: A, ns: *const namespaces.Registry, options: Options) !ObservedSvgTestSource.Fixture {
        const initial = try FileTestSource.make(a, ns, false);
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{ .allocate = .alloc_always });
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{ .allocate = .alloc_always });
        var response = try std.json.parseFromSliceLeaky(Value, a, original.batches[0].response, .{ .allocate = .alloc_always });
        var site = try std.json.parseFromSliceLeaky(Value, a, TestSource.site, .{ .allocate = .alloc_always });
        try response.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = options.core });
        try site.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = options.core });
        const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        try image.object.put(a, "width", .{ .integer = options.width });
        try image.object.put(a, "height", .{ .integer = options.height });
        try image.object.put(a, "mime", .{ .string = options.mime });
        try image.object.put(a, "mediatype", .{ .string = options.mediatype });
        try image.object.put(a, "metadata", try std.json.parseFromSliceLeaky(Value, a, options.metadata, .{ .allocate = .alloc_always }));
        var fact = doc.records[0]; fact.mime = options.mime; fact.mediatype = options.mediatype;
        fact.original_width = options.width; fact.original_height = options.height; fact.state = options.state;
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = original.schema,
            .batches = &.{.{ .requests = original.batches[0].requests, .response = try std.json.Stringify.valueAlloc(a, response, .{}) }} }, .{});
        var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        doc.raw_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        doc.core_revision = options.core; doc.records = &.{fact};
        const site_bytes = try std.json.Stringify.valueAlloc(a, site, .{});
        doc.source_profile = try TestSource.profileValue(a, site_bytes);
        if (options.v4) {
            try doc.source_profile.object.put(a, "kind", .{ .string = "wikimedia-imagehandler-v4" });
            try doc.source_profile.object.put(a, "gif_handler_sha256", .{ .string = "f9ba4542bcbfbcdaee7db0c99a463b3f97e9e1e82b0e11adcae927c6638dbf52" });
            try doc.source_profile.object.put(a, "main_config_schema_sha256", .{ .string = "cf37b0e27b01de513fa9ac81bb4424f48c9892107543a0697622c677c7a1de52" });
            const family = try std.json.Stringify.valueAlloc(a, .{ .handler_class = gif_handler.handler_class, .mediatype = gif_handler.mediatype }, .{});
            try doc.source_profile.object.getPtr("handler_families").?.object.put(a, "image/gif", try std.json.parseFromSliceLeaky(Value, a, family, .{}));
        }
        return .{ .projection = try std.json.Stringify.valueAlloc(a, doc, .{}), .raw = raw, .site = site_bytes };
    }
};

test "GIF source profile grants only original logical geometry independently of animation selection" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const Case = struct { width: u32, height: u32, metadata: []const u8 };
    for ([_]Case{
        .{ .width = 584, .height = 500, .metadata = "[{\"name\":\"frameCount\",\"value\":1}]" },
        .{ .width = 300, .height = 300, .metadata = "[{\"name\":\"frameCount\",\"value\":49},{\"name\":\"looped\",\"value\":true}]" },
        .{ .width = 100, .height = 100, .metadata = "[]" },
        .{ .width = 4, .height = 3, .metadata = "[{\"name\":\"frameCount\",\"value\":100000001}]" },
        .{ .width = 3, .height = 4, .metadata = "[{\"name\":\"_error\",\"value\":\"unavailable animation metadata\"}]" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
        const input = try GifGeometryTestSource.make(arena.allocator(), &ns, .{ .width = case.width, .height = case.height, .metadata = case.metadata });
        var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
        var streamed = try StreamTestSource.init(a, try StreamTestSource.convert(arena.allocator(), input), &ns, 11); defer streamed.deinit();
        arena.deinit(); live = false;
        try std.testing.expectEqualDeep(registry.records, streamed.records);
        for ([_]*Registry{ &registry, &streamed }) |source| {
            try std.testing.expectEqual(@as(?u32, case.width), try Registry.resolveWidthLimit(source, a, TestSource.file, .thumbnail));
            try std.testing.expectEqual(@as(?u32, case.width), try Registry.resolveHeightOnlyWidth(source, a, TestSource.file, .thumbnail, 180));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, @min(250, case.width), null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, case.width, 180));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .thumbnail, case.width + 1, null));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, TestSource.file, .framed));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, "Missing.gif", .thumbnail));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(source, a, TestSource.file, .thumbnail, 0));
        }
    }
}

test "GIF geometry preserves old unsupported facts and rejects MIME profile identity and axes substitutions" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const old = try GifGeometryTestSource.make(temp, &ns, .{ .v4 = false, .state = .unsupported });
    var old_registry = try Registry.init(a, old.projection, old.raw, old.site, &ns, accepted_core, generator_sha256); defer old_registry.deinit();
    try std.testing.expectEqual(@as(usize, 0), old_registry.records.len);
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&old_registry, a, TestSource.file, .thumbnail));
    for ([_]GifGeometryTestSource.Options{
        .{ .v4 = false }, .{ .width = 0 }, .{ .height = 0 }, .{ .mime = "image/unknown" }, .{ .mediatype = "DRAWING" }, .{ .core = accepted_core }, .{ .core = compatible_core },
    }) |options| {
        const input = try GifGeometryTestSource.make(temp, &ns, options);
        try std.testing.expectError(invalid, Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256));
    }
    const good = try GifGeometryTestSource.make(temp, &ns, .{});
    for (0..7) |case| {
        var doc = try std.json.parseFromSliceLeaky(Value, temp, good.projection, .{ .allocate = .alloc_always });
        const p = doc.object.getPtr("source_profile").?;
        const fact = &doc.object.getPtr("records").?.array.items[0];
        switch (case) {
            0 => try p.object.put(temp, "gif_handler_sha256", .{ .string = "0000000000000000000000000000000000000000000000000000000000000000" }),
            1 => try p.object.getPtr("handler_families").?.object.getPtr("image/gif").?.object.put(temp, "handler_class", .{ .string = "MediaWiki\\Media\\BitmapHandler" }),
            2 => try doc.object.put(temp, "core_revision", .{ .string = accepted_core }),
            3 => try fact.object.put(temp, "original_width", .{ .integer = 101 }),
            4 => try fact.object.put(temp, "file_sha1", .{ .string = "0000000000000000000000000000000000000000" }),
            5 => try fact.object.put(temp, "file_timestamp", .{ .string = "2026-01-01T00:00:00Z" }),
            6 => try doc.object.put(temp, "generator_sha256", .{ .string = previous_stream_generator_sha256 }),
            else => unreachable,
        }
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(temp, doc, .{}), good.raw, good.site, &ns, accepted_core, generator_sha256));
    }
    const svg = try GifGeometryTestSource.make(temp, &ns, .{ .mime = "image/svg+xml", .mediatype = "DRAWING" });
    var svg_registry = try Registry.init(a, svg.projection, svg.raw, svg.site, &ns, accepted_core, generator_sha256); defer svg_registry.deinit();
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&svg_registry, a, TestSource.file, .thumbnail));
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&svg_registry, a, TestSource.file, .thumbnail, 180));
}

test "GIF geometry callbacks and streamed owned records propagate allocation failure" {
    const Check = struct {
        fn run(a: A, input: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.init(a, input, ns, 17); defer registry.deinit();
            try std.testing.expectEqual(@as(?u32, 100), try Registry.resolveWidthLimit(&registry, a, TestSource.file, .thumbnail));
            try std.testing.expectEqual(@as(?u32, 100), try Registry.resolveHeightOnlyWidth(&registry, a, TestSource.file, .thumbnail, 180));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 100, 180));
        }
    };
    var ns = try TestSource.namespace(std.testing.allocator); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const input = try StreamTestSource.convert(arena.allocator(), try GifGeometryTestSource.make(arena.allocator(), &ns, .{}));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{ input, &ns });
}

const SvgHeightTestSource = struct {
    const title = "Observed page";
    const options = "x250px|thumb|right|caption";
    fn make(a: A, ns: *const namespaces.Registry) !ObservedSvgTestSource.Fixture {
        return makeTitle(a, ns, title);
    }
    fn makeTitle(a: A, ns: *const namespaces.Registry, page_title: []const u8) !ObservedSvgTestSource.Fixture {
        const initial = try GifGeometryTestSource.make(a, ns, .{ .mime = "image/svg+xml", .mediatype = "DRAWING", .width = 323, .height = 415 });
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{ .allocate = .alloc_always });
        const raw_doc = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{ .allocate = .alloc_always });
        const file_href = try std.fmt.allocPrint(a, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = TestSource.file }, .formatEscaped)});
        const html = try std.fmt.allocPrint(a,
            "<div><figure typeof=\"mw:File/Thumb\" class=\"mw-halign-right\"><a class=\"mw-file-description\" href=\"/wiki/{s}\"><img src=\"//thumb.example/250px-source.png\" class=\"mw-file-element\" width=\"194\" height=\"250\" data-file-width=\"323\" data-file-height=\"415\"/></a><figcaption>caption</figcaption></figure></div>", .{file_href});
        const response = try std.json.Stringify.valueAlloc(a, .{ .parse = .{ .title = page_title, .pageid = @as(u32, 1), .text = html } }, .{});
        var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(response, &digest, .{});
        const receipt = try std.json.Stringify.valueAlloc(a, .{ .accepted = true, .status = @as(u32, 200), .request_count = @as(u32, 1),
            .response = "response01.raw.json", .response_bytes = response.len, .response_sha256 = &std.fmt.bytesToHex(digest, .lower) }, .{});
        const token = try std.fmt.allocPrint(a, "[[{s}|{s}]]", .{TestSource.file, options});
        const escaped_title = try std.fmt.allocPrint(a, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = page_title }, .formatEscaped)});
        const escaped_text = try std.fmt.allocPrint(a, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = token }, .formatEscaped)});
        const url = try std.fmt.allocPrint(a, "https:{s}/w/api.php?action=parse&contentmodel=wikitext&format=json&formatversion=2&maxlag=5&prop=text&title={s}&text={s}", .{try officialServer(a, ns.wiki), escaped_title, escaped_text});
        const request = try std.json.Stringify.valueAlloc(a, .{ .controlled_single_token = true, .full_historical_page_render = false, .request_count = @as(u32, 1), .url = url,
            .query = .{ .action = "parse", .contentmodel = "wikitext", .format = "json", .formatversion = "2", .maxlag = "5", .prop = "text", .title = page_title, .text = token } }, .{});
        const observations = try a.alloc(RawSvgHeightObservation, 1);
        observations[0] = .{ .request = request, .receipt = receipt, .response = response };
        const batches = try a.alloc(RawFileBatch, 2); batches[0] = raw_doc.batches[0];
        batches[1] = .{ .requests = batches[0].requests, .response = batches[0].response, .observed_svg_occurrences = observations };
        var fact = doc.records[0];
        const declared = try a.alloc(SvgHeightObservation, 1);
        declared[0] = .{ .wiki = ns.wiki, .title = page_title, .options = options, .height_px = 250, .observed_width_px = 194, .observed_height_px = 250, .batch = 1, .parse_core_binding_proven = false };
        fact.observed_svg_heights = declared; doc.records = try a.dupe(FileFact, &.{fact});
        return repack(a, doc, batches, initial.site);
    }
    fn repack(a: A, original: FilesDocument, batches: []const RawFileBatch, site: []const u8) !ObservedSvgTestSource.Fixture {
        var doc = original;
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = batches }, .{});
        var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        doc.raw_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        return .{ .projection = try std.json.Stringify.valueAlloc(a, doc, .{}), .raw = raw, .site = site };
    }
};

test "observed SVG height is an exact page context grant independent of raster URL bucket" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
    const input = try SvgHeightTestSource.make(arena.allocator(), &ns);
    var legacy = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    var streamed = try StreamTestSource.init(a, try StreamTestSource.convert(arena.allocator(), input), &ns, 13); defer streamed.deinit();
    const temp = arena.allocator();
    const second = try SvgHeightTestSource.makeTitle(temp, &ns, "Second page");
    var pair_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, input.projection, .{ .allocate = .alloc_always });
    const second_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, second.projection, .{ .allocate = .alloc_always });
    const first_raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, input.raw, .{ .allocate = .alloc_always });
    const second_raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, second.raw, .{ .allocate = .alloc_always });
    var second_height = second_doc.records[0].observed_svg_heights.?[0]; second_height.batch = 2;
    var pair_fact = pair_doc.records[0];
    pair_fact.observed_svg_heights = &.{ pair_fact.observed_svg_heights.?[0], second_height };
    pair_doc.records = &.{pair_fact};
    const pair_input = try SvgHeightTestSource.repack(temp, pair_doc, &.{ first_raw.batches[0], first_raw.batches[1], second_raw.batches[1] }, input.site);
    var pair = try StreamTestSource.init(a, try StreamTestSource.convert(temp, pair_input), &ns, 19); defer pair.deinit();
    arena.deinit(); live = false;
    for ([_][]const u8{ SvgHeightTestSource.title, "Second page" }) |page_title|
        try std.testing.expectEqual(@as(?u32, 323), try Registry.resolveHeightOccurrence(&pair, a, ns.wiki, page_title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
    try std.testing.expectEqualDeep(legacy.records, streamed.records);
    for ([_]*Registry{ &legacy, &streamed }) |registry| {
        try std.testing.expectEqual(@as(?u32, 323), try Registry.resolveHeightOccurrence(registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .thumbnail, 323, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(registry, a, TestSource.file, .thumbnail, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, a, "otherwiktionary", SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, a, ns.wiki, "Other page", TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, a, ns.wiki, SvgHeightTestSource.title, "Other.svg", .thumbnail, SvgHeightTestSource.options, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .framed, SvgHeightTestSource.options, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, "x250px|thumb|right|other caption", 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 249));
    }
    try std.testing.expectEqual(@as(?u32, 224), svgHeightFit(495, 552, 250));
    try std.testing.expectEqual(@as(?u32, 194), svgHeightFit(323, 415, 250));
    try std.testing.expectEqual(@as(?u32, 156), svgHeightFit(285, 366, 200));
    try std.testing.expectEqual(@as(?u32, 168), svgHeightFit(420, 500, 200));
    try std.testing.expectEqual(@as(?u32, 250), svgHeightFit(100, 100, 250));
}

test "observed SVG height rejects unproved identity context receipts and HTML geometry" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const input = try SvgHeightTestSource.make(temp, &ns);
    const gif = try GifGeometryTestSource.make(temp, &ns, .{});
    var gif_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, gif.projection, .{ .allocate = .alloc_always });
    gif_doc.generator_sha256 = "7bce7ec0bd0acdf6a9d726ed50c1e85a64bc089731d0347d048f1787003d4c0b";
    var retained_gif = try Registry.init(a, try std.json.Stringify.valueAlloc(temp, gif_doc, .{}), gif.raw, gif.site, &ns, accepted_core, generator_sha256); defer retained_gif.deinit();
    try std.testing.expectEqual(@as(?u32, 100), try Registry.resolveWidthLimit(&retained_gif, a, TestSource.file, .thumbnail));
    for (0..17) |case| {
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, input.projection, .{ .allocate = .alloc_always });
        var fact = doc.records[0];
        var height = fact.observed_svg_heights.?[0];
        switch (case) {
            0 => height.wiki = "otherwiktionary", 1 => height.title = "Other page",
            2 => height.options = "x250px|thumb|caption", 3 => height.height_px = 249,
            4 => height.observed_width_px = 195, 5 => height.observed_height_px = 249,
            6 => height.batch = 0, 7 => height.parse_core_binding_proven = true,
            8 => fact.file_sha1 = "0000000000000000000000000000000000000000",
            9 => fact.file_timestamp = "2026-01-01T00:00:00Z",
            10 => fact.original_width = 324, 11 => fact.original_height = 416,
            12 => fact.mime = "image/png", 13 => fact.requested_file = "Sary:Other.svg",
            14 => doc.generator_sha256 = "7bce7ec0bd0acdf6a9d726ed50c1e85a64bc089731d0347d048f1787003d4c0b",
            15 => doc.source_profile = try TestSource.profileValue(temp, input.site),
            16 => height.batch = 2,
            else => unreachable,
        }
        fact.observed_svg_heights = &.{height}; doc.records = &.{fact};
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(temp, doc, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256));
    }
    for (0..17) |case| {
        const doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, input.projection, .{ .allocate = .alloc_always });
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, temp, input.raw, .{ .allocate = .alloc_always });
        const batches = try temp.dupe(RawFileBatch, original.batches);
        var raw = batches[1].observed_svg_occurrences.?[0];
        var request = try std.json.parseFromSliceLeaky(Value, temp, raw.request, .{ .allocate = .alloc_always });
        var receipt = try std.json.parseFromSliceLeaky(Value, temp, raw.receipt, .{ .allocate = .alloc_always });
        var response = try std.json.parseFromSliceLeaky(Value, temp, raw.response, .{ .allocate = .alloc_always });
        const parsed = response.object.getPtr("parse").?;
        const html = parsed.object.getPtr("text").?;
        switch (case) {
            0 => try receipt.object.put(temp, "status", .{ .integer = 500 }),
            1 => try receipt.object.put(temp, "response_bytes", .{ .integer = 1 }),
            2 => try request.object.getPtr("query").?.object.put(temp, "title", .{ .string = "Other page" }),
            3 => try request.object.put(temp, "url", .{ .string = "https://example.test/w/api.php?action=parse" }),
            4 => try parsed.object.put(temp, "title", .{ .string = "Other page" }),
            5 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "width=\"194\"", "width=\"195\"") },
            6 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "height=\"250\"", "height=\"249\"") },
            7 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "data-file-width=\"323\"", "data-file-width=\"324\"") },
            8 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "<img ", "<img style=\"width:100px\" ") },
            9 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "</a>", "<img src=\"other\"/></a>") },
            10 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "/wiki/", "/wrong/") },
            11 => batches[1].observed_svg_width_px = 250,
            12 => batches[1].observed_svg_occurrences = &.{ raw, raw },
            13 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "width=\"194\"", "width=\"&#49;94\"") },
            14 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "class=\"mw-file-element\"", "class=\"mw-file-eleme&#110;t\"") },
            15 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "</a>", "</a bogus>") },
            16 => html.* = .{ .string = try std.mem.replaceOwned(u8, temp, html.string, "<div>", "<div></div>") },
            else => unreachable,
        }
        if ((case >= 4 and case <= 10) or case >= 13) {
            raw.response = try std.json.Stringify.valueAlloc(temp, response, .{});
            var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw.response, &digest, .{});
            try receipt.object.put(temp, "response_bytes", .{ .integer = @intCast(raw.response.len) });
            try receipt.object.put(temp, "response_sha256", .{ .string = try temp.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) });
        }
        raw.request = try std.json.Stringify.valueAlloc(temp, request, .{});
        raw.receipt = try std.json.Stringify.valueAlloc(temp, receipt, .{});
        if (case != 12) batches[1].observed_svg_occurrences = &.{raw};
        const changed = try SvgHeightTestSource.repack(temp, doc, batches, input.site);
        try std.testing.expectError(invalid, Registry.init(a, changed.projection, changed.raw, changed.site, &ns, accepted_core, generator_sha256));
    }
}

test "observed SVG height streamed ownership and contextual lookup propagate allocation failure" {
    const Check = struct {
        fn run(a: A, input: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.init(a, input, ns, 17); defer registry.deinit();
            try std.testing.expectEqual(@as(?u32, 323), try Registry.resolveHeightOccurrence(&registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        }
    };
    var ns = try TestSource.namespace(std.testing.allocator); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const input = try StreamTestSource.convert(arena.allocator(), try SvgHeightTestSource.make(arena.allocator(), &ns));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{ input, &ns });
}


const TiffCompanionTestSource = struct {
    const file = "Sary:Companion.tif";
    fn producerStream(a: A, input: ObservedSvgTestSource.Fixture, producer: []const u8) !ObservedSvgTestSource.Fixture {
        const streamed = try StreamTestSource.convert(a, input);
        const header_end = std.mem.indexOfScalar(u8, streamed.projection, '\n').?;
        var header = try std.json.parseFromSliceLeaky(StreamHeader, a, streamed.projection[0..header_end], .{});
        header.generator_sha256 = producer;
        return .{ .projection = try std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, header, .{}), streamed.projection[header_end..] }),
            .raw = streamed.raw, .site = streamed.site };
    }
    fn make(a: A, ns: *const namespaces.Registry, companion: bool) !FileTestSource.Fixture {
        const baseline = try FileTestSource.make(a, ns, false);
        const batches = try std.json.parseFromSliceLeaky(RawFileBatches, a, baseline.raw, .{ .allocate = .alloc_always });
        var full = try std.json.parseFromSliceLeaky(Value, a, batches.batches[0].response, .{ .allocate = .alloc_always });
        const query = full.object.getPtr("query").?;
        _ = query.object.swapRemove("normalized");
        _ = query.object.swapRemove("redirects");
        const page = &query.object.getPtr("pages").?.array.items[0];
        try page.object.put(a, "title", .{ .string = file });
        var full_info = try TiffTestSource.image(a);
        try full_info.object.put(a, "canonicaltitle", .{ .string = file });
        page.object.getPtr("imageinfo").?.array.items[0] = full_info;
        const full_bytes = try std.json.Stringify.valueAlloc(a, full, .{});
        var lean = try std.json.parseFromSliceLeaky(Value, a, full_bytes, .{ .allocate = .alloc_always });
        _ = lean.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0].object.swapRemove("metadata");
        const lean_bytes = try std.json.Stringify.valueAlloc(a, lean, .{});
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{
            .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &.{.{ .requests = &.{file},
                .response = if (companion) lean_bytes else full_bytes,
                .tiff_metadata_response = if (companion) full_bytes else null }},
        }, .{});
        var doc = try std.json.parseFromSliceLeaky(Value, a, baseline.projection, .{ .allocate = .alloc_always });
        const fact = &doc.object.getPtr("records").?.array.items[0];
        for ([_][2][]const u8{ .{ "requested_file", "canonicaltitle" }, .{ "canonical_file", "canonicaltitle" },
            .{ "file_sha1", "sha1" }, .{ "file_timestamp", "timestamp" }, .{ "mime", "mime" }, .{ "mediatype", "mediatype" },
            .{ "original_width", "width" }, .{ "original_height", "height" } }) |pair|
            try fact.object.put(a, pair[0], try field(full_info, pair[1]));
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        try doc.object.put(a, "raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        return .{ .raw = raw, .projection = try std.json.Stringify.valueAlloc(a, doc, .{}) };
    }
    fn registry(a: A, input: FileTestSource.Fixture, ns: *const namespaces.Registry) !Registry {
        return Registry.init(a, input.projection, input.raw, TestSource.site, ns, accepted_core, generator_sha256);
    }
};

test "TIFF companion retains full query authority across owned legacy and streamed replay" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var inputs = std.heap.ArenaAllocator.init(a);
    var inputs_live = true; defer if (inputs_live) inputs.deinit();
    const full = try TiffCompanionTestSource.make(inputs.allocator(), &ns, false);
    const lean = try TiffCompanionTestSource.make(inputs.allocator(), &ns, true);
    const batches = try std.json.parseFromSliceLeaky(RawFileBatches, inputs.allocator(), lean.raw, .{});
    const companion = try std.json.parseFromSliceLeaky(Value, inputs.allocator(), batches.batches[0].tiff_metadata_response.?, .{});
    const shared_page = companion.object.get("query").?.object.get("pages").?.array.items[0];
    // Missing local description is not a missing shared file.
    try std.testing.expectEqualStrings("shared", try string(shared_page, "imagerepository"));
    const local_missing = try field(shared_page, "missing");
    try std.testing.expect(local_missing == .bool and local_missing.bool);
    var expected = try TiffCompanionTestSource.registry(a, full, &ns); defer expected.deinit();
    var actual = try TiffCompanionTestSource.registry(a, lean, &ns); defer actual.deinit();
    const temp = inputs.allocator();
    const height = try SvgHeightTestSource.make(temp, &ns);
    for ([_][]const u8{ occurrence_generator_sha256, lean_svg_generator_sha256 }) |prior_generator| {
        var prior_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, full.projection, .{});
        prior_doc.generator_sha256 = prior_generator;
        const prior_full = FileTestSource.Fixture{ .projection = try std.json.Stringify.valueAlloc(temp, prior_doc, .{}), .raw = full.raw };
        var prior = try TiffCompanionTestSource.registry(a, prior_full, &ns); defer prior.deinit();
        try std.testing.expectEqualDeep(expected.records, prior.records);
        var prior_stream = try StreamTestSource.init(a, try TiffCompanionTestSource.producerStream(temp, .{ .projection = prior_full.projection, .raw = full.raw, .site = TestSource.site }, prior_generator), &ns, 17); defer prior_stream.deinit();
        try std.testing.expectEqualDeep(expected.records, prior_stream.records);
        var companion_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, lean.projection, .{});
        companion_doc.generator_sha256 = prior_generator;
        const prior_companion = FileTestSource.Fixture{ .projection = try std.json.Stringify.valueAlloc(temp, companion_doc, .{}), .raw = lean.raw };
        try std.testing.expectError(invalid, TiffCompanionTestSource.registry(a, prior_companion, &ns));
        try std.testing.expectError(invalid, StreamTestSource.init(a, try TiffCompanionTestSource.producerStream(temp, .{ .projection = prior_companion.projection, .raw = lean.raw, .site = TestSource.site }, prior_generator), &ns, 17));
        var height_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, height.projection, .{});
        height_doc.generator_sha256 = prior_generator;
        const prior_height = ObservedSvgTestSource.Fixture{ .projection = try std.json.Stringify.valueAlloc(temp, height_doc, .{}), .raw = height.raw, .site = height.site };
        var height_stream = try StreamTestSource.init(a, try TiffCompanionTestSource.producerStream(temp, prior_height, prior_generator), &ns, 17); defer height_stream.deinit();
        try std.testing.expectEqual(@as(?u32, 323), try Registry.resolveHeightOccurrence(&height_stream, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
    }
    const streamed = try StreamTestSource.convert(inputs.allocator(), .{ .projection = lean.projection, .raw = lean.raw, .site = TestSource.site });
    var projection = StreamTestSource.Slice{ .bytes = streamed.projection, .chunk = 71 };
    var raw = StreamTestSource.Slice{ .bytes = streamed.raw, .chunk = 53 };
    var projection_input = projection.input(); var raw_input = raw.input();
    var stream = try Registry.initStream(a, &projection_input, &raw_input, TestSource.site, &ns, accepted_core); defer stream.deinit();
    inputs.deinit(); inputs_live = false;
    try std.testing.expectEqualDeep(expected.records, actual.records);
    try std.testing.expectEqualDeep(expected.records, stream.records);
    for ([_]*Registry{ &actual, &stream }) |result| {
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(result, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(result, a, TiffCompanionTestSource.file, .thumbnail, 2421, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(result, a, TiffCompanionTestSource.file, .thumbnail, 250, 300));
    }
}

test "TIFF companion field presence rejects old producers null empty and nonstring values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const absent = try std.json.parseFromSliceLeaky(Value, a, "{}", .{});
    try validateTiffCompanionField(absent, false);
    for ([_][]const u8{ "null", "\"\"", "123", "false", "{}" }) |token| {
        const bytes = try std.fmt.allocPrint(a, "{{\"tiff_metadata_response\":{s}}}", .{token});
        const value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
        try std.testing.expectError(invalid, validateTiffCompanionField(value, true));
        try std.testing.expectError(invalid, validateTiffCompanionField(value, false));
    }
    const present = try std.json.parseFromSliceLeaky(Value, a, "{\"tiff_metadata_response\":\"{}\"}", .{});
    try validateTiffCompanionField(present, true);
    try std.testing.expectError(invalid, validateTiffCompanionField(present, false));
}

test "TIFF companion rehashed identity page count and authority contradictions remain refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const input = try TiffCompanionTestSource.make(a, &ns, true);
    for (0..18) |mode| {
        var batches = try std.json.parseFromSliceLeaky(Value, a, input.raw, .{ .allocate = .alloc_always });
        const batch = &batches.object.getPtr("batches").?.array.items[0];
        var full = try std.json.parseFromSliceLeaky(Value, a, try string(batch.*, "tiff_metadata_response"), .{ .allocate = .alloc_always });
        const query = full.object.getPtr("query").?;
        const page = &query.object.getPtr("pages").?.array.items[0];
        const info = &page.object.getPtr("imageinfo").?.array.items[0];
        switch (mode) {
            0 => try info.object.put(a, "sha1", .{ .string = "0000000000000000000000000000000000000000" }),
            1 => try info.object.put(a, "width", .{ .integer = 2419 }),
            2 => try info.object.put(a, "height", .{ .integer = 2999 }),
            3 => try info.object.put(a, "size", .{ .integer = 1 }),
            4 => try info.object.put(a, "pagecount", .{ .integer = 2 }),
            5 => { _ = info.object.swapRemove("pagecount"); },
            6 => { _ = info.object.swapRemove("metadata"); },
            7 => try info.object.put(a, "canonicaltitle", .{ .string = "Sary:Other.tif" }),
            8 => try info.object.put(a, "mime", .{ .string = "image/png" }),
            9 => try info.object.put(a, "mediatype", .{ .string = "DRAWING" }),
            10 => try page.object.put(a, "title", .{ .string = "Sary:Unrequested.tif" }),
            11 => try query.object.getPtr("pages").?.array.append(page.*),
            12 => try batch.object.put(a, "observed_svg_width_px", .{ .integer = 250 }),
            13 => {}, // The authenticated projection producer is changed below.
            14 => {
                var lean = try std.json.parseFromSliceLeaky(Value, a, try string(batch.*, "response"), .{ .allocate = .alloc_always });
                const lean_info = &lean.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
                try lean_info.object.put(a, "metadata", try field(info.*, "metadata"));
                try batch.object.put(a, "response", .{ .string = try std.json.Stringify.valueAlloc(a, lean, .{}) });
            },
            15 => try query.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = "0000000000000000000000000000000000000000" }),
            16 => try page.object.put(a, "imagerepository", .{ .string = "" }),
            17 => { _ = page.object.swapRemove("imageinfo"); },
            else => unreachable,
        }
        try batch.object.put(a, "tiff_metadata_response", .{ .string = try std.json.Stringify.valueAlloc(a, full, .{}) });
        const raw = try std.json.Stringify.valueAlloc(a, batches, .{});
        var doc = try std.json.parseFromSliceLeaky(Value, a, input.projection, .{ .allocate = .alloc_always });
        if (mode == 13) try doc.object.put(a, "generator_sha256", .{ .string = occurrence_generator_sha256 });
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        try doc.object.put(a, "raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        try std.testing.expectError(invalid, TiffCompanionTestSource.registry(a, .{ .raw = raw, .projection = try std.json.Stringify.valueAlloc(a, doc, .{}) }, &ns));
    }
}

test "TIFF companion scratch and owned facts preserve allocation failure cleanup" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const input = try TiffCompanionTestSource.make(arena.allocator(), &ns, true);
    const Check = struct {
        fn run(allocator: A, fixture: FileTestSource.Fixture, namespaces_value: *const namespaces.Registry) !void {
            var result = try TiffCompanionTestSource.registry(allocator, fixture, namespaces_value);
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, 1), result.records.len);
            try std.testing.expectEqualStrings(TiffCompanionTestSource.file, result.records[0].canonical_file);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Check.run, .{ input, &ns });
}

test "validated raster SVG mode supports logical width parameters without granting base or legacy authority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var ns = try TestSource.namespace(a); defer ns.deinit();
    // Controlled normal-format replay, not a new API observation. Existing
    // constructor checks still establish identity, axes and raster URL mode.
    const observed = try ObservedSvgBatchTestSource.make(a, &ns, 2, .valid);
    var registry = try Registry.init(a, observed.projection, observed.raw, observed.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
    for (0..2) |i| {
        var name_buffer: [64]u8 = undefined;
        for ([_][]const u8{ "Alias", "Target" }) |prefix| {
            const name = try std.fmt.bufPrint(&name_buffer, "Sary:{s}-{d:0>3}.svg", .{prefix, i});
            for ([_]u32{ 104, 249, 250, 251, 400, 8192 }) |width|
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, width, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, name, .thumbnail, 400, 250));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, name, .framed, 400, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, name, .thumbnail, 0, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, name, .thumbnail, null, null));
        }
    }
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Sary:Unknown.svg", .thumbnail, 400, null));
    const base = try FileTestSource.make(a, &ns, false);
    var unobserved = try Registry.init(a, base.projection, base.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer unobserved.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&unobserved, a, TestSource.file, .thumbnail, 512, null));
    // Independent full source/config replay now proves this ordinary width,
    // without borrowing the separate observed record or any legacy point.
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&unobserved, a, TestSource.file, .thumbnail, 513, null));
    var legacy = try Registry.init(a, @embedFile("testdata/figure-sizing/figure-sizing.json"), TestSource.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    try std.testing.expect(!legacy.file_authority);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&legacy, a, TestSource.file, .thumbnail, 401, null));
}

test "parameterized raster SVG logical width keeps measured point and representation format provenance limits" {
    // Scalar boundary controls use a hypothetical validated-mode record. They
    // are not a source-file/handler attestation or a replacement API fixture.
    var record: Record = .{ .canonical_file = "File:Controlled.svg", .file_sha1 = "0000000000000000000000000000000000000000",
        .file_timestamp = "2026-10-01T00:00:00Z", .original_width = 1, .original_height = 2,
        .format = .thumbnail, .width_px = 250, .height_px = null, .sizing = .requested_fit,
        .proof_kind = "file-svg-observed-thumbnail-width" };
    try std.testing.expect(observedSvgRasterLogicalWidth(record, 250, null));
    try std.testing.expect(observedSvgRasterLogicalWidth(record, 2147483647, null));
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 2147483648, null));
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 0, null));
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, 250));
    record.proof_kind = "file-logical-axes-width-bound";
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, null));
    record.proof_kind = "file-svg-observed-thumbnail-width"; record.format = .framed;
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, null));
    record.format = .thumbnail; record.sizing = .intrinsic;
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, null));
    record.sizing = .requested_fit; record.original_width = 0;
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, null));
    record.original_width = 1; record.original_height = 0;
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, null));
    record.original_height = 2; record.height_px = 1;
    try std.testing.expect(!observedSvgRasterLogicalWidth(record, 400, null));
}

const CompatibilityTestSource = struct {
    fn check(a: A, fixture: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
        var p: StreamTestSource.Slice = .{ .bytes = fixture.projection, .chunk = 37 };
        var r: StreamTestSource.Slice = .{ .bytes = fixture.raw, .chunk = 37 };
        var projection = p.input(); var raw = r.input();
        try Registry.checkStreamCompatibility(a, &projection, &raw, fixture.site, ns, accepted_core);
        try std.testing.expect(projection.digest == null and raw.digest == null);
        const p_end = std.mem.indexOfScalar(u8, fixture.projection, '\n').? + 1;
        const r_end = std.mem.indexOfScalar(u8, fixture.raw, '\n').? + 1;
        try std.testing.expect(projection.offset < p_end + 37 and raw.offset < r_end + 37);
    }
};

test "stream compatibility shares known source profiles and refuses incompatible headers" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const v3 = try StreamTestSource.convert(temp, try ObservedSvgTestSource.make(temp, &ns, 0));
    const v4 = try StreamTestSource.convert(temp, try GifGeometryTestSource.make(temp, &ns, .{}));
    for ([_]StreamTestSource.Fixture{ v3, v4 }) |good| {
        try CompatibilityTestSource.check(a, good, &ns);
        var full = try StreamTestSource.init(a, good, &ns, 37); defer full.deinit();
        const end = std.mem.indexOfScalar(u8, good.projection, '\n').?;
        for (0..6) |mode| {
            var header = try std.json.parseFromSliceLeaky(StreamHeader, temp, good.projection[0..end], .{ .allocate = .alloc_always });
            switch (mode) {
                0 => header.generator_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
                1 => try header.source_profile.object.put(temp, "kind", .{ .string = "unproved-profile" }),
                2 => header.namespace_registry_sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
                3 => header.raw_bytes += 1,
                4 => header.base_batches += 1,
                5 => header.core_revision = "ffffffffffffffffffffffffffffffffffffffff",
                else => unreachable,
            }
            var bad = good;
            bad.projection = try std.mem.concat(temp, u8, &.{ try std.json.Stringify.valueAlloc(temp, header, .{}), good.projection[end..] });
            try std.testing.expectError(invalid, CompatibilityTestSource.check(a, bad, &ns));
            try std.testing.expectError(invalid, StreamTestSource.init(a, bad, &ns, 37));
        }
    }
}

test "stream compatibility never substitutes for full fact and raw digest validation" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const good = try StreamTestSource.convert(temp, try ObservedSvgTestSource.make(temp, &ns, 0));
    const end = std.mem.indexOfScalar(u8, good.projection, '\n').? + 1;
    const corrupt = try temp.dupe(u8, good.projection);
    @memset(corrupt[end .. corrupt.len - 1], ' ');
    corrupt[end] = '{'; corrupt[end + 1] = '}';
    const bad = StreamTestSource.Fixture{ .projection = corrupt, .raw = good.raw, .site = good.site };
    try CompatibilityTestSource.check(a, bad, &ns);
    try std.testing.expectError(error.MissingField, StreamTestSource.init(a, bad, &ns, 37));
    var header = try std.json.parseFromSliceLeaky(StreamHeader, temp, good.projection[0 .. end - 1], .{});
    header.raw_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
    const wrong_digest = StreamTestSource.Fixture{
        .projection = try std.mem.concat(temp, u8, &.{ try std.json.Stringify.valueAlloc(temp, header, .{}), good.projection[end - 1 ..] }),
        .raw = good.raw, .site = good.site,
    };
    try CompatibilityTestSource.check(a, wrong_digest, &ns);
    try std.testing.expectError(invalid, StreamTestSource.init(a, wrong_digest, &ns, 37));
    try std.testing.checkAllAllocationFailures(a, CompatibilityTestSource.check, .{ good, &ns });
}

const ReplayContractTestSource = struct {
    const producer_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const producer_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    fn document(a: A, bytes: []const u8, generator: []const u8) ![]const u8 {
        var value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
        try value.object.put(a, "replay_contract", .{ .string = replay_contract });
        try value.object.put(a, "generator_sha256", .{ .string = generator });
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
    fn stream(a: A, fixture: ObservedSvgTestSource.Fixture, generator: []const u8) !ObservedSvgTestSource.Fixture {
        const end = std.mem.indexOfScalar(u8, fixture.projection, '\n').?;
        return .{ .projection = try std.mem.concat(a, u8, &.{ try document(a, fixture.projection[0..end], generator), fixture.projection[end..] }),
            .raw = fixture.raw, .site = fixture.site };
    }
    fn compatibility(a: A, fixture: ObservedSvgTestSource.Fixture, ns: *const namespaces.Registry) !void {
        var p = StreamTestSource.Slice{ .bytes = fixture.projection, .chunk = 17 };
        var r = StreamTestSource.Slice{ .bytes = fixture.raw, .chunk = 19 };
        var projection = p.input(); var raw = r.input();
        try Registry.checkStreamCompatibility(a, &projection, &raw, fixture.site, ns, accepted_core);
        try std.testing.expect(projection.digest == null and raw.digest == null);
    }
};

test "explicit Figure replay contract preserves TIFF and SVG semantics across producer provenance" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var inputs = std.heap.ArenaAllocator.init(a); defer inputs.deinit(); const temp = inputs.allocator();
    const input = try TiffCompanionTestSource.make(temp, &ns, true);
    var legacy = try TiffCompanionTestSource.registry(a, input, &ns); defer legacy.deinit();
    const streamed = try StreamTestSource.convert(temp, .{ .projection = input.projection, .raw = input.raw, .site = TestSource.site });
    const height = try SvgHeightTestSource.make(temp, &ns);
    const height_stream = try StreamTestSource.convert(temp, height);
    for ([_][]const u8{ ReplayContractTestSource.producer_a, ReplayContractTestSource.producer_b }) |generator| {
        const projected = try ReplayContractTestSource.document(temp, input.projection, generator);
        var aggregate = try Registry.init(a, projected, input.raw, TestSource.site, &ns, accepted_core, generator_sha256);
        defer aggregate.deinit();
        const fixture = try ReplayContractTestSource.stream(temp, streamed, generator);
        try ReplayContractTestSource.compatibility(a, fixture, &ns);
        var stream = try StreamTestSource.init(a, fixture, &ns, 7); defer stream.deinit();
        try std.testing.expectEqualDeep(legacy.records, aggregate.records);
        try std.testing.expectEqualDeep(legacy.records, stream.records);
        try std.testing.expect(try permitsLargeRawInput(a, projected));
        for ([_]*Registry{ &aggregate, &stream }) |registry| {
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(registry, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TiffCompanionTestSource.file, .thumbnail, 2421, null));
        }
        const height_fixture = try ReplayContractTestSource.stream(temp, height_stream, generator);
        var height_registry = try StreamTestSource.init(a, height_fixture, &ns, 11); defer height_registry.deinit();
        try std.testing.expectEqual(@as(?u32, 323), try Registry.resolveHeightOccurrence(&height_registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        var old = try std.json.parseFromSliceLeaky(Value, temp, projected, .{});
        _ = old.object.swapRemove("replay_contract");
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(temp, old, .{}), input.raw, TestSource.site, &ns, accepted_core, generator_sha256));
    }
}

test "explicit Figure replay contract rejects unknown contract feature provenance and false facts" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var inputs = std.heap.ArenaAllocator.init(a); defer inputs.deinit(); const temp = inputs.allocator();
    const input = try TiffCompanionTestSource.make(temp, &ns, true);
    const projection = try ReplayContractTestSource.document(temp, input.projection, ReplayContractTestSource.producer_a);
    for (0..5) |mode| {
        var value = try std.json.parseFromSliceLeaky(Value, temp, projection, .{});
        switch (mode) {
            0 => try value.object.put(temp, "replay_contract", .{ .string = "wikidict.figure-files-replay.future" }),
            1 => try value.object.put(temp, "replay_contract", .null),
            2 => try value.object.put(temp, "generator_sha256", .{ .string = "unknown" }),
            3 => try value.object.put(temp, "future_feature", .{ .bool = true }),
            4 => try value.object.getPtr("records").?.array.items[0].object.put(temp, "original_width", .{ .integer = 1 }),
            else => unreachable,
        }
        const changed = try std.json.Stringify.valueAlloc(temp, value, .{});
        if (mode == 3) {
            try std.testing.expectError(error.UnknownField, Registry.init(a, changed, input.raw, TestSource.site, &ns, accepted_core, generator_sha256));
        } else try std.testing.expectError(invalid, Registry.init(a, changed, input.raw, TestSource.site, &ns, accepted_core, generator_sha256));
        if (mode < 4) try std.testing.expect(!try permitsLargeRawInput(a, changed));
    }
    var raw_value = try std.json.parseFromSliceLeaky(Value, temp, input.raw, .{});
    try raw_value.object.getPtr("batches").?.array.items[0].object.put(temp, "future_feature", .{ .bool = true });
    const changed_raw = try std.json.Stringify.valueAlloc(temp, raw_value, .{});
    var value = try std.json.parseFromSliceLeaky(Value, temp, projection, .{});
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(changed_raw, &hash, .{});
    try value.object.put(temp, "raw_sha256", .{ .string = try temp.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
    try std.testing.expectError(error.UnknownField, Registry.init(a, try std.json.Stringify.valueAlloc(temp, value, .{}), changed_raw, TestSource.site, &ns, accepted_core, generator_sha256));
    const stream = try ReplayContractTestSource.stream(temp, try StreamTestSource.convert(temp, .{ .projection = input.projection, .raw = input.raw, .site = TestSource.site }), ReplayContractTestSource.producer_a);
    try ReplayContractTestSource.compatibility(a, stream, &ns);
    const end = std.mem.indexOfScalar(u8, stream.projection, '\n').?;
    for (0..4) |mode| {
        var header = try std.json.parseFromSliceLeaky(Value, temp, stream.projection[0..end], .{});
        switch (mode) {
            0 => try header.object.put(temp, "replay_contract", .null),
            1 => try header.object.put(temp, "replay_contract", .{ .string = "future" }),
            2 => try header.object.put(temp, "generator_sha256", .{ .string = "unknown" }),
            3 => try header.object.put(temp, "future_feature", .{ .bool = true }),
            else => unreachable,
        }
        const bad_stream = ObservedSvgTestSource.Fixture{ .projection = try std.mem.concat(temp, u8, &.{ try std.json.Stringify.valueAlloc(temp, header, .{}), stream.projection[end..] }), .raw = stream.raw, .site = stream.site };
        if (mode == 3) {
            try std.testing.expectError(error.UnknownField, ReplayContractTestSource.compatibility(a, bad_stream, &ns));
            try std.testing.expectError(error.UnknownField, StreamTestSource.init(a, bad_stream, &ns, 7));
        } else {
            try std.testing.expectError(invalid, ReplayContractTestSource.compatibility(a, bad_stream, &ns));
            try std.testing.expectError(invalid, StreamTestSource.init(a, bad_stream, &ns, 7));
        }
    }
    const fact_end = std.mem.indexOfScalarPos(u8, stream.projection, end + 1, '\n').?;
    var false_fact = try std.json.parseFromSliceLeaky(Value, temp, stream.projection[end + 1..fact_end], .{});
    try false_fact.object.put(temp, "original_width", .{ .integer = 1 });
    const false_stream = ObservedSvgTestSource.Fixture{ .projection = try std.mem.concat(temp, u8, &.{ stream.projection[0..end + 1], try std.json.Stringify.valueAlloc(temp, false_fact, .{}), stream.projection[fact_end..] }), .raw = stream.raw, .site = stream.site };
    try ReplayContractTestSource.compatibility(a, false_stream, &ns);
    try std.testing.expectError(invalid, StreamTestSource.init(a, false_stream, &ns, 7));
}

test "explicit Figure replay contract allocation failures retain owned registry cleanup" {
    const Check = struct {
        fn replay(a: A, input: FileTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try Registry.init(a, input.projection, input.raw, TestSource.site, ns, accepted_core, generator_sha256);
            defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var inputs = std.heap.ArenaAllocator.init(a); defer inputs.deinit(); const temp = inputs.allocator();
    var input = try TiffCompanionTestSource.make(temp, &ns, true);
    input.projection = try ReplayContractTestSource.document(temp, input.projection, ReplayContractTestSource.producer_b);
    try std.testing.checkAllAllocationFailures(a, Check.replay, .{ input, &ns });
}


test "explicit Figure stream replay profile survives overwritten header scratch storage" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var inputs = std.heap.ArenaAllocator.init(a); defer inputs.deinit(); const temp = inputs.allocator();
    const input = try TiffCompanionTestSource.make(temp, &ns, true);
    const fixture = try ReplayContractTestSource.stream(temp,
        try StreamTestSource.convert(temp, .{ .projection = input.projection, .raw = input.raw, .site = TestSource.site }),
        ReplayContractTestSource.producer_b);
    var p = StreamTestSource.Slice{ .bytes = fixture.projection, .chunk = 17 };
    var r = StreamTestSource.Slice{ .bytes = fixture.raw, .chunk = 19 };
    var projection = p.input(); var raw = r.input();
    var owned = std.heap.ArenaAllocator.init(a); defer owned.deinit();
    var scratch_bytes: [128 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&scratch_bytes);
    const parsed = try readStreamHeaders(owned.allocator(), scratch.allocator(), &projection, &raw);
    // Reuse all temporary header bytes before dereferencing the dynamic profile.
    @memset(&scratch_bytes, 0xa5);
    _ = try validateFileSource(owned.allocator(), parsed.header, parsed.header.records_count,
        parsed.header.base_batches + parsed.header.observed_batches, fixture.site, &ns, .{ .core = accepted_core }, parsed.contract, parsed.response_epochs);
    try std.testing.expect(parsed.contract);
    try std.testing.expectEqualStrings(ReplayContractTestSource.producer_b, parsed.header.generator_sha256);
    var registry = try StreamTestSource.init(a, fixture, &ns, 7); defer registry.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
        try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
    try std.testing.checkAllAllocationFailures(a, ReplayContractTestSource.compatibility, .{ fixture, &ns });
}


test "streamed Figure fresh fault scratch preserves retained semantics after input release" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); var source_live = true;
    defer if (source_live) source.deinit();
    const input = try ObservedSvgBatchTestSource.make(source.allocator(), &ns, 2, .valid);
    const streamed = try StreamTestSource.convert(source.allocator(), input);
    var retained = try StreamTestSource.init(a, streamed, &ns, 37); defer retained.deinit();
    var fresh = try StreamTestSource.initFreshScratch(a, streamed, &ns, 37); defer fresh.deinit();
    try std.testing.expectEqualDeep(retained.records, fresh.records);
    try std.testing.expectEqual(@as(usize, 4), fresh.records.len);
    source.deinit(); source_live = false;
    for (fresh.records) |record| {
        for ([_]*Registry{ &retained, &fresh }) |registry|
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
                try Registry.resolve(registry, a, record.canonical_file, .thumbnail, 250, null));
    }
}

extern fn ZSTD_compressBound(src_size: usize) usize;
extern fn ZSTD_compress(dst: [*]u8, dst_capacity: usize, src: [*]const u8, src_size: usize, compression_level: c_int) usize;
extern fn ZSTD_isError(code: usize) c_uint;
const RawRecordTestSource = struct {
    fn base64(a: A, bytes: []const u8) ![]const u8 {
        const result = try a.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
        return std.base64.standard.Encoder.encode(result, bytes);
    }
    fn envelope(a: A, line: []const u8) !Value {
        const frame = try a.alloc(u8, ZSTD_compressBound(line.len));
        defer a.free(frame);
        const size = ZSTD_compress(frame.ptr, frame.len, line.ptr, line.len, 1);
        if (ZSTD_isError(size) != 0) return error.TestZstdCompressFailed;
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(line, &hash, .{});
        const value = EncodedRawRecord{ .encoding = "zstd", .raw_bytes = line.len,
            .raw_sha256 = &std.fmt.bytesToHex(hash, .lower), .data = try base64(a, frame[0..size]) };
        return std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, value, .{}), .{ .allocate = .alloc_always });
    }
    fn decode(a: A, bytes: []const u8) !RawFileBatch {
        const value = try rawStreamRecordValue(a, bytes, true);
        try validateTiffCompanionField(value, true);
        return std.json.parseFromValueLeaky(RawFileBatch, a, value, .{ .allocate = .alloc_always });
    }
    fn refused(a: A, value: Value, label: []const u8) !void {
        const bytes = try std.json.Stringify.valueAlloc(a, value, .{});
        if (decode(a, bytes)) |_| {
            std.debug.print("compressed Figure refusal vector accepted: {s}\n", .{label});
            return error.TestUnexpectedResult;
        } else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }
    fn reheader(a: A, fixture: StreamTestSource.Fixture, raw: []const u8, contract: ?[]const u8) !StreamTestSource.Fixture {
        const end = std.mem.indexOfScalar(u8, fixture.projection, '\n').?;
        var value = try std.json.parseFromSliceLeaky(Value, a, fixture.projection[0..end], .{});
        if (contract) |name| try value.object.put(a, "replay_contract", .{ .string = name }) else _ = value.object.swapRemove("replay_contract");
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        try value.object.put(a, "raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        try value.object.put(a, "raw_bytes", .{ .integer = @intCast(raw.len) });
        return .{ .projection = try std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, value, .{}), fixture.projection[end..] }),
            .raw = raw, .site = fixture.site };
    }
    fn stream(a: A, fixture: StreamTestSource.Fixture, mixed: bool) !StreamTestSource.Fixture {
        const end = std.mem.indexOfScalar(u8, fixture.raw, '\n').?;
        var header = try std.json.parseFromSliceLeaky(Value, a, fixture.raw[0..end], .{});
        try header.object.put(a, "record_encoding", .{ .string = raw_record_encoding });
        var raw: std.ArrayList(u8) = .empty;
        try StreamTestSource.append(a, &raw, header);
        var at = end + 1; var index: usize = 0;
        while (at < fixture.raw.len) : (index += 1) {
            const last = std.mem.indexOfScalarPos(u8, fixture.raw, at, '\n').? + 1;
            const line = fixture.raw[at..last];
            if (mixed and index % 2 != 0) try raw.appendSlice(a, line) else
                try StreamTestSource.append(a, &raw, try envelope(a, line));
            at = last;
        }
        return reheader(a, fixture, raw.items, replay_contract_v2);
    }
    fn marker(a: A, fixture: StreamTestSource.Fixture, encoding: ?Value, contract: ?[]const u8) !StreamTestSource.Fixture {
        const end = std.mem.indexOfScalar(u8, fixture.raw, '\n').?;
        var value = try std.json.parseFromSliceLeaky(Value, a, fixture.raw[0..end], .{});
        if (encoding) |name| try value.object.put(a, "record_encoding", name) else _ = value.object.swapRemove("record_encoding");
        const raw = try std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, value, .{}), fixture.raw[end..] });
        return reheader(a, fixture, raw, contract);
    }
};

test "compressed Figure raw records preserve mixed plain authority and owned source fidelity" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) source.deinit(); const temp = source.allocator();
    const input = try ObservedSvgBatchTestSource.make(temp, &ns, 2, .valid);
    const plain = try StreamTestSource.convert(temp, input);
    const encoded = try RawRecordTestSource.stream(temp, plain, true);
    var legacy = try StreamTestSource.init(a, plain, &ns, 17); defer legacy.deinit();
    var registry = try StreamTestSource.init(a, encoded, &ns, 13); defer registry.deinit();
    try std.testing.expectEqualDeep(legacy.records, registry.records);
    try ReplayContractTestSource.compatibility(a, encoded, &ns);
    const raw_end = std.mem.indexOfScalar(u8, plain.raw, '\n').? + 1;
    const line_end = std.mem.indexOfScalarPos(u8, plain.raw, raw_end, '\n').? + 1;
    const original = plain.raw[raw_end..line_end];
    const envelope = try RawRecordTestSource.envelope(temp, original);
    const batch = try RawRecordTestSource.decode(temp, try std.json.Stringify.valueAlloc(temp, envelope, .{}));
    const original_batch = try std.json.parseFromSliceLeaky(RawFileBatch, temp, original, .{});
    try std.testing.expectEqualDeep(original_batch.requests, batch.requests);
    try std.testing.expectEqualStrings(original_batch.response, batch.response);
    source.deinit(); live = false;
    for (registry.records) |record| {
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
            try Registry.resolve(&registry, a, record.canonical_file, .thumbnail, 250, null));
    }
}

test "compressed Figure raw marker requires v2 while v2 plain migration remains supported" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    const plain = try StreamTestSource.convert(temp, try ObservedSvgTestSource.make(temp, &ns, 0));
    const encoded = try RawRecordTestSource.stream(temp, plain, false);
    for ([_]?[]const u8{ null, replay_contract }) |contract| {
        const bad = try RawRecordTestSource.reheader(temp, encoded, encoded.raw, contract);
        try std.testing.expectError(invalid, ReplayContractTestSource.compatibility(a, bad, &ns));
        try std.testing.expectError(invalid, StreamTestSource.init(a, bad, &ns, 17));
    }
    for ([_]Value{ .null, .{ .string = "unknown" } }) |encoding| {
        const bad = try RawRecordTestSource.marker(temp, encoded, encoding, replay_contract_v2);
        try std.testing.expectError(invalid, StreamTestSource.init(a, bad, &ns, 17));
    }
    const unmarked = try RawRecordTestSource.marker(temp, encoded, null, replay_contract_v2);
    try ReplayContractTestSource.compatibility(a, unmarked, &ns);
    try std.testing.expectError(error.UnknownField, StreamTestSource.init(a, unmarked, &ns, 17));
    var migration = try StreamTestSource.init(a, try RawRecordTestSource.reheader(temp, plain, plain.raw, replay_contract_v2), &ns, 17);
    defer migration.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&migration, a, TestSource.file, .thumbnail, 250, null));
}

test "compressed Figure raw envelope rejects malformed frame hash size base64 and JSONL" {
    var source = std.heap.ArenaAllocator.init(std.testing.allocator); defer source.deinit(); const a = source.allocator();
    const line = "{\"requests\":[\"File:A\"],\"response\":\"{}\"}\n";
    const original = try RawRecordTestSource.envelope(a, line);
    _ = try RawRecordTestSource.decode(a, try std.json.Stringify.valueAlloc(a, original, .{}));
    const field_labels = [_][]const u8{ "encoding", "zero-size", "oversize", "bool-size", "float-wire-size", "uppercase-sha", "wrong-sha", "base64", "extra-key", "wrong-size" };
    for (0..10) |mode| {
        var value = try std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, original, .{}), .{});
        switch (mode) {
            0 => try value.object.put(a, "encoding", .{ .string = "gzip" }),
            1 => try value.object.put(a, "raw_bytes", .{ .integer = 0 }),
            2 => try value.object.put(a, "raw_bytes", .{ .integer = stream_batch_limit + 1 }),
            3 => try value.object.put(a, "raw_bytes", .{ .bool = true }),
            4 => try value.object.put(a, "raw_bytes", .{ .number_string = try std.fmt.allocPrint(a, "{d}.0", .{line.len}) }),
            5 => try value.object.put(a, "raw_sha256", .{ .string = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }),
            6 => try value.object.put(a, "raw_sha256", .{ .string = "0000000000000000000000000000000000000000000000000000000000000000" }),
            7 => try value.object.put(a, "data", .{ .string = "A/==" }),
            8 => try value.object.put(a, "extra", .{ .bool = true }),
            9 => try value.object.put(a, "raw_bytes", .{ .integer = @intCast(line.len - 1) }),
            else => unreachable,
        }
        if (mode == 4) {
            // Integral floats stringify as integer tokens unless the wire spelling is explicit.
            const wire = try std.json.Stringify.valueAlloc(a, value, .{});
            const parsed = try std.json.parseFromSliceLeaky(Value, a, wire, .{});
            try std.testing.expect((try field(parsed, "raw_bytes")) == .float);
        }
        try RawRecordTestSource.refused(a, value, field_labels[mode]);
    }
    const nested = try std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, original, .{}), "\n" });
    for ([_][]const u8{ line[0 .. line.len - 1], "{}\n\n", "{}\r\n", "\xef\xbb\xbf{}\n", "\xff\n", nested },
        [_][]const u8{ "missing-LF", "extra-LF", "CR", "BOM", "UTF8", "nested-envelope" }) |invalid_line, label|
        try RawRecordTestSource.refused(a, try RawRecordTestSource.envelope(a, invalid_line), label);
    const data = try string(original, "data");
    const size = try std.base64.standard.Decoder.calcSizeForSlice(data);
    const frame = try a.alloc(u8, size); try std.base64.standard.Decoder.decode(frame, data);
    const duplicate = try std.mem.concat(a, u8, &.{ frame, frame });
    const trailing = try std.mem.concat(a, u8, &.{ frame, "junk" });
    const corrupt = try a.dupe(u8, frame); corrupt[0] = 0;
    for ([_][]const u8{ frame[0 .. frame.len - 1], duplicate, trailing, corrupt, "\x50\x2a\x4d\x18\x00\x00\x00\x00" },
        [_][]const u8{ "truncated", "duplicate-frame", "trailing-bytes", "corrupt-magic", "skippable-frame" }) |invalid_frame, label| {
        var value = try std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, original, .{}), .{});
        try value.object.put(a, "data", .{ .string = try RawRecordTestSource.base64(a, invalid_frame) });
        try RawRecordTestSource.refused(a, value, label);
    }
}

test "compressed Figure raw full replay still rejects rehashed semantic corruption" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    const initial = try ObservedSvgTestSource.make(temp, &ns, 0);
    const plain = try StreamTestSource.convert(temp, initial);
    const end = std.mem.indexOfScalar(u8, plain.raw, '\n').? + 1;
    const last = std.mem.indexOfScalarPos(u8, plain.raw, end, '\n').?;
    var record = try std.json.parseFromSliceLeaky(Value, temp, plain.raw[end..last], .{});
    var response = try std.json.parseFromSliceLeaky(Value, temp, try string(record, "response"), .{});
    const info = response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?;
    try info.array.items[0].object.put(temp, "width", .{ .integer = 1 });
    try record.object.put(temp, "response", .{ .string = try std.json.Stringify.valueAlloc(temp, response, .{}) });
    const changed_raw = try std.mem.concat(temp, u8, &.{ plain.raw[0..end], try std.json.Stringify.valueAlloc(temp, record, .{}), plain.raw[last..] });
    const false_plain = try RawRecordTestSource.reheader(temp, plain, changed_raw, replay_contract_v2);
    const encoded = try RawRecordTestSource.stream(temp, false_plain, false);
    try ReplayContractTestSource.compatibility(a, encoded, &ns);
    try std.testing.expectError(invalid, StreamTestSource.init(a, encoded, &ns, 17));
}

test "compressed Figure raw decoding propagates required allocation failures and cleanup" {
    const Check = struct {
        fn replay(a: A, fixture: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.initFreshScratch(a, fixture, ns, 17); defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
                try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    const fixture = try RawRecordTestSource.stream(temp, try StreamTestSource.convert(temp, try ObservedSvgTestSource.make(temp, &ns, 0)), false);
    try Check.replay(a, fixture, &ns);
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.replay, .{ fixture, &ns });
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

const JpegWidthTestSource = struct {
    fn make(a: A, ns: *const namespaces.Registry, metadata: ?[]const u8, core: []const u8, second_metadata: ?[]const u8) !ObservedSvgTestSource.Fixture {
        const initial = try GifGeometryTestSource.make(a, ns, .{ .v4 = false, .mime = "image/jpeg", .width = 200, .height = 144,
            .metadata = metadata orelse "[]", .core = core });
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{ .allocate = .alloc_always });
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{ .allocate = .alloc_always });
        var response = try std.json.parseFromSliceLeaky(Value, a, original.batches[0].response, .{ .allocate = .alloc_always });
        const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        if (metadata == null) _ = image.object.swapRemove("metadata");
        const first_response = try std.json.Stringify.valueAlloc(a, response, .{});
        var batch_list: std.ArrayList(RawFileBatch) = .empty;
        try batch_list.append(a, .{ .requests = original.batches[0].requests, .response = first_response });
        if (second_metadata) |other| {
            const alias = "Sary:Z-JPEG-alias.jpg";
            try image.object.put(a, "metadata", try std.json.parseFromSliceLeaky(Value, a, other, .{ .allocate = .alloc_always }));
            const redirects = try std.json.Stringify.valueAlloc(a, .{.{ .from = alias, .to = TestSource.file }}, .{});
            try response.object.getPtr("query").?.object.put(a, "redirects", try std.json.parseFromSliceLeaky(Value, a, redirects, .{ .allocate = .alloc_always }));
            try batch_list.append(a, .{ .requests = &.{alias}, .response = try std.json.Stringify.valueAlloc(a, response, .{}) });
            const facts = try a.alloc(FileFact, 2);
            facts[0] = doc.records[0]; facts[1] = doc.records[0];
            facts[1].requested_file = alias; facts[1].batch = 1;
            std.mem.sort(FileFact, facts, {}, struct {
                fn less(_: void, left: FileFact, right: FileFact) bool {
                    return std.mem.order(u8, left.requested_file, right.requested_file) == .lt;
                }
            }.less);
            doc.records = facts;
        }
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = original.schema, .batches = batch_list.items }, .{});
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        doc.raw_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        return .{ .projection = try std.json.Stringify.valueAlloc(a, doc, .{}), .raw = raw, .site = initial.site };
    }
};

test "JPEG width clamp requires complete authenticated unrotated metadata and preserves height authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const Case = struct { metadata: ?[]const u8, allowed: bool };
    for ([_]Case{
        .{ .metadata = "[]", .allowed = false },
        .{ .metadata = "[{\"name\":\"_error\",\"value\":\"0\"}]", .allowed = true },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":1}]", .allowed = true },
        .{ .metadata = "[{\"name\":\"Software\",\"value\":\"retained\"}]", .allowed = true },
        .{ .metadata = null, .allowed = false },
        .{ .metadata = "null", .allowed = false },
        .{ .metadata = "{}", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":6}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":3}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":8}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":2}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":null}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":\"1\"}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":true}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"Orientation\",\"value\":1},{\"name\":\"Orientation\",\"value\":6}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"_error\",\"value\":\"-1\"}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"_error\",\"value\":0}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"_error\",\"value\":\"0\"},{\"name\":\"Orientation\",\"value\":1}]", .allowed = false },
        .{ .metadata = "[{\"name\":\"errors\",\"value\":[]}]", .allowed = false },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
        const temp = arena.allocator();
        const input = try JpegWidthTestSource.make(temp, &ns, case.metadata, current_core, null);
        var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
        const stream = try StreamTestSource.convert(temp, input);
        var streamed = try StreamTestSource.init(a, stream, &ns, 11); defer streamed.deinit();
        arena.deinit(); live = false;
        try std.testing.expectEqualDeep(registry.records, streamed.records);
        for ([_]*const Registry{ &registry, &streamed }) |source| {
            try std.testing.expectEqual(@as(?u32, if (case.allowed) 200 else null), try Registry.resolveWidthLimit(source, a, TestSource.file, .thumbnail));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, TestSource.file, .framed));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, "Missing.jpg", .thumbnail));
            // The grant bounds the caller's request; final resolution never accepts an oversized box.
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, 200, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, 200, 80));
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveHeightOnlyWidth(source, a, TestSource.file, .thumbnail, 80));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(source, a, TestSource.file, .thumbnail, 0));
        }
    }
}

test "JPEG width metadata proof is core bound and cannot hide contradictory alias metadata" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const temp = arena.allocator();
    const lean_input = try JpegWidthTestSource.make(temp, &ns, null, current_core, null);
    var lean = try Registry.init(a, lean_input.projection, lean_input.raw, lean_input.site, &ns, accepted_core, generator_sha256); defer lean.deinit();
    const full_input = try JpegWidthTestSource.make(temp, &ns, "[{\"name\":\"_error\",\"value\":\"0\"}]", current_core, null);
    var full = try Registry.init(a, full_input.projection, full_input.raw, full_input.site, &ns, accepted_core, generator_sha256); defer full.deinit();
    try std.testing.expectEqualDeep(lean.records, full.records);
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&lean, a, TestSource.file, .thumbnail));
    try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&full, a, TestSource.file, .thumbnail));
    for ([_][]const u8{ accepted_core, compatible_core }) |core| {
        const input = try JpegWidthTestSource.make(temp, &ns, "[{\"name\":\"_error\",\"value\":\"0\"}]", core, null);
        var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, TestSource.file, .thumbnail));
        try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveHeightOnlyWidth(&registry, a, TestSource.file, .thumbnail, 80));
    }
    for ([_]bool{ false, true }) |contradictory| {
        const input = try JpegWidthTestSource.make(temp, &ns, "[{\"name\":\"_error\",\"value\":\"0\"}]", current_core, if (contradictory) "[{\"name\":\"Orientation\",\"value\":6}]" else "[{\"name\":\"_error\",\"value\":\"0\"}]");
        var registry = try StreamTestSource.init(a, try StreamTestSource.convert(temp, input), &ns, 13); defer registry.deinit();
        for ([_][]const u8{ TestSource.file, "Sary:Z-JPEG-alias.jpg" }) |name| {
            try std.testing.expectEqual(@as(?u32, if (contradictory) null else 200), try Registry.resolveWidthLimit(&registry, a, name, .thumbnail));
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveHeightOnlyWidth(&registry, a, name, .thumbnail, 80));
        }
    }
}

test "JPEG metadata proof ownership propagates required allocation failures" {
    const Check = struct {
        fn replay(a: A, input: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.initFreshScratch(a, input, ns, 17); defer registry.deinit();
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&registry, a, TestSource.file, .thumbnail));
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try JpegWidthTestSource.make(arena.allocator(), &ns, "[{\"name\":\"_error\",\"value\":\"0\"}]", current_core, null);
    const stream = try StreamTestSource.convert(arena.allocator(), input);
    try Check.replay(a, stream, &ns);
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.replay, .{ stream, &ns });
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

const ResponseEpochTestSource = struct {
    const Fixture = ObservedSvgTestSource.Fixture;
    fn contract(a: A, bytes: []const u8, selected: ?[]const u8) ![]const u8 {
        var doc = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        if (selected) |value| try doc.object.put(a, "replay_contract", .{ .string = value }) else _ = doc.object.swapRemove("replay_contract");
        return std.json.Stringify.valueAlloc(a, doc, .{});
    }
    fn seal(a: A, doc: FilesDocument, batches: []const RawFileBatch, site: []const u8, streamed: bool, selected: ?[]const u8) !Fixture {
        if (streamed) {
            const input = try StreamTestSource.parts(a, doc, batches, site);
            const end = std.mem.indexOfScalar(u8, input.projection, '\n').?;
            return .{ .projection = try std.mem.concat(a, u8, &.{ try contract(a, input.projection[0..end], selected), input.projection[end..] }), .raw = input.raw, .site = site };
        }
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = batches }, .{});
        var projected = doc;
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
        projected.raw_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
        return .{ .projection = try contract(a, try std.json.Stringify.valueAlloc(a, projected, .{}), selected), .raw = raw, .site = site };
    }
    fn make(a: A, ns: *const namespaces.Registry, cores: []const []const u8, anchor: []const u8, streamed: bool, selected: ?[]const u8) !Fixture {
        const initial = try GifGeometryTestSource.make(a, ns, .{ .core = anchor, .mime = "image/jpeg", .width = 200, .height = 144,
            .metadata = "[{\"name\":\"_error\",\"value\":\"0\"}]" });
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{});
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{});
        const facts = try a.alloc(FileFact, cores.len);
        const batches = try a.alloc(RawFileBatch, cores.len);
        for (cores, facts, batches, 0..) |core, *fact, *batch, index| {
            const title = try std.fmt.allocPrint(a, "Sary:Epoch-{d}.jpg", .{index});
            var response = try std.json.parseFromSliceLeaky(Value, a, raw.batches[0].response, .{ .allocate = .alloc_always });
            const query = response.object.getPtr("query").?;
            _ = query.object.swapRemove("normalized"); _ = query.object.swapRemove("redirects");
            try query.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = core });
            const page = &query.object.getPtr("pages").?.array.items[0];
            try page.object.put(a, "title", .{ .string = title });
            try page.object.getPtr("imageinfo").?.array.items[0].object.put(a, "canonicaltitle", .{ .string = title });
            const names = try a.alloc([]const u8, 1); names[0] = title;
            batch.* = .{ .requests = names, .response = try std.json.Stringify.valueAlloc(a, response, .{}) };
            fact.* = doc.records[0]; fact.requested_file = title; fact.canonical_file = title; fact.batch = @intCast(index);
        }
        doc.records = facts;
        return seal(a, doc, batches, initial.site, streamed, selected);
    }
    fn init(a: A, input: Fixture, ns: *const namespaces.Registry, streamed: bool, comptime fresh: bool) !Registry {
        if (!streamed) return Registry.init(a, input.projection, input.raw, input.site, ns, current_core, generator_sha256);
        var p = StreamTestSource.Slice{ .bytes = input.projection, .chunk = 13 };
        var r = StreamTestSource.Slice{ .bytes = input.raw, .chunk = 17 };
        var projection = p.input(); var raw = r.input();
        var result = if (fresh)
            try Registry.initStreamWithScratchReset(.free_all, a, &projection, &raw, input.site, ns, .{ .core = current_core })
        else try Registry.initStream(a, &projection, &raw, input.site, ns, current_core);
        errdefer result.deinit();
        try std.testing.expect(projection.digest != null and raw.digest != null);
        return result;
    }
    fn compatibility(a: A, input: Fixture, ns: *const namespaces.Registry) !void {
        var p = StreamTestSource.Slice{ .bytes = input.projection, .chunk = 13 };
        var r = StreamTestSource.Slice{ .bytes = input.raw, .chunk = 17 };
        var projection = p.input(); var raw = r.input();
        try Registry.checkStreamCompatibility(a, &projection, &raw, input.site, ns, current_core);
        try std.testing.expect(projection.digest == null and raw.digest == null);
    }
    fn changeEpoch(a: A, ns: *const namespaces.Registry, input: Fixture, companion_core: []const u8, streamed: bool) !Fixture {
        const profile_fixture = try GifGeometryTestSource.make(a, ns, .{});
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, input.projection, .{});
        doc.core_revision = current_core;
        doc.source_profile = (try std.json.parseFromSliceLeaky(FilesDocument, a, profile_fixture.projection, .{})).source_profile;
        const parsed = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{});
        const batches = try a.dupe(RawFileBatch, parsed.batches);
        for (batches) |*batch| {
            var response = try std.json.parseFromSliceLeaky(Value, a, batch.response, .{});
            try response.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = response_core });
            batch.response = try std.json.Stringify.valueAlloc(a, response, .{});
            if (batch.tiff_metadata_response) |bytes| {
                var companion = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
                try companion.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = companion_core });
                batch.tiff_metadata_response = try std.json.Stringify.valueAlloc(a, companion, .{});
            }
        }
        return seal(a, doc, batches, profile_fixture.site, streamed, replay_contract_v3);
    }
};

test "compatible response epochs preserve exact aggregate stream facts and JPEG metadata grants" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][2][]const u8{ .{ current_core, current_core }, .{ current_core, response_core }, .{ response_core, response_core } }) |cores| {
        const plain = try ResponseEpochTestSource.make(temp, &ns, &cores, cores[0], false, replay_contract_v3);
        const stream = try ResponseEpochTestSource.make(temp, &ns, &cores, cores[0], true, replay_contract_v3);
        try ResponseEpochTestSource.compatibility(a, stream, &ns);
        var aggregate = try ResponseEpochTestSource.init(a, plain, &ns, false, false); defer aggregate.deinit();
        var streamed = try ResponseEpochTestSource.init(a, stream, &ns, true, false); defer streamed.deinit();
        try std.testing.expectEqualDeep(aggregate.records, streamed.records);
        try std.testing.expectEqual(@as(usize, 2), aggregate.records.len);
        for ([_]*const Registry{ &aggregate, &streamed }) |registry| {
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(registry, a, "Sary:Epoch-1.jpg", .thumbnail));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(registry, a, "Sary:Epoch-1.jpg", .thumbnail, 200, null));
        }
    }
}

test "compatible response epochs reject legacy downgrade unknown core registration and false facts" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const non_gif = try ResponseEpochTestSource.make(temp, &ns, &.{response_core}, response_core, false, null);
    var non_gif_doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, non_gif.projection, .{});
    non_gif_doc.source_profile = try TestSource.profileValue(temp, non_gif.site);
    const non_gif_batches = try std.json.parseFromSliceLeaky(RawFileBatches, temp, non_gif.raw, .{});
    for ([_]bool{ false, true }) |streamed| {
        const bad = try ResponseEpochTestSource.seal(temp, non_gif_doc, non_gif_batches.batches, non_gif.site, streamed, replay_contract_v3);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        if (streamed) try std.testing.expectError(invalid, ResponseEpochTestSource.compatibility(a, bad, &ns));
    }
    for ([_]?[]const u8{ null, replay_contract, replay_contract_v2, "wikidict.figure-file-replay.future" }) |selected| {
        for ([_]bool{ false, true }) |streamed| {
            const input = try ResponseEpochTestSource.make(temp, &ns, &.{ current_core, response_core }, current_core, streamed, selected);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, input, &ns, streamed, false));
        }
    }
    const input = try ResponseEpochTestSource.make(temp, &ns, &.{ current_core, response_core }, current_core, false, null);
    const original = try std.json.parseFromSliceLeaky(RawFileBatches, temp, input.raw, .{});
    for (0..5) |mode| {
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, input.projection, .{ .allocate = .alloc_always });
        const batches = try temp.dupe(RawFileBatch, original.batches);
        var response = try std.json.parseFromSliceLeaky(Value, temp, batches[1].response, .{ .allocate = .alloc_always });
        const query = response.object.getPtr("query").?;
        if (mode == 0) try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = "0000000000000000000000000000000000000000" });
        if (mode == 1) try query.object.getPtr("extensions").?.array.items[0].object.put(temp, "vcs-version", .{ .string = "0000000000000000000000000000000000000000" });
        if (mode == 2) try query.object.getPtr("general").?.object.put(temp, "lang", .{ .string = "en" });
        if (mode == 3) try response.object.put(temp, "curtimestamp", .{ .string = "2000-01-01T00:00:00Z" });
        if (mode == 4) {
            const records = try temp.dupe(FileFact, doc.records); records[1].original_width += 1; doc.records = records;
        }
        batches[1].response = try std.json.Stringify.valueAlloc(temp, response, .{});
        for ([_]bool{ false, true }) |streamed| {
            const bad = try ResponseEpochTestSource.seal(temp, doc, batches, input.site, streamed, replay_contract_v3);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
}

test "compatible response epochs bind TIFF companion epoch and exclude HTML occurrence authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const tiff = try TiffCompanionTestSource.make(temp, &ns, true);
    const fixture = ObservedSvgTestSource.Fixture{ .projection = tiff.projection, .raw = tiff.raw, .site = TestSource.site };
    const html = try SvgHeightTestSource.make(temp, &ns);
    for ([_]bool{ false, true }) |streamed| {
        const good = try ResponseEpochTestSource.changeEpoch(temp, &ns, fixture, response_core, streamed);
        var registry = try ResponseEpochTestSource.init(a, good, &ns, streamed, false); defer registry.deinit();
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
        const bad = try ResponseEpochTestSource.changeEpoch(temp, &ns, fixture, current_core, streamed);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        const unproved_html = try ResponseEpochTestSource.changeEpoch(temp, &ns, html, response_core, streamed);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, unproved_html, &ns, streamed, false));
    }
}

test "compatible response epoch stream owns facts after source release and required allocation failures" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
    const fixture = try ResponseEpochTestSource.make(arena.allocator(), &ns, &.{ current_core, response_core }, current_core, true, replay_contract_v3);
    const Check = struct {
        fn replay(backing: A, input: ResponseEpochTestSource.Fixture, registry_ns: *const namespaces.Registry) !void {
            var result = try ResponseEpochTestSource.init(backing, input, registry_ns, true, true); defer result.deinit();
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&result, backing, "Sary:Epoch-1.jpg", .thumbnail));
        }
    };
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.replay, .{ fixture, &ns });
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
    var result = try ResponseEpochTestSource.init(a, fixture, &ns, true, false); defer result.deinit();
    arena.deinit(); live = false;
    try std.testing.expectEqualStrings("Sary:Epoch-1.jpg", result.records[1].canonical_file);
    try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&result, a, "Sary:Epoch-1.jpg", .thumbnail));
}

const SvgHeightUpfitTestSource = struct {
    const title = "Observed upfit page";
    const Fixture = ObservedSvgTestSource.Fixture;
    fn make(a: A, ns: *const namespaces.Registry, width: u32, height: u32, requested: u32, observed_width: u32, observed_height: u32) !Fixture {
        const initial = try GifGeometryTestSource.make(a, ns, .{ .mime = "image/svg+xml", .mediatype = "DRAWING", .width = width, .height = height });
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{ .allocate = .alloc_always });
        const raw_doc = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{ .allocate = .alloc_always });
        const options = try std.fmt.allocPrint(a, "x{d}px|thumb|right|caption", .{requested});
        const href = try std.fmt.allocPrint(a, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = TestSource.file }, .formatEscaped)});
        const html = try std.fmt.allocPrint(a,
            "<div><figure typeof=\"mw:File/Thumb\" class=\"mw-halign-right\"><a class=\"mw-file-description\" href=\"/wiki/{s}\"><img src=\"//thumb.example/retained.png\" class=\"mw-file-element\" width=\"{d}\" height=\"{d}\" data-file-width=\"{d}\" data-file-height=\"{d}\"/></a><figcaption>caption</figcaption></figure></div>",
            .{href, observed_width, observed_height, width, height});
        const response = try std.json.Stringify.valueAlloc(a, .{ .parse = .{ .title = title, .pageid = @as(u32, 1), .text = html } }, .{});
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(response, &hash, .{});
        const receipt = try std.json.Stringify.valueAlloc(a, .{ .accepted = true, .status = @as(u32, 200), .request_count = @as(u32, 1),
            .response = "response01.raw.json", .response_bytes = response.len, .response_sha256 = &std.fmt.bytesToHex(hash, .lower) }, .{});
        const token = try std.fmt.allocPrint(a, "[[{s}|{s}]]", .{TestSource.file, options});
        const escaped_title = try std.fmt.allocPrint(a, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = title }, .formatEscaped)});
        const escaped_text = try std.fmt.allocPrint(a, "{f}", .{std.fmt.alt(std.Uri.Component{ .raw = token }, .formatEscaped)});
        const url = try std.fmt.allocPrint(a, "https:{s}/w/api.php?action=parse&contentmodel=wikitext&format=json&formatversion=2&maxlag=5&prop=text&title={s}&text={s}", .{try officialServer(a, ns.wiki), escaped_title, escaped_text});
        const request = try std.json.Stringify.valueAlloc(a, .{ .controlled_single_token = true, .full_historical_page_render = false, .request_count = @as(u32, 1), .url = url,
            .query = .{ .action = "parse", .contentmodel = "wikitext", .format = "json", .formatversion = "2", .maxlag = "5", .prop = "text", .title = title, .text = token } }, .{});
        const observations = try a.alloc(RawSvgHeightObservation, 1); observations[0] = .{ .request = request, .receipt = receipt, .response = response };
        const batches = try a.alloc(RawFileBatch, 2); batches[0] = raw_doc.batches[0];
        batches[1] = .{ .requests = batches[0].requests, .response = batches[0].response, .observed_svg_occurrences = observations };
        const declared = try a.alloc(SvgHeightObservation, 1);
        declared[0] = .{ .wiki = ns.wiki, .title = title, .options = options, .height_px = requested,
            .observed_width_px = observed_width, .observed_height_px = observed_height, .batch = 1, .parse_core_binding_proven = false };
        var fact = doc.records[0]; fact.observed_svg_heights = declared; doc.records = try a.dupe(FileFact, &.{fact});
        return SvgHeightTestSource.repack(a, doc, batches, initial.site);
    }
};

test "observed SVG height upfit retains logical client bounds streamed ownership geometry actions and codec" {
    const Shape = struct {
        fn check(a: A, blocks: anytype, file: []const u8, explicit_height: ?u32) !void {
            var member: []const u8 = "one paragraph owns the unchanged single-LF source";
            errdefer std.debug.print("SVG upfit flow member={s}\n", .{member});
            try std.testing.expectEqual(@as(usize, 1), blocks.len);
            try std.testing.expect(blocks[0].kind == .paragraph);
            try std.testing.expectEqual(@as(u8, 0), blocks[0].depth);
            try std.testing.expectEqualStrings("", blocks[0].list_path);
            try std.testing.expect(blocks[0].figure == null and blocks[0].table == null and blocks[0].style == null);
            try std.testing.expectEqual(@as(usize, 0), blocks[0].spans.len);
            const parts = blocks[0].flow orelse return error.TestUnexpectedResult;
            member = "ordered Figure then following inline flow";
            try std.testing.expectEqual(@as(usize, 2), parts.len);
            try std.testing.expect(parts[0].kind == .figure and parts[1].kind == .@"inline");
            const figure = parts[0].figure orelse return error.TestUnexpectedResult;
            const image = figure.content.image.span.image orelse return error.TestUnexpectedResult;
            member = "unchanged logical bounds geometry and image action";
            try std.testing.expectEqualStrings(file, image.file);
            try std.testing.expectEqual(@as(?u32, 179), image.width_px);
            try std.testing.expectEqual(explicit_height, image.height_px);
            try std.testing.expectEqual(types.FigureSizingPolicy.requested_fit, figure.content.image.sizing);
            try std.testing.expectEqual(types.FigureFormat.thumbnail, figure.format);
            try std.testing.expectEqual(types.FigurePlacement.float_right, figure.placement);
            try std.testing.expectEqual(types.FigureClear.right, figure.clear);
            try std.testing.expect(figure.content.image.span.kind == .link);
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "File:{s}", .{file}), figure.content.image.span.target);
            member = "complete following body text and sole Next action";
            var visible: std.ArrayList(u8) = .empty;
            defer visible.deinit(a);
            var actions: usize = 0;
            for (parts[1].spans) |span| {
                try visible.appendSlice(a, span.text);
                if (comptime @hasField(@TypeOf(span), "trail")) try visible.appendSlice(a, span.trail);
                try std.testing.expect(span.image == null);
                if (span.target.len != 0) {
                    actions += 1;
                    try std.testing.expect(span.kind == .link);
                    try std.testing.expectEqualStrings("Next", span.target);
                    try std.testing.expectEqualStrings("next", span.text);
                }
            }
            try std.testing.expectEqualStrings(" After next", visible.items);
            try std.testing.expectEqual(@as(usize, 1), actions);
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source_arena = std.heap.ArenaAllocator.init(a); var source_live = true; defer if (source_live) source_arena.deinit();
    const input = try SvgHeightUpfitTestSource.make(source_arena.allocator(), &ns, 108, 121, 200, 178, 200);
    var legacy = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    var streamed = try StreamTestSource.init(a, try StreamTestSource.convert(source_arena.allocator(), input), &ns, 17); defer streamed.deinit();
    source_arena.deinit(); source_live = false;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var paint_profile = try encoder.table_style_profile.parseAlloc(temp, ""); defer paint_profile.deinit();
    const options = "x200px|thumb|right|caption";
    try std.testing.expectEqualDeep(legacy.records, streamed.records);
    for ([_]*Registry{ &legacy, &streamed }, 0..) |registry, registry_index| {
        var member: []const u8 = "selected callback and original independent refusals";
        errdefer std.debug.print("SVG upfit registry={d} member={s}\n", .{registry_index, member});
        // 179 is a source width bound, not the physical178 raster width. It
        // enters ImageHandler's height-limited branch, retaining logical200.
        try std.testing.expectEqual(@as(?u32, 179), try Registry.resolveHeightOccurrence(registry, temp, ns.wiki, SvgHeightUpfitTestSource.title, TestSource.file, .thumbnail, options, 200));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(registry, temp, TestSource.file, .thumbnail, 200));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, temp, TestSource.file, .thumbnail, 179, 200));
        // A separate explicit width-only request now uses the qualified SVG
        // source policy. It has logical height201, not this observed height200.
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(registry, temp, TestSource.file, .thumbnail, 179, null));
        try std.testing.expectEqual(@as(u64, 201), (@as(u64, 121) * 179 + 108 / 2) / 108);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, temp, TestSource.file, .thumbnail, 179, 201));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, temp, TestSource.file, .framed, 179, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, temp, "Unknown.svg", .thumbnail, 179, null));
        var withheld = registry.*;
        withheld.file_authority = false;
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&withheld, temp, TestSource.file, .thumbnail, 179, null));
        withheld.file_authority = true;
        withheld.height_bound_records = &.{};
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&withheld, temp, TestSource.file, .thumbnail, 179, null));
        withheld.height_bound_records = &.{.png};
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&withheld, temp, TestSource.file, .thumbnail, 179, null));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, temp, ns.wiki, "Other page", TestSource.file, .thumbnail, options, 200));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, temp, ns.wiki, SvgHeightUpfitTestSource.title, TestSource.file, .framed, options, 200));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(registry, temp, ns.wiki, SvgHeightUpfitTestSource.title, TestSource.file, .thumbnail, "x200px|thumb|right|changed", 200));
        const compiler = encoder.presentation_compile;
        for ([_]?u32{ 200, null }) |explicit_height| {
            const selected_options = if (explicit_height != null) options else "179px|thumb|right|caption";
            var renderer: compiler.Renderer = .{ .a = temp, .context = .{ .title = SvgHeightUpfitTestSource.title, .namespace_catalog = &ns, .table_styles = &paint_profile,
                .figure_sizing = .{ .ctx = registry, .resolve_fn = Registry.resolve, .resolve_height_only_width_fn = Registry.resolveHeightOnlyWidth, .resolve_height_occurrence_fn = Registry.resolveHeightOccurrence } } };
            const source = try std.fmt.allocPrint(temp, "[[{s}|{s}]]\nAfter [[Next|next]]", .{TestSource.file, selected_options});
            const blocks = try renderer.renderBody(source);
            // One physical LF is a soft paragraph separator. extractFigures
            // retains that paragraph and its ordered Figure/inline flow owner.
            member = "raw ordinary paragraph flow and complete following action";
            const file = ns.ofTitle(TestSource.file).text;
            try Shape.check(temp, blocks, file, explicit_height);
            const Section = struct { level: u8 = 2, title: []const u8 = "English", blocks: []const compiler.Block };
            const sections = [_]Section{.{ .blocks = blocks }};
            const bytes = try encoder.presentation_codec.encodeBuildAlloc(temp, &[_]compiler.Span{}, &sections, types.Layout{}, try renderer.finishReferences(), renderer.media.items);
            const stored = try encoder.presentation_codec.decodeAlloc(temp, bytes, "upfit", .language, .{ .code = "en", .heading = "English" });
            try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(temp, stored));
            member = "stored complete flow and unchanged geometry actions and media";
            try std.testing.expectEqual(@as(usize, 1), stored.entry.sections.len);
            try Shape.check(temp, stored.entry.sections[0].blocks, file, explicit_height);
            try std.testing.expectEqual(@as(usize, 1), stored.entry.media.len);
            try std.testing.expectEqualStrings(file, stored.entry.media[0].file);
            try std.testing.expect(stored.entry.media[0].kind == .image);
            try std.testing.expectEqualStrings("caption", stored.entry.media[0].caption);
            try std.testing.expectEqual(@as(usize, 0), stored.entry.references.len);
            try std.testing.expectEqual(@as(?u32, 178), svgHeightFit(108, 121, 200));
        }
    }
}

test "SVG observed upfit preserves exact image logical height MIME identity context and finite bounds" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][2]u32{ .{179,200}, .{178,199}, .{108,121} }, 0..) |observed, index| {
        errdefer std.debug.print("SVG upfit rejected image member={d}\n", .{index});
        const bad = try SvgHeightUpfitTestSource.make(temp, &ns, 108, 121, 200, observed[0], observed[1]);
        try std.testing.expectError(invalid, Registry.init(a, bad.projection, bad.raw, bad.site, &ns, accepted_core, generator_sha256));
    }
    const input = try SvgHeightUpfitTestSource.make(temp, &ns, 108, 121, 200, 178, 200);
    for (0..7) |index| {
        errdefer std.debug.print("SVG upfit rejected authority member={d}\n", .{index});
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, input.projection, .{ .allocate = .alloc_always });
        var fact = doc.records[0];
        var observation = fact.observed_svg_heights.?[0];
        switch (index) {
            0 => fact.state = .missing, 1 => fact.state = .unsupported,
            2 => { fact.mime = "image/png"; fact.mediatype = "BITMAP"; },
            3 => fact.original_width = 0, 4 => fact.original_height = 0,
            5 => fact.file_sha1 = "0000000000000000000000000000000000000000",
            6 => observation.parse_core_binding_proven = true,
            else => unreachable,
        }
        fact.observed_svg_heights = &.{observation}; doc.records = &.{fact};
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(temp, doc, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256));
    }
    for ([_][4]u32{ .{108,121,200,178}, .{100,100,250,250}, .{100,100,100,100}, .{495,552,250,224}, .{323,415,250,194} }) |axes| {
        try std.testing.expectEqual(@as(?u32, axes[3]), svgHeightFit(axes[0], axes[1], axes[2]));
    }
    try std.testing.expectEqual(@as(?u32, 323), svgHeightWidthBound(323, 415, 250));
    try std.testing.expectEqual(@as(?u32, 100), svgHeightWidthBound(100, 100, 100));
    try std.testing.expectEqual(@as(?u32, null), svgHeightFit(0, 121, 200));
    try std.testing.expectEqual(@as(?u32, null), svgHeightFit(108, 0, 200));
    try std.testing.expectEqual(@as(?u32, null), svgHeightFit(108, 121, 0));
    try std.testing.expectEqual(@as(?u32, null), svgHeightFit(std.math.maxInt(u32), 1, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?u32, null), svgHeightWidthBound(std.math.maxInt(u32), 1, 2));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), svgHeightFit(3000000001, 3000000000, 4294967294));
    try std.testing.expectEqual(@as(?u32, null), svgHeightWidthBound(3000000001, 3000000000, 4294967294));
}

const RegistrationEpochTestSource = struct {
    const Fixture = ObservedSvgTestSource.Fixture;
    // seal adds only this explicitly selected contract outside FilesDocument.
    // Consume it here; strict typed parsing still rejects every other field.
    fn document(a: A, bytes: []const u8) !FilesDocument {
        var value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        if (value != .object) return error.InvalidFixtureContract;
        if (value.object.get("replay_contract")) |selected| {
            if (selected != .string or !equal(selected.string, replay_contract_v3)) return error.InvalidFixtureContract;
            _ = value.object.swapRemove("replay_contract");
        }
        return std.json.parseFromSliceLeaky(FilesDocument, a,
            try std.json.Stringify.valueAlloc(a, value, .{}), .{ .allocate = .alloc_always });
    }
    fn response(a: A, bytes: []const u8, core: []const u8) ![]const u8 {
        var value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        const query = value.object.getPtr("query").?;
        try query.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = core });
        for (query.object.getPtr("extensions").?.array.items) |*extension| {
            if (equal(try string(extension.*, "name"), "TimedMediaHandler"))
                try extension.object.put(a, "vcs-version", .{ .string = if (equal(core, registration_core)) registration_tmh else "2d3ee29044041c34a456981b50ad53e87bc12c6a" });
        }
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
    fn rebind(a: A, ns: *const namespaces.Registry, input: Fixture, anchor: []const u8, cores: []const []const u8, streamed: bool, contract_value: ?[]const u8) !Fixture {
        const gif_fixture = try GifGeometryTestSource.make(a, ns, .{});
        const site = try response(a, gif_fixture.site, anchor);
        var doc = try document(a, input.projection);
        doc.core_revision = anchor;
        doc.source_profile = (try std.json.parseFromSliceLeaky(FilesDocument, a, gif_fixture.projection, .{ .allocate = .alloc_always })).source_profile;
        try doc.source_profile.object.getPtr("media_extensions").?.object.put(a, "TimedMediaHandler", .{ .string = if (equal(anchor, registration_core)) registration_tmh else "2d3ee29044041c34a456981b50ad53e87bc12c6a" });
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(site, &hash, .{});
        try doc.source_profile.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{ .allocate = .alloc_always });
        const batches = try a.dupe(RawFileBatch, raw.batches);
        try std.testing.expectEqual(batches.len, cores.len);
        for (batches, cores) |*batch, core| {
            batch.response = try response(a, batch.response, core);
            if (batch.tiff_metadata_response) |bytes| batch.tiff_metadata_response = try response(a, bytes, core);
        }
        return ResponseEpochTestSource.seal(a, doc, batches, site, streamed, contract_value);
    }
};

test "registered media epochs preserve mixed aggregate stream facts and exact JPEG grants" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const old = try ResponseEpochTestSource.make(temp, &ns, &.{ current_core, current_core, current_core }, current_core, false, replay_contract_v3);
    _ = try RegistrationEpochTestSource.document(temp, old.projection);
    var unknown = try std.json.parseFromSliceLeaky(Value, temp, old.projection, .{ .allocate = .alloc_always });
    try unknown.object.put(temp, "unreviewed_fixture_field", .{ .bool = true });
    try std.testing.expectError(error.UnknownField, RegistrationEpochTestSource.document(temp,
        try std.json.Stringify.valueAlloc(temp, unknown, .{})));
    for ([_]Value{ .{ .string = replay_contract_v2 }, .{ .string = "unreviewed-contract" }, .{ .bool = true } }) |bad_contract| {
        var malformed = try std.json.parseFromSliceLeaky(Value, temp, old.projection, .{ .allocate = .alloc_always });
        try malformed.object.put(temp, "replay_contract", bad_contract);
        try std.testing.expectError(error.InvalidFixtureContract, RegistrationEpochTestSource.document(temp,
            try std.json.Stringify.valueAlloc(temp, malformed, .{})));
    }
    for ([_][]const u8{ current_core, registration_core }) |anchor| {
        const plain = try RegistrationEpochTestSource.rebind(temp, &ns, old, anchor, &.{ current_core, response_core, registration_core }, false, replay_contract_v3);
        const stream = try RegistrationEpochTestSource.rebind(temp, &ns, old, anchor, &.{ current_core, response_core, registration_core }, true, replay_contract_v3);
        try ResponseEpochTestSource.compatibility(a, stream, &ns);
        var aggregate = try ResponseEpochTestSource.init(a, plain, &ns, false, false); defer aggregate.deinit();
        var streamed = try ResponseEpochTestSource.init(a, stream, &ns, true, false); defer streamed.deinit();
        try std.testing.expectEqualDeep(aggregate.records, streamed.records);
        try std.testing.expectEqual(@as(usize, 3), aggregate.records.len);
        for ([_]*Registry{ &aggregate, &streamed }) |registry| {
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(registry, a, "Sary:Epoch-2.jpg", .thumbnail));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(registry, a, "Sary:Epoch-2.jpg", .thumbnail, 200, null));
        }
    }
}

test "registered media epochs reject legacy core registration profile and context mismatches" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const old = try ResponseEpochTestSource.make(temp, &ns, &.{current_core}, current_core, false, replay_contract_v3);
    for ([_]?[]const u8{ null, replay_contract, replay_contract_v2 }) |selected| {
        for ([_]bool{ false, true }) |streamed| {
            const bad = try RegistrationEpochTestSource.rebind(temp, &ns, old, registration_core, &.{registration_core}, streamed, selected);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
    const original = try RegistrationEpochTestSource.rebind(temp, &ns, old, registration_core, &.{registration_core}, false, replay_contract_v3);
    for (0..9) |mode| {
        var doc = try RegistrationEpochTestSource.document(temp, original.projection);
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{ .allocate = .alloc_always });
        const batches = try temp.dupe(RawFileBatch, raw.batches);
        var source = try std.json.parseFromSliceLeaky(Value, temp, batches[0].response, .{ .allocate = .alloc_always });
        const query = source.object.getPtr("query").?;
        if (mode == 0) try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = "0000000000000000000000000000000000000000" });
        if (mode == 1) {
            for (query.object.getPtr("extensions").?.array.items) |*item| {
                if (equal(try string(item.*, "name"), "TimedMediaHandler")) try item.object.put(temp, "vcs-version", .{ .string = "2d3ee29044041c34a456981b50ad53e87bc12c6a" });
            }
        }
        if (mode == 2) try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = current_core });
        if (mode == 3) {
            const extensions = query.object.getPtr("extensions").?;
            const duplicate = extensions.array.items[0]; try extensions.array.append(duplicate);
        }
        if (mode == 4) try query.object.getPtr("general").?.object.put(temp, "lang", .{ .string = "en" });
        var site = original.site;
        if (mode == 5) try doc.source_profile.object.getPtr("media_extensions").?.object.put(temp, "TimedMediaHandler", .{ .string = "2d3ee29044041c34a456981b50ad53e87bc12c6a" });
        if (mode == 6) {
            doc.source_profile = try TestSource.profileValue(temp, site);
            try doc.source_profile.object.getPtr("media_extensions").?.object.put(temp, "TimedMediaHandler", .{ .string = registration_tmh });
        }
        if (mode == 7) site = try RegistrationEpochTestSource.response(temp, site, current_core);
        if (mode == 8) {
            doc.core_revision = "0000000000000000000000000000000000000000";
            site = try RegistrationEpochTestSource.response(temp, site, doc.core_revision);
        }
        if (mode >= 7) {
            var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(site, &hash, .{});
            try doc.source_profile.object.put(temp, "site_raw_sha256", .{ .string = try temp.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        }
        batches[0].response = try std.json.Stringify.valueAlloc(temp, source, .{});
        for ([_]bool{ false, true }) |streamed| {
            const bad = try ResponseEpochTestSource.seal(temp, doc, batches, site, streamed, replay_contract_v3);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
            if (mode >= 5 and streamed) try std.testing.expectError(invalid, ResponseEpochTestSource.compatibility(a, bad, &ns));
        }
    }
}

test "registered media epochs retain bounded SVG width height and unknown parse core" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const width = try ObservedSvgTestSource.make(temp, &ns, 0);
    const height = try SvgHeightTestSource.make(temp, &ns);
    for ([_]bool{ false, true }) |streamed| {
        const width_input = try RegistrationEpochTestSource.rebind(temp, &ns, width, current_core, &.{ current_core, registration_core }, streamed, replay_contract_v3);
        var width_registry = try ResponseEpochTestSource.init(a, width_input, &ns, streamed, false); defer width_registry.deinit();
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&width_registry, a, TestSource.file, .thumbnail, 250, null));
        const height_input = try RegistrationEpochTestSource.rebind(temp, &ns, height, registration_core, &.{ current_core, registration_core }, streamed, replay_contract_v3);
        var height_registry = try ResponseEpochTestSource.init(a, height_input, &ns, streamed, false); defer height_registry.deinit();
        try std.testing.expectEqual(@as(?u32, 323), try Registry.resolveHeightOccurrence(&height_registry, a, ns.wiki, SvgHeightTestSource.title, TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(&height_registry, a, ns.wiki, "Other page", TestSource.file, .thumbnail, SvgHeightTestSource.options, 250));
        const denied = try RegistrationEpochTestSource.rebind(temp, &ns, height, current_core, &.{ current_core, response_core }, streamed, replay_contract_v3);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, denied, &ns, streamed, false));
    }
    const original = try RegistrationEpochTestSource.rebind(temp, &ns, height, registration_core, &.{ current_core, registration_core }, false, replay_contract_v3);
    var doc = try RegistrationEpochTestSource.document(temp, original.projection);
    const facts = try temp.dupe(FileFact, doc.records); doc.records = facts;
    const observations = try temp.dupe(SvgHeightObservation, facts[0].observed_svg_heights.?);
    observations[0].parse_core_binding_proven = true; facts[0].observed_svg_heights = observations;
    const batches = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{});
    for ([_]bool{ false, true }) |streamed| {
        const bad = try ResponseEpochTestSource.seal(temp, doc, batches.batches, original.site, streamed, replay_contract_v3);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
    }
}

test "registered media epochs bind TIFF companion to actual core and registration" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const tiff = try TiffCompanionTestSource.make(temp, &ns, true);
    const fixture = ObservedSvgTestSource.Fixture{ .projection = tiff.projection, .raw = tiff.raw, .site = TestSource.site };
    const original = try RegistrationEpochTestSource.rebind(temp, &ns, fixture, current_core, &.{registration_core}, false, replay_contract_v3);
    const doc = try RegistrationEpochTestSource.document(temp, original.projection);
    const parsed = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{});
    for ([_]bool{ false, true }) |streamed| {
        const good = try ResponseEpochTestSource.seal(temp, doc, parsed.batches, original.site, streamed, replay_contract_v3);
        var registry = try ResponseEpochTestSource.init(a, good, &ns, streamed, false); defer registry.deinit();
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
        for ([_][]const u8{ current_core, response_core }) |core| {
            const batches = try temp.dupe(RawFileBatch, parsed.batches);
            batches[0].tiff_metadata_response = try RegistrationEpochTestSource.response(temp, batches[0].tiff_metadata_response.?, core);
            const bad = try ResponseEpochTestSource.seal(temp, doc, batches, original.site, streamed, replay_contract_v3);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
}

const DecimalTiffTestSource = struct {
    fn dimensions(a: A, image: *Value, width: []const u8, height: []const u8) !void {
        const metadata = image.object.getPtr("metadata").?;
        const pages = try TiffTestSource.named(metadata, "page_data");
        const page = pages.array.items[0].object.getPtr("value").?;
        (try TiffTestSource.named(page, "width")).* = .{ .string = width };
        (try TiffTestSource.named(page, "height")).* = .{ .string = height };
        _ = a;
    }
    fn make(a: A, ns: *const namespaces.Registry, companion: bool, width: []const u8) !FileTestSource.Fixture {
        const original = try TiffCompanionTestSource.make(a, ns, companion);
        var source = try std.json.parseFromSliceLeaky(RawFileBatches, a, original.raw, .{ .allocate = .alloc_always });
        const batches = try a.dupe(RawFileBatch, source.batches);
        const field_bytes = if (companion) &batches[0].tiff_metadata_response.? else &batches[0].response;
        var response = try std.json.parseFromSliceLeaky(Value, a, field_bytes.*, .{ .allocate = .alloc_always });
        const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        try dimensions(a, image, width, "3000");
        field_bytes.* = try std.json.Stringify.valueAlloc(a, response, .{});
        source.batches = batches;
        return .{ .projection = original.projection, .raw = try std.json.Stringify.valueAlloc(a, source, .{}) };
    }
};

test "TIFF decimal page axes require canonical positive u32 text and preserve strict nonaxis fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var image = try TiffTestSource.image(a);
    try DecimalTiffTestSource.dimensions(a, &image, "2420", "3000");
    try tiffPageAxes(a, image, 2420, 3000, true);
    try std.testing.expectError(invalid, tiffPageAxes(a, image, 2420, 3000, false));
    for ([_][]const u8{ "", "0", "02420", "+2420", "-2420", " 2420", "2420 ", "2420\n", "2420.0", "2.42e3", "٢٤٢٠", "4294967296", "999999999999999999", "2419" }) |text| {
        try DecimalTiffTestSource.dimensions(a, &image, text, "3000");
        try std.testing.expectError(invalid, tiffPageAxes(a, image, 2420, 3000, true));
    }
    try DecimalTiffTestSource.dimensions(a, &image, "4294967295", "3000");
    try tiffPageAxes(a, image, std.math.maxInt(u32), 3000, true);
    for (0..6) |mode| {
        var changed = try TiffTestSource.image(a);
        try DecimalTiffTestSource.dimensions(a, &changed, "2420", "3000");
        const metadata = changed.object.getPtr("metadata").?;
        const pages = try TiffTestSource.named(metadata, "page_data");
        const page = pages.array.items[0].object.getPtr("value").?;
        switch (mode) {
            0 => try changed.object.put(a, "pagecount", .{ .string = "1" }),
            1 => (try TiffTestSource.named(metadata, "page_count")).* = .{ .string = "1" },
            2 => (try TiffTestSource.named(page, "page")).* = .{ .string = "1" },
            3 => (try TiffTestSource.named(page, "width")).* = .{ .float = 2420.0 },
            4 => (try TiffTestSource.named(page, "height")).* = .{ .bool = true },
            5 => try page.array.append(page.array.items[0]),
            else => unreachable,
        }
        try std.testing.expectError(invalid, tiffPageAxes(a, changed, 2420, 3000, true));
    }
    // The unversioned occurrence format keeps its original integer-only proof.
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-sizing/eo-namespace-registry.tsv")); defer ns.deinit();
    const occurrence_projection = @embedFile("testdata/figure-sizing/eo-figure-sizing.json");
    var original = try Registry.init(a, occurrence_projection, TiffTestSource.raw, TiffTestSource.raw, &ns, accepted_core, generator_sha256);
    defer original.deinit();
    var occurrence_raw = try std.json.parseFromSliceLeaky(Value, a, TiffTestSource.raw, .{ .allocate = .alloc_always });
    var changed_tiff = false;
    for (occurrence_raw.object.getPtr("query").?.object.getPtr("pages").?.array.items) |*page| {
        const info = &page.object.getPtr("imageinfo").?.array.items[0];
        if (!equal(try string(info.*, "mime"), "image/tiff")) continue;
        try DecimalTiffTestSource.dimensions(a, info, "2420", "3000");
        changed_tiff = true;
    }
    try std.testing.expect(changed_tiff);
    const raw_bytes = try std.json.Stringify.valueAlloc(a, occurrence_raw, .{});
    var projection = try std.json.parseFromSliceLeaky(Value, a, occurrence_projection, .{ .allocate = .alloc_always });
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw_bytes, &hash, .{});
    const digest = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
    try projection.object.put(a, "raw_sha256", .{ .string = digest });
    try projection.object.getPtr("source_profile").?.object.put(a, "site_raw_sha256", .{ .string = digest });
    try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(a, projection, .{}), raw_bytes, raw_bytes, &ns, accepted_core, generator_sha256));
    const Check = struct {
        fn run(allocator: A, value: Value) !void { try tiffPageAxes(allocator, value, std.math.maxInt(u32), 3000, true); }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{image});
}

test "TIFF v4 decimal replay keeps legacy unsupported facts and authenticates aggregate and stream promotions" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_]bool{ false, true }) |companion| {
        const original = try DecimalTiffTestSource.make(temp, &ns, companion, "2420");
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, original.projection, .{});
        const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{});
        var fact = doc.records[0];
        for ([_]?[]const u8{ null, replay_contract, replay_contract_v2, replay_contract_v3, replay_contract_v4 }) |selected| {
            const eligible = if (selected) |contract| equal(contract, replay_contract_v4) else false;
            fact.state = if (eligible) .eligible else .unsupported; doc.records = &.{fact};
            for ([_]bool{ false, true }) |streamed| {
                const input = try ResponseEpochTestSource.seal(temp, doc, source.batches, TestSource.site, streamed, selected);
                var registry = if (streamed) try StreamTestSource.init(a, input, &ns, 17)
                    else try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256);
                defer registry.deinit();
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, if (eligible) .requested_fit else null),
                    try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 200, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null),
                    try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 2421, null));
                var wrong = fact; wrong.state = if (eligible) .unsupported else .eligible;
                var bad_doc = doc; bad_doc.records = &.{wrong};
                const bad = try ResponseEpochTestSource.seal(temp, bad_doc, source.batches, TestSource.site, streamed, selected);
                if (streamed) try std.testing.expectError(invalid, StreamTestSource.init(a, bad, &ns, 17))
                else try std.testing.expectError(invalid, Registry.init(a, bad.projection, bad.raw, bad.site, &ns, accepted_core, generator_sha256));
            }
        }
        const malformed = try DecimalTiffTestSource.make(temp, &ns, companion, "+2420");
        const malformed_source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, malformed.raw, .{});
        fact.state = .eligible; doc.records = &.{fact};
        for ([_]bool{ false, true }) |streamed| {
            const bad = try ResponseEpochTestSource.seal(temp, doc, malformed_source.batches, TestSource.site, streamed, replay_contract_v4);
            if (streamed) try std.testing.expectError(invalid, StreamTestSource.init(a, bad, &ns, 17))
            else try std.testing.expectError(invalid, Registry.init(a, bad.projection, bad.raw, bad.site, &ns, accepted_core, generator_sha256));
        }
    }
}


test "explicit missing file facts remain distinct from absent and eligible sizing" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var inputs = std.heap.ArenaAllocator.init(a);
    var input_live = true; defer if (input_live) inputs.deinit();
    const scratch = inputs.allocator();
    const input = try FileTestSource.make(scratch, &ns, false);
    var eligible = try Registry.init(a, input.projection, input.raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer eligible.deinit();
    try std.testing.expect(!try Registry.isMissingFile(&eligible, a, TestSource.file));
    try std.testing.expect(!try Registry.isMissingFile(&eligible, a, "Unobserved.png"));
    try std.testing.expect(!try Registry.isMissingFile(null, a, TestSource.file));
    const original = try std.json.parseFromSliceLeaky(RawFileBatches, scratch, input.raw, .{ .allocate = .alloc_always });
    var response = try std.json.parseFromSliceLeaky(Value, scratch, original.batches[0].response, .{ .allocate = .alloc_always });
    const pages = try std.json.Stringify.valueAlloc(scratch, .{.{ .title = TestSource.file, .ns = 6, .imagerepository = "", .missing = true }}, .{});
    try response.object.getPtr("query").?.object.put(scratch, "pages", try std.json.parseFromSliceLeaky(Value, scratch, pages, .{}));
    const batches = [_]RawFileBatch{.{ .requests = &.{TestSource.file}, .response = try std.json.Stringify.valueAlloc(scratch, response, .{}) }};
    const raw = try std.json.Stringify.valueAlloc(scratch, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &batches }, .{});
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
    const records = [_]FileFact{.{ .requested_file = TestSource.file, .canonical_file = TestSource.file,
        .state = .missing, .batch = 0, .file_sha1 = "", .file_timestamp = "", .original_width = 0, .original_height = 0, .mime = "", .mediatype = "" }};
    var doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, input.projection, .{});
    const digest = std.fmt.bytesToHex(hash, .lower);
    doc.records = &records; doc.raw_sha256 = &digest;
    const projection = try std.json.Stringify.valueAlloc(scratch, doc, .{});
    var missing = try Registry.init(a, projection, raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer missing.deinit();
    for (0..2) |case| {
        var without_flag = try std.json.parseFromSliceLeaky(Value, scratch, batches[0].response, .{ .allocate = .alloc_always });
        const response_page = &without_flag.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        if (case == 0) {
            _ = response_page.object.swapRemove("missing");
        } else {
            try response_page.object.put(scratch, "missing", .{ .bool = false });
        }
        const changed_batches = [_]RawFileBatch{.{ .requests = &.{TestSource.file}, .response = try std.json.Stringify.valueAlloc(scratch, without_flag, .{}) }};
        const changed_raw = try std.json.Stringify.valueAlloc(scratch, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &changed_batches }, .{});
        var changed_hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(changed_raw, &changed_hash, .{});
        const changed_digest = std.fmt.bytesToHex(changed_hash, .lower);
        var changed_doc = doc; changed_doc.raw_sha256 = &changed_digest;
        var no_authority = try Registry.init(a, try std.json.Stringify.valueAlloc(scratch, changed_doc, .{}), changed_raw, TestSource.site, &ns, accepted_core, generator_sha256);
        defer no_authority.deinit();
        try std.testing.expect(!try Registry.isMissingFile(&no_authority, a, TestSource.file));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&no_authority, a, TestSource.file, .thumbnail, 180, null));
    }
    inputs.deinit(); input_live = false;
    try std.testing.expect(try Registry.isMissingFile(&missing, a, TestSource.file));
    try std.testing.expect(!try Registry.isMissingFile(&missing, a, "Unobserved.png"));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&missing, a, TestSource.file, .thumbnail, 180, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&missing, a, TestSource.file, .thumbnail, 250, null));
}

test "legacy sizing and unknown registry never grant explicit missing content" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var scratch = std.heap.ArenaAllocator.init(a); defer scratch.deinit();
    const empty = try FileTestSource.make(scratch.allocator(), &ns, true);
    var registry = try Registry.init(a, empty.projection, empty.raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    try std.testing.expect(!try Registry.isMissingFile(&registry, a, TestSource.file));
    registry.file_authority = false;
    // A populated private map still cannot turn a legacy sizing context into
    // independently authenticated file-state authority.
    try registry.missing_files.put(registry.arena.allocator(), TestSource.file, {});
    try std.testing.expect(!try Registry.isMissingFile(&registry, a, TestSource.file));
    try std.testing.expect(!try Registry.isMissingFile(&registry, a, "[[invalid]]"));
}


test "unsupported file facts do not become missing media authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const scratch = arena.allocator();
    const input = try FileTestSource.make(scratch, &ns, false);
    const original = try std.json.parseFromSliceLeaky(RawFileBatches, scratch, input.raw, .{ .allocate = .alloc_always });
    var response = try std.json.parseFromSliceLeaky(Value, scratch, original.batches[0].response, .{ .allocate = .alloc_always });
    const info = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
    try info.object.put(scratch, "mime", .{ .string = "image/webp" });
    try info.object.put(scratch, "mediatype", .{ .string = "BITMAP" });
    const batches = [_]RawFileBatch{.{ .requests = &.{TestSource.file}, .response = try std.json.Stringify.valueAlloc(scratch, response, .{}) }};
    const raw = try std.json.Stringify.valueAlloc(scratch, RawFileBatches{ .schema = "wikidict.figure-sizing-raw-batches.v1", .batches = &batches }, .{});
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
    var doc = try std.json.parseFromSliceLeaky(FilesDocument, scratch, input.projection, .{ .allocate = .alloc_always });
    var fact = doc.records[0]; fact.state = .unsupported; fact.mime = "image/webp"; fact.mediatype = "BITMAP";
    const records = [_]FileFact{fact}; const digest = std.fmt.bytesToHex(hash, .lower);
    doc.records = &records; doc.raw_sha256 = &digest;
    var registry = try Registry.init(a, try std.json.Stringify.valueAlloc(scratch, doc, .{}), raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    try std.testing.expect(!try Registry.isMissingFile(&registry, a, TestSource.file));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 180, null));
    // Projection tampering cannot turn the same present response into a miss.
    fact.state = .missing;
    const forged = [_]FileFact{fact}; doc.records = &forged;
    try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(scratch, doc, .{}), raw, TestSource.site, &ns, accepted_core, generator_sha256));
}

const DefaultTiffPageTestSource = struct {
    const actual = @embedFile("testdata/sr-tallrik-default-page/info.json");
    fn twoPages(a: A, image: *Value) !void {
        try image.object.put(a, "pagecount", .{ .integer = 2 });
        const metadata = image.object.getPtr("metadata").?;
        (try TiffTestSource.named(metadata, "page_count")).* = .{ .integer = 2 };
        (try TiffTestSource.named(metadata, "last_page")).* = .{ .integer = 2 };
        const pages = try TiffTestSource.named(metadata, "page_data");
        const bytes = try std.json.Stringify.valueAlloc(a, pages.array.items[0], .{});
        var second = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        try second.object.put(a, "name", .{ .integer = 2 });
        const fields = second.object.getPtr("value").?;
        (try TiffTestSource.named(fields, "page")).* = .{ .integer = 2 };
        (try TiffTestSource.named(fields, "width")).* = .{ .integer = 123 };
        try pages.array.append(second);
    }
};

test "TIFF default first page validates the complete retained tallrik page inventory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const actual = try std.json.parseFromSliceLeaky(Value, a, DefaultTiffPageTestSource.actual, .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("753d28feb48496362ce2eaf285c85cba5b51f0f5", try string(actual, "sha1"));
    try tiffDefaultPageAxes(a, actual, 5616, 3744);
    try std.testing.expectError(invalid, tiffPageAxes(a, actual, 5616, 3744, true));
    for (0..10) |mode| {
        var changed = try std.json.parseFromSliceLeaky(Value, a, DefaultTiffPageTestSource.actual, .{ .allocate = .alloc_always });
        const metadata = changed.object.getPtr("metadata").?;
        const pages = try TiffTestSource.named(metadata, "page_data");
        const first = pages.array.items[0].object.getPtr("value").?;
        const second = pages.array.items[1].object.getPtr("value").?;
        switch (mode) {
            0 => try changed.object.put(a, "pagecount", .{ .string = "2" }),
            1 => (try TiffTestSource.named(metadata, "page_count")).* = .{ .integer = 1 },
            2 => (try TiffTestSource.named(metadata, "first_page")).* = .{ .integer = 2 },
            3 => (try TiffTestSource.named(metadata, "last_page")).* = .{ .integer = 3 },
            4 => try pages.array.items[1].object.put(a, "name", .{ .integer = 1 }),
            5 => pages.array.items.len = 1,
            6 => (try TiffTestSource.named(second, "page")).* = .{ .integer = 1 },
            7 => (try TiffTestSource.named(first, "width")).* = .{ .integer = 5615 },
            8 => (try TiffTestSource.named(second, "height")).* = .{ .integer = 0 },
            9 => (try TiffTestSource.named(metadata, "TIFF_METADATA_VERSION")).* = .{ .string = "1.3" },
            else => unreachable,
        }
        try std.testing.expectError(invalid, tiffDefaultPageAxes(a, changed, 5616, 3744));
    }
}

test "TIFF default page replay never grants ordinary sizing and preserves old contracts" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const original = try TiffCompanionTestSource.make(temp, &ns, false);
    var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, original.projection, .{});
    const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{ .allocate = .alloc_always });
    const batches = try temp.dupe(RawFileBatch, source.batches);
    var response = try std.json.parseFromSliceLeaky(Value, temp, batches[0].response, .{ .allocate = .alloc_always });
    const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
    try DefaultTiffPageTestSource.twoPages(temp, image);
    batches[0].response = try std.json.Stringify.valueAlloc(temp, response, .{});
    var fact = doc.records[0];
    for ([_]?[]const u8{ null, replay_contract, replay_contract_v2, replay_contract_v3, replay_contract_v4, replay_contract_v6 }) |selected| {
        const admitted = if (selected) |contract| equal(contract, replay_contract_v6) else false;
        fact.state = if (admitted) .tiff_default_page else .unsupported; doc.records = &.{fact};
        for ([_]bool{ false, true }) |streamed| {
            const input = try ResponseEpochTestSource.seal(temp, doc, batches, TestSource.site, streamed, selected);
            var registry = if (streamed) try StreamTestSource.init(a, input, &ns, 17)
                else try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256);
            defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, fact.canonical_file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, if (admitted) .requested_fit else null), try Registry.resolveDefaultTiffPage(&registry, a, fact.canonical_file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveDefaultTiffPage(&registry, a, fact.canonical_file, .thumbnail, fact.original_width + 1, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveDefaultTiffPage(&registry, a, fact.canonical_file, .thumbnail, 250, 100));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveDefaultTiffPage(&registry, a, fact.canonical_file, .framed, 250, null));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, fact.canonical_file, .thumbnail));
            if (admitted) {
                // Isolate the handler's request limit from the independent original-width bound.
                var wide_record = registry.records[0]; wide_record.original_width = 65536;
                var wide_registry = registry; wide_registry.records = &.{wide_record};
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolveDefaultTiffPage(&wide_registry, a, fact.canonical_file, .thumbnail, 65535, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveDefaultTiffPage(&wide_registry, a, fact.canonical_file, .thumbnail, 65536, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&wide_registry, a, fact.canonical_file, .thumbnail, 65535, null));
            }
            var wrong = fact; wrong.state = .eligible;
            var false_doc = doc; false_doc.records = &.{wrong};
            const forged = try ResponseEpochTestSource.seal(temp, false_doc, batches, TestSource.site, streamed, selected);
            if (streamed) try std.testing.expectError(invalid, StreamTestSource.init(a, forged, &ns, 17))
            else try std.testing.expectError(invalid, Registry.init(a, forged.projection, forged.raw, forged.site, &ns, accepted_core, generator_sha256));
        }
    }
}


const LatestRegistrationTestSource = struct {
    fn response(a: A, bytes: []const u8) ![]const u8 {
        var value = try std.json.parseFromSliceLeaky(Value, a,
            try RegistrationEpochTestSource.response(a, bytes, registration_core), .{ .allocate = .alloc_always });
        try value.object.getPtr("query").?.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = latest_registration_core });
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
    fn make(a: A, ns: *const namespaces.Registry, latest_anchor: bool, streamed: bool, contract_value: ?[]const u8) !ObservedSvgTestSource.Fixture {
        const old = try ResponseEpochTestSource.make(a, ns, &.{ current_core, current_core }, current_core, false, replay_contract_v3);
        const registered = try RegistrationEpochTestSource.rebind(a, ns, old,
            if (latest_anchor) registration_core else current_core, &.{ current_core, registration_core }, false, replay_contract_v3);
        var doc = try RegistrationEpochTestSource.document(a, registered.projection);
        if (latest_anchor) doc.core_revision = latest_registration_core;
        const site = if (latest_anchor) try response(a, registered.site) else registered.site;
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(site, &hash, .{});
        try doc.source_profile.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        const facts = try a.dupe(FileFact, doc.records); doc.records = facts;
        facts[1].state = .missing;
        facts[1].file_sha1 = ""; facts[1].file_timestamp = "";
        facts[1].original_width = 0; facts[1].original_height = 0;
        facts[1].mime = ""; facts[1].mediatype = "";
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, a, registered.raw, .{ .allocate = .alloc_always });
        const batches = try a.dupe(RawFileBatch, raw.batches);
        var value = try std.json.parseFromSliceLeaky(Value, a, try response(a, batches[1].response), .{ .allocate = .alloc_always });
        const page = &value.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        _ = page.object.swapRemove("imageinfo");
        try page.object.put(a, "imagerepository", .{ .string = "" });
        try page.object.put(a, "missing", .{ .bool = true });
        batches[1].response = try std.json.Stringify.valueAlloc(a, value, .{});
        return ResponseEpochTestSource.seal(a, doc, batches, site, streamed, contract_value);
    }
};

test "latest registered media epoch preserves mixed positive and explicit missing facts" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_]bool{ false, true }) |latest_anchor| {
        const plain = try LatestRegistrationTestSource.make(temp, &ns, latest_anchor, false, replay_contract_v3);
        const stream = try LatestRegistrationTestSource.make(temp, &ns, latest_anchor, true, replay_contract_v3);
        try ResponseEpochTestSource.compatibility(a, stream, &ns);
        var aggregate = try ResponseEpochTestSource.init(a, plain, &ns, false, false); defer aggregate.deinit();
        var streamed = try ResponseEpochTestSource.init(a, stream, &ns, true, false); defer streamed.deinit();
        try std.testing.expectEqualDeep(aggregate.records, streamed.records);
        try std.testing.expectEqual(@as(usize, 1), aggregate.records.len);
        for ([_]*Registry{ &aggregate, &streamed }) |registry| {
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(registry, a, "Sary:Epoch-0.jpg", .thumbnail));
            try std.testing.expect(try Registry.isMissingFile(registry, a, "Sary:Epoch-1.jpg"));
            try std.testing.expect(!(try Registry.isMissingFile(registry, a, "Sary:Epoch-0.jpg")));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(registry, a, "Sary:Epoch-1.jpg", .thumbnail));
        }
    }
}

test "latest registered media epoch refuses legacy mismatched registration context and HTML authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_]?[]const u8{ null, replay_contract, replay_contract_v2 }) |selected| {
        for ([_]bool{ false, true }) |streamed| {
            const bad = try LatestRegistrationTestSource.make(temp, &ns, true, streamed, selected);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
    try std.testing.expect(!acceptedCore(latest_registration_core));
    const original = try LatestRegistrationTestSource.make(temp, &ns, true, false, replay_contract_v3);
    for (0..7) |mode| {
        var doc = try RegistrationEpochTestSource.document(temp, original.projection);
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{ .allocate = .alloc_always });
        const batches = try temp.dupe(RawFileBatch, raw.batches);
        var value = try std.json.parseFromSliceLeaky(Value, temp, batches[1].response, .{ .allocate = .alloc_always });
        const query = value.object.getPtr("query").?;
        if (mode == 0) try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = "0000000000000000000000000000000000000000" });
        if (mode == 1) {
            for (query.object.getPtr("extensions").?.array.items) |*extension| {
                if (equal(try string(extension.*, "name"), "TimedMediaHandler"))
                    try extension.object.put(temp, "vcs-version", .{ .string = "2d3ee29044041c34a456981b50ad53e87bc12c6a" });
            }
        }
        if (mode == 2) try query.object.getPtr("general").?.object.put(temp, "lang", .{ .string = "en" });
        if (mode == 3) {
            const extensions = query.object.getPtr("extensions").?;
            try extensions.array.append(extensions.array.items[0]);
        }
        if (mode == 4) try query.object.getPtr("pages").?.array.items[0].object.put(temp, "imagerepository", .{ .string = "shared" });
        if (mode == 5) try doc.source_profile.object.getPtr("media_extensions").?.object.put(temp, "TimedMediaHandler", .{ .string = "2d3ee29044041c34a456981b50ad53e87bc12c6a" });
        if (mode == 6) try doc.source_profile.object.put(temp, "kind", .{ .string = "wikimedia-imagehandler-v3" });
        batches[1].response = try std.json.Stringify.valueAlloc(temp, value, .{});
        for ([_]bool{ false, true }) |streamed| {
            const bad = try ResponseEpochTestSource.seal(temp, doc, batches, original.site, streamed, replay_contract_v3);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
    const height = try SvgHeightTestSource.make(temp, &ns);
    const registered = try RegistrationEpochTestSource.rebind(temp, &ns, height, current_core, &.{ current_core, registration_core }, false, replay_contract_v3);
    const doc = try RegistrationEpochTestSource.document(temp, registered.projection);
    const raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, registered.raw, .{ .allocate = .alloc_always });
    const batches = try temp.dupe(RawFileBatch, raw.batches);
    batches[1].response = try LatestRegistrationTestSource.response(temp, batches[1].response);
    for ([_]bool{ false, true }) |streamed| {
        const bad = try ResponseEpochTestSource.seal(temp, doc, batches, registered.site, streamed, replay_contract_v3);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
    }
}

const Wmf4EpochTestSource = struct {
    // The d191 source registers only the four revisions captured by the ET replay.
    // Earlier epochs keep their original complete set in this compatibility test.
    fn revision(core: []const u8, index: usize) []const u8 {
        return if (equal(core, d191_core)) mediaVariant(core).?[index] else wmf4_media_extensions[index][1];
    }
    fn response(a: A, bytes: []const u8, core: []const u8) ![]const u8 {
        var value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        const query = value.object.getPtr("query").?;
        try query.object.getPtr("general").?.object.put(a, "git-hash", .{ .string = core });
        for (query.object.getPtr("extensions").?.array.items) |*extension| {
            for (wmf4_media_extensions, 0..) |pair, i| if (equal(try string(extension.*, "name"), pair[0])) {
                try extension.object.put(a, "vcs-version", .{ .string = revision(core, i) });
            };
        }
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
    fn rebind(a: A, input: ObservedSvgTestSource.Fixture, new_anchor: bool, streamed: bool, selected: ?[]const u8, core: []const u8) !ObservedSvgTestSource.Fixture {
        var doc = try RegistrationEpochTestSource.document(a, input.projection);
        const site = if (new_anchor) try response(a, input.site, core) else input.site;
        if (new_anchor) {
            doc.core_revision = core;
            for (wmf4_media_extensions, 0..) |pair, i| try doc.source_profile.object.getPtr("media_extensions").?.object.put(a, pair[0], .{ .string = revision(core, i) });
            var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(site, &hash, .{});
            try doc.source_profile.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        }
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{ .allocate = .alloc_always });
        const batches = try a.dupe(RawFileBatch, raw.batches);
        batches[batches.len - 1].response = try response(a, batches[batches.len - 1].response, core);
        return ResponseEpochTestSource.seal(a, doc, batches, site, streamed, selected);
    }
    fn width(a: A, ns: *const namespaces.Registry, new_anchor: bool, streamed: bool, selected: ?[]const u8, core: []const u8) !ObservedSvgTestSource.Fixture {
        const original = try ObservedSvgTestSource.make(a, ns, 0);
        const registered = try RegistrationEpochTestSource.rebind(a, ns, original, current_core,
            &.{ current_core, current_core }, false, replay_contract_v3);
        return rebind(a, registered, new_anchor, streamed, selected, core);
    }
};

test "wmf4 registered SVG raster width preserves old model mixed epochs and streamed proof" {
    inline for (wmf4_cores) |core| {
        const a = std.testing.allocator;
        var ns = try TestSource.namespace(a); defer ns.deinit();
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
        for ([_]bool{ false, true }) |new_anchor| {
            const plain = try Wmf4EpochTestSource.width(temp, &ns, new_anchor, false, replay_contract_v3, core);
            const stream = try Wmf4EpochTestSource.width(temp, &ns, new_anchor, true, replay_contract_v3, core);
            try ResponseEpochTestSource.compatibility(a, stream, &ns);
            var aggregate = try ResponseEpochTestSource.init(a, plain, &ns, false, false); defer aggregate.deinit();
            var streamed = try ResponseEpochTestSource.init(a, stream, &ns, true, false); defer streamed.deinit();
            try std.testing.expectEqualDeep(aggregate.records, streamed.records);
            for ([_]*Registry{ &aggregate, &streamed }) |registry| {
                // The observed raster keeps its exact evidence width. It does
                // not become a bitmap cap on later logical SVG widths.
                try std.testing.expectEqual(@as(usize, 1), registry.records.len);
                const record = registry.records[0];
                try std.testing.expectEqualStrings(TestSource.file, record.canonical_file);
                try std.testing.expectEqualStrings("file-svg-observed-thumbnail-width", record.proof_kind);
                try std.testing.expectEqual(@as(u32, 250), record.width_px);
                try std.testing.expectEqual(@as(u32, 103), record.original_width);
                try std.testing.expectEqual(@as(u32, 94), record.original_height);
                try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(registry, a, TestSource.file, .thumbnail));
                for ([_]u32{ 250, 251 }) |width|
                    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
                        try Registry.resolve(registry, a, TestSource.file, .thumbnail, width, null));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null),
                    try Registry.resolve(registry, a, TestSource.file, .thumbnail, 250, 228));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null),
                    try Registry.resolve(registry, a, TestSource.file, .thumbnail, 0, null));
            }
        }
        // The changed WebP encoder is deliberately outside this retained V4 model.
        const old = try ResponseEpochTestSource.make(temp, &ns, &.{current_core}, current_core, false, replay_contract_v3);
        const current = try Wmf4EpochTestSource.rebind(temp, old, true, false, replay_contract_v3, core);
        for ([_][2][]const u8{ .{ "image/webp", "BITMAP" }, .{ "audio/ogg", "AUDIO" } }) |pair| {
            var doc = try RegistrationEpochTestSource.document(temp, current.projection);
            const raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, current.raw, .{ .allocate = .alloc_always });
            const batches = try temp.dupe(RawFileBatch, raw.batches);
            var response = try std.json.parseFromSliceLeaky(Value, temp, batches[0].response, .{ .allocate = .alloc_always });
            const info = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
            try info.object.put(temp, "mime", .{ .string = pair[0] });
            try info.object.put(temp, "mediatype", .{ .string = pair[1] });
            batches[0].response = try std.json.Stringify.valueAlloc(temp, response, .{});
            const facts = try temp.dupe(FileFact, doc.records); doc.records = facts;
            facts[0].state = .unsupported; facts[0].mime = pair[0]; facts[0].mediatype = pair[1];
            for ([_]bool{ false, true }) |streamed| {
                const valid = try ResponseEpochTestSource.seal(temp, doc, batches, current.site, streamed, replay_contract_v3);
                var registry = try ResponseEpochTestSource.init(a, valid, &ns, streamed, false); defer registry.deinit();
                try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, facts[0].requested_file, .thumbnail));
                try std.testing.expect(!(try Registry.isMissingFile(&registry, a, facts[0].requested_file)));
                facts[0].state = .eligible;
                const forged = try ResponseEpochTestSource.seal(temp, doc, batches, current.site, streamed, replay_contract_v3);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, forged, &ns, streamed, false));
                facts[0].state = .unsupported;
            }
        }
    }
}

test "wmf4 media epoch refuses wrong registration legacy profiles and HTML height authority" {
    inline for (wmf4_cores) |core| {
        const a = std.testing.allocator;
        var ns = try TestSource.namespace(a); defer ns.deinit();
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
        try std.testing.expect(!acceptedCore(core));
        for ([_]?[]const u8{ null, replay_contract, replay_contract_v2 }) |selected| {
            for ([_]bool{ false, true }) |streamed| {
                const bad = try Wmf4EpochTestSource.width(temp, &ns, true, streamed, selected, core);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
            }
        }
        const original = try Wmf4EpochTestSource.width(temp, &ns, true, false, replay_contract_v3, core);
        for (0..14) |mode| {
            var doc = try RegistrationEpochTestSource.document(temp, original.projection);
            const raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{ .allocate = .alloc_always });
            const batches = try temp.dupe(RawFileBatch, raw.batches);
            var response = try std.json.parseFromSliceLeaky(Value, temp, batches[1].response, .{ .allocate = .alloc_always });
            const query = response.object.getPtr("query").?;
            if (mode < 4) {
                for (query.object.getPtr("extensions").?.array.items) |*extension| {
                    if (equal(try string(extension.*, "name"), media_extensions[mode][0]))
                        try extension.object.put(temp, "vcs-version", .{ .string = media_extensions[mode][1] });
                }
            }
            if (mode == 4) try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = current_core });
            if (mode == 5) try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = "0000000000000000000000000000000000000000" });
            if (mode == 6) try query.object.getPtr("general").?.object.put(temp, "lang", .{ .string = "en" });
            if (mode == 7) try query.object.getPtr("general").?.object.put(temp, "wikiid", .{ .string = "enwiktionary" });
            if (mode == 8) {
                const extensions = query.object.getPtr("extensions").?;
                try extensions.array.append(extensions.array.items[0]);
            }
            if (mode == 9) _ = query.object.getPtr("extensions").?.array.orderedRemove(0);
            if (mode == 10) try doc.source_profile.object.put(temp, "kind", .{ .string = "wikimedia-imagehandler-v3" });
            if (mode == 11) try doc.source_profile.object.put(temp, "kind", .{ .string = "wikimedia-imagehandler-v5" });
            if (mode == 12) try doc.source_profile.object.put(temp, "bitmap_handler_sha256", .{ .string = "0000000000000000000000000000000000000000000000000000000000000000" });
            if (mode == 13) try query.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0].object.put(temp, "sha1", .{ .string = "0000000000000000000000000000000000000000" });
            batches[1].response = try std.json.Stringify.valueAlloc(temp, response, .{});
            for ([_]bool{ false, true }) |streamed| {
                const bad = try ResponseEpochTestSource.seal(temp, doc, batches, original.site, streamed, replay_contract_v3);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
            }
        }
        const height = try SvgHeightTestSource.make(temp, &ns);
        const registered = try RegistrationEpochTestSource.rebind(temp, &ns, height, current_core,
            &.{ current_core, current_core }, false, replay_contract_v3);
        for ([_]bool{ false, true }) |streamed| {
            const bad = try Wmf4EpochTestSource.rebind(temp, registered, false, streamed, replay_contract_v3, core);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
}

test "retained peili TIFF first page has exact natural axes without singleton promotion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = @embedFile("testdata/th-peili-default-page/info.json");
    const actual = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("e7d13180d4c41c4be04563c24a85628ab60e570a", try string(actual, "sha1"));
    try std.testing.expectEqualStrings("2014-11-21T01:36:36Z", try string(actual, "timestamp"));
    try std.testing.expectEqualStrings("image/tiff", try string(actual, "mime"));
    try std.testing.expectEqual(@as(u32, 2), try positive(actual, "pagecount"));
    try tiffDefaultPageAxes(a, actual, 2414, 3570);
    try std.testing.expectError(invalid, tiffPageAxes(a, actual, 2414, 3570, false));
    try std.testing.expectError(invalid, tiffPageAxes(a, actual, 2414, 3570, true));
    // The observation supplies 190px. Neither that width nor its 281px height
    // may replace the authenticated natural first-page dimensions.
    try std.testing.expectError(invalid, tiffDefaultPageAxes(a, actual, 190, 281));
    try std.testing.expectError(invalid, tiffDefaultPageAxes(a, actual, 3570, 2414));
    var changed = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    const metadata = changed.object.getPtr("metadata").?;
    const pages = try TiffTestSource.named(metadata, "page_data");
    const first = pages.array.items[0].object.getPtr("value").?;
    const second = pages.array.items[1].object.getPtr("value").?;
    (try TiffTestSource.named(second, "width")).* = .{ .integer = 123 };
    (try TiffTestSource.named(second, "height")).* = .{ .integer = 456 };
    try tiffDefaultPageAxes(a, changed, 2414, 3570);
    (try TiffTestSource.named(first, "width")).* = .{ .integer = 123 };
    try std.testing.expectError(invalid, tiffDefaultPageAxes(a, changed, 2414, 3570));
}

test "bare raster frame policy requires authenticated unscaled file authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const Case = struct { mime: []const u8, metadata: []const u8 = "[]", admitted: bool };
    for ([_]Case{
        .{ .mime = "image/png", .admitted = true },
        .{ .mime = "image/gif", .admitted = true },
        .{ .mime = "image/jpeg", .metadata = "[{\"name\":\"Orientation\",\"value\":1}]", .admitted = true },
        .{ .mime = "image/jpeg", .admitted = false },
        .{ .mime = "image/jpeg", .metadata = "[{\"name\":\"Orientation\",\"value\":6}]", .admitted = false },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
        const input = try GifGeometryTestSource.make(arena.allocator(), &ns, .{ .mime = case.mime, .metadata = case.metadata, .width = 300, .height = 153 });
        var json_registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer json_registry.deinit();
        var streamed = try StreamTestSource.init(a, try StreamTestSource.convert(arena.allocator(), input), &ns, 11); defer streamed.deinit();
        arena.deinit(); live = false;
        try std.testing.expectEqualDeep(json_registry.records, streamed.records);
        for ([_]*Registry{ &json_registry, &streamed }) |registry| {
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, if (case.admitted) .intrinsic else null), try Registry.resolve(registry, a, TestSource.file, .framed, null, null));
            try std.testing.expectEqual(@as(u32, 300), registry.records[0].original_width);
            try std.testing.expectEqual(@as(u32, 153), registry.records[0].original_height);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(registry, a, TestSource.file, .thumbnail, 150, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .thumbnail, null, null));
            for ([_][2]?u32{ .{ 0, null }, .{ 150, null }, .{ null, 0 }, .{ null, 153 }, .{ 300, 153 } }) |axes|
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .framed, axes[0], axes[1]));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, "Missing.png", .framed, null, null));
            registry.file_authority = false;
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .framed, null, null));
            registry.file_authority = true;
            registry.height_bound_records = &.{};
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .framed, null, null));
        }
    }
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const svg = try FileTestSource.make(arena.allocator(), &ns, false);
    var vector = try Registry.init(a, svg.projection, svg.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer vector.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .intrinsic), try Registry.resolve(&vector, a, TestSource.file, .framed, null, null));
    const empty = try FileTestSource.make(arena.allocator(), &ns, true);
    var absent = try Registry.init(a, empty.projection, empty.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer absent.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&absent, a, TestSource.file, .framed, null, null));
}

test "normal bare raster frame retains caption geometry actions media and complete codec" {
    const Shape = struct {
        fn spansText(a: A, out: *std.ArrayList(u8), spans: anytype) !void {
            for (spans) |span| {
                try std.testing.expect(span.image == null);
                try out.appendSlice(a, span.text);
                if (comptime @hasField(@TypeOf(span), "trail")) try out.appendSlice(a, span.trail);
            }
        }
        fn check(a: A, blocks: anytype, file: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 1), blocks.len);
            try std.testing.expect(blocks[0].kind == .paragraph and blocks[0].table == null and blocks[0].figure == null);
            const parts = blocks[0].flow orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(usize, 2), parts.len);
            try std.testing.expect(parts[0].kind == .figure and parts[1].kind == .@"inline");
            const figure = parts[0].figure orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(types.FigureFormat.framed, figure.format);
            try std.testing.expectEqual(types.FigureSizingPolicy.intrinsic, figure.content.image.sizing);
            const span = figure.content.image.span;
            const image = span.image orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(file, image.file);
            try std.testing.expect(image.width_px == null and image.height_px == null and !image.border);
            try std.testing.expect(span.kind == .link);
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "File:{s}", .{file}), span.target);
            try std.testing.expectEqual(types.FigurePlacement.float_right, figure.placement);
            try std.testing.expectEqual(types.FigureClear.right, figure.clear);
            try std.testing.expect(figure.frame_border.kind == .solid and figure.image_border.kind == .solid);
            try std.testing.expectEqual(@as(f32, 1), figure.frame_border.width.?.value);
            try std.testing.expectEqual(types.StyleLengthUnit.px, figure.frame_border.width.?.unit);
            try std.testing.expectEqual(@as(f32, 3), figure.image_insets.top.value);
            try std.testing.expectEqual(@as(f32, 6), figure.caption_padding.bottom.value);
            try std.testing.expectEqual(@as(?types.CellTextAlign, .left), figure.caption_text_align);
            var caption: std.ArrayList(u8) = .empty; defer caption.deinit(a);
            if (figure.caption_blocks) |children| {
                for (children) |child| {
                    try std.testing.expect(child.kind == .paragraph and child.table == null and child.figure == null);
                    try spansText(a, &caption, child.spans);
                    if (child.flow) |flow| for (flow) |part| {
                        try std.testing.expect(part.kind == .@"inline");
                        try spansText(a, &caption, part.spans);
                    };
                }
            } else try spansText(a, &caption, figure.caption);
            try std.testing.expectEqualStrings("Dera sor Amerîkaya Navîn e.", caption.items);
            var following: std.ArrayList(u8) = .empty; defer following.deinit(a);
            try spansText(a, &following, parts[1].spans);
            try std.testing.expectEqualStrings(" After next", following.items);
            var links: usize = 0;
            for (parts[1].spans) |value| if (value.target.len != 0) {
                links += 1;
                try std.testing.expect(value.kind == .link);
                try std.testing.expectEqualStrings("Next", value.target);
                try std.testing.expectEqualStrings("next", value.text);
            };
            try std.testing.expectEqual(@as(usize, 1), links);
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source_arena = std.heap.ArenaAllocator.init(a); var source_live = true; defer if (source_live) source_arena.deinit();
    const input = try GifGeometryTestSource.make(source_arena.allocator(), &ns, .{ .mime = "image/png", .width = 300, .height = 153 });
    var registry = try StreamTestSource.init(a, try StreamTestSource.convert(source_arena.allocator(), input), &ns, 13); defer registry.deinit();
    source_arena.deinit(); source_live = false;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var text_profile = try encoder.table_style_profile.parseAlloc(temp, ""); defer text_profile.deinit();
    const compiler = encoder.presentation_compile;
    var renderer: compiler.Renderer = .{ .a = temp, .context = .{ .namespace_catalog = &ns, .table_styles = &text_profile, .figure_sizing = .{ .ctx = &registry, .resolve_fn = Registry.resolve } } };
    const source = try std.fmt.allocPrint(temp, "[[{s}|frame|Dera sor Amerîkaya Navîn e.]]\nAfter [[Next|next]]", .{TestSource.file});
    const blocks = try renderer.renderBody(source);
    const file = ns.ofTitle(TestSource.file).text;
    try Shape.check(temp, blocks, file);
    const Section = struct { level: u8 = 2, title: []const u8 = "English", blocks: []const compiler.Block };
    const sections = [_]Section{.{ .blocks = blocks }};
    const bytes = try encoder.presentation_codec.encodeBuildAlloc(temp, &[_]compiler.Span{}, &sections, types.Layout{}, try renderer.finishReferences(), renderer.media.items);
    const stored = try encoder.presentation_codec.decodeAlloc(temp, bytes, "frame", .language, .{ .code = "en", .heading = "English" });
    try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(temp, stored));
    try std.testing.expectEqual(@as(usize, 1), stored.entry.sections.len);
    try Shape.check(temp, stored.entry.sections[0].blocks, file);
    try std.testing.expectEqual(@as(usize, 1), stored.entry.media.len);
    try std.testing.expectEqualStrings(file, stored.entry.media[0].file);
    try std.testing.expect(stored.entry.media[0].kind == .image);
    try std.testing.expectEqualStrings("Dera sor Amerîkaya Navîn e.", stored.entry.media[0].caption);
    try std.testing.expectEqual(@as(usize, 0), stored.entry.references.len);
    for ([_][]const u8{ "frame|150px|caption", "frame|x153px|caption", "frame|300x153px|caption", "frame|upright|caption" }) |options| {
        var refused: compiler.Renderer = .{ .a = temp, .context = .{ .namespace_catalog = &ns, .table_styles = &text_profile, .figure_sizing = .{ .ctx = &registry, .resolve_fn = Registry.resolve } } };
        try std.testing.expectError(error.UncompiledPresentation, refused.renderBody(try std.fmt.allocPrint(temp, "[[{s}|{s}]]", .{TestSource.file, options})));
    }
}

const StaticPosterTestSource = struct {
    const file = "Sary:Model.stl";
    fn make(a: A, ns: *const namespaces.Registry, mode: usize) !ObservedSvgTestSource.Fixture {
        const original = try GifGeometryTestSource.make(a, ns, .{
            .v4 = mode != 1,
            .mime = "application/sla", .mediatype = "3D", .width = if (mode == 2) 5119 else 5120,
            .height = 2880, .state = .unsupported, .core = if (mode == 1) accepted_core else current_core,
        });
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, original.projection, .{ .allocate = .alloc_always });
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, a, original.raw, .{ .allocate = .alloc_always });
        const selected = if (mode == 3) "Sary:Model.png" else file;
        var response = try std.json.parseFromSliceLeaky(Value, a, raw.batches[0].response, .{ .allocate = .alloc_always });
        const page = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        try page.object.put(a, "title", .{ .string = selected });
        const image = &page.object.getPtr("imageinfo").?.array.items[0];
        try image.object.put(a, "canonicaltitle", .{ .string = selected });
        var fact = doc.records[0]; fact.requested_file = selected; fact.canonical_file = selected;
        if (mode == 4) fact.file_sha1 = "0000000000000000000000000000000000000000";
        doc.records = try a.dupe(FileFact, &.{fact});
        const batches = [_]RawFileBatch{.{ .requests = &.{selected}, .response = try std.json.Stringify.valueAlloc(a, response, .{}) }};
        return SvgHeightTestSource.repack(a, doc, &batches, original.site);
    }
};

test "static STL poster proof preserves unsupported facts and owns source identity through both replay forms" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var input_arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) input_arena.deinit();
    const input = try StaticPosterTestSource.make(input_arena.allocator(), &ns, 0);
    const doc = try std.json.parseFromSliceLeaky(FilesDocument, input_arena.allocator(), input.projection, .{});
    try std.testing.expectEqual(FileState.unsupported, doc.records[0].state);
    var legacy = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    var streamed = try StreamTestSource.init(a, try StreamTestSource.convert(input_arena.allocator(), input), &ns, 17); defer streamed.deinit();
    const label = try input_arena.allocator().dupe(u8, "Mod\xc3\xa8le 3D");
    for ([_]*Registry{ &legacy, &streamed }) |registry| {
        try std.testing.expectEqual(@as(usize, 0), registry.records.len);
        try std.testing.expect((try Registry.resolveStaticPoster(registry, a, StaticPosterTestSource.file, .thumbnail, 250, null)) == null);
        try registry.bindStaticPosterLabel(label);
    }
    input_arena.deinit(); live = false;
    for ([_]*Registry{ &legacy, &streamed }) |registry| {
        try std.testing.expect((try Registry.resolve(registry, a, StaticPosterTestSource.file, .thumbnail, 250, null)) == null);
        const poster = (try Registry.resolveStaticPoster(registry, a, StaticPosterTestSource.file, .thumbnail, 250, null)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(types.StaticPosterPolicy.three_d_stl_v1, poster.policy);
        try std.testing.expectEqualStrings("Mod\xc3\xa8le 3D", poster.label);
        try std.testing.expectEqualStrings("44a4d04788825a486a53b417a469d95b98113018", poster.file_sha1);
        try std.testing.expectEqualStrings("2025-04-18T12:52:57Z", poster.file_timestamp);
        try std.testing.expect((try Registry.resolveStaticPoster(registry, a, StaticPosterTestSource.file, .framed, 250, null)) == null);
        try std.testing.expect((try Registry.resolveStaticPoster(registry, a, StaticPosterTestSource.file, .thumbnail, 250, 188)) == null);
        for ([_]?u32{ null, 0, 5121 }) |width| try std.testing.expect((try Registry.resolveStaticPoster(registry, a, StaticPosterTestSource.file, .thumbnail, width, null)) == null);
        try std.testing.expect((try Registry.resolveStaticPoster(registry, a, "Unknown.stl", .thumbnail, 250, null)) == null);
        try registry.bindStaticPosterLabel("");
        try std.testing.expectEqualStrings("", ((try Registry.resolveStaticPoster(registry, a, StaticPosterTestSource.file, .thumbnail, 250, null)) orelse return error.TestUnexpectedResult).label);
    }
}

test "static STL poster proof refuses unproved core geometry extension and altered raw identity" {
    const a = std.testing.allocator; var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for (1..5) |mode| {
        const input = try StaticPosterTestSource.make(temp, &ns, mode);
        if (mode == 4) {
            try std.testing.expectError(invalid, Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256));
            try std.testing.expectError(invalid, StreamTestSource.init(a, try StreamTestSource.convert(temp, input), &ns, 17));
            continue;
        }
        var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
        try registry.bindStaticPosterLabel("3D");
        const file = if (mode == 3) "Sary:Model.png" else StaticPosterTestSource.file;
        try std.testing.expect((try Registry.resolveStaticPoster(&registry, a, file, .thumbnail, 250, null)) == null);
        try std.testing.expectEqual(@as(usize, 0), registry.static_poster_files.count());
    }
}

test "static STL poster proof keeps allocation failures and copied label ownership explicit" {
    const Check = struct {
        fn run(a: A, input: StreamTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try StreamTestSource.initFreshScratch(a, input, ns, 17); defer registry.deinit();
            try registry.bindStaticPosterLabel("3D");
            _ = (try Registry.resolveStaticPoster(&registry, a, StaticPosterTestSource.file, .thumbnail, 250, null)) orelse return error.TestUnexpectedResult;
        }
    };
    const a = std.testing.allocator; var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try StreamTestSource.convert(arena.allocator(), try StaticPosterTestSource.make(arena.allocator(), &ns, 0));
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.run, .{input, &ns});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}


test "static STL poster message binding keeps explicit missing empty fallback order and source identity" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try StaticPosterTestSource.make(arena.allocator(), &ns, 0);
    var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
    const header = try std.fmt.allocPrint(a, "# wikidict-interface-messages-v1\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\n", .{ns.wiki, ns.dump_date, ns.content_language}); defer a.free(header);
    const fallback = try std.fmt.allocPrint(a, "# wikidict-language-fallbacks-v1\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\n# mode\tstrict\n{s}\tfr\ten\n", .{ns.wiki, ns.dump_date, ns.content_language, ns.content_language}); defer a.free(fallback);
    const cases = [_]struct { selected: []const u8, rest: []const u8, expected: []const u8 }{
        .{ .selected = "V\t3D", .rest = "", .expected = "3D" },
        .{ .selected = "V\t", .rest = "fr\t3d-badge-text\tV\tignored\n", .expected = "" },
        .{ .selected = "M", .rest = "fr\t3d-badge-text\tV\tmodèle 3D\nen\t3d-badge-text\tV\tlater\n", .expected = "modèle 3D" },
        .{ .selected = "M", .rest = "fr\t3d-badge-text\tM\nen\t3d-badge-text\tV\t3D\n", .expected = "3D" },
    };
    for (cases) |case| {
        const message = try std.fmt.allocPrint(a, "{s}{s}\t3d-badge-text\t{s}\n{s}", .{header, ns.content_language, case.selected, case.rest});
        try registry.bindStaticPosterMessages(a, message, fallback);
        a.free(message); // Published text is owned by Registry, not by the input buffer.
        try std.testing.expectEqualStrings(case.expected, registry.static_poster_label orelse return error.TestUnexpectedResult);
    }
    const missing = try std.fmt.allocPrint(a, "{s}{s}\t3d-badge-text\tM\nen\t3d-badge-text\tV\t3D\n", .{header, ns.content_language}); defer a.free(missing);
    try std.testing.expectError(error.InterfaceMessageSnapshotMissing, registry.bindStaticPosterMessages(a, missing, fallback));
    try std.testing.expect(registry.static_poster_label == null);
    for ([_][]const u8{ "{{PLURAL:$1|3D}}", "&amp;", "\\n", "<b>3D</b>", "$1", "x\t3D" }) |label| {
        const message = try std.fmt.allocPrint(a, "{s}{s}\t3d-badge-text\tV\t{s}\n", .{header, ns.content_language, label}); defer a.free(message);
        try std.testing.expectError(error.UnsupportedStaticPosterMessage, registry.bindStaticPosterMessages(a, message, fallback));
        try std.testing.expect(registry.static_poster_label == null);
    }
    try std.testing.expectError(error.InvalidSnapshotIdentity, registry.bindStaticPosterMessages(a, "# wikidict-interface-messages-v1\n# wiki\twrong\n", fallback));
    const omitted = try std.fmt.allocPrint(a, "{s}en\t3d-badge-text\tV\t3D\n", .{header}); defer a.free(omitted);
    try std.testing.expectError(error.InterfaceMessageSnapshotMissing, registry.bindStaticPosterMessages(a, omitted, fallback));
}

const StaticWebPTestSource = struct {
    const metadata =
        \\[{"name":"compression","value":"lossy"},{"name":"animated","value":false},{"name":"transparency","value":false},{"name":"width","value":350},{"name":"height","value":350},{"name":"media-metadata","value":[{"name":"Orientation","value":1}]},{"name":"metadata","value":[{"name":"_MW_WEBP_VERSION","value":2}]}]
    ;
    const Options = struct {
        profile_version: u8 = 5, core: []const u8 = current_core,
        state: FileState = .eligible, metadata_bytes: []const u8 = metadata,
    };
    fn make(a: A, ns: *const namespaces.Registry, options: Options, streamed: bool) !ResponseEpochTestSource.Fixture {
        const initial = try GifGeometryTestSource.make(a, ns, .{ .v4 = options.profile_version != 3,
            .width = 350, .height = 350, .mime = "image/webp", .metadata = options.metadata_bytes, .state = options.state });
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{ .allocate = .alloc_always });
        if (options.profile_version == 5) {
            try doc.source_profile.object.put(a, "kind", .{ .string = "wikimedia-imagehandler-v5" });
            try doc.source_profile.object.put(a, "webp_handler_core_revision", .{ .string = current_core });
            try doc.source_profile.object.put(a, "webp_handler_sha256", .{ .string = "4a3fa93de539a2a13ce9cc9475af5e3e45037a5a576cac2df21139120593fe5a" });
            const family = try std.json.Stringify.valueAlloc(a, .{ .handler_class = webp_handler.handler_class, .mediatype = webp_handler.mediatype }, .{});
            try doc.source_profile.object.getPtr("handler_families").?.object.put(a, webp_handler.mime,
                try std.json.parseFromSliceLeaky(Value, a, family, .{ .allocate = .alloc_always }));
        }
        const parsed = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{ .allocate = .alloc_always });
        const batches = try a.dupe(RawFileBatch, parsed.batches);
        batches[0].response = try RegistrationEpochTestSource.response(a, batches[0].response, options.core);
        return ResponseEpochTestSource.seal(a, doc, batches, initial.site, streamed, replay_contract_v4);
    }
    fn member(list: *Value, name: []const u8) !*Value {
        if (list.* != .array) return error.InvalidFixtureMetadata;
        for (list.array.items) |*row| {
            if (equal(try string(row.*, "name"), name)) return row.object.getPtr("value") orelse error.InvalidFixtureMetadata;
        }
        return error.InvalidFixtureMetadata;
    }
};

test "static WebP profile preserves old unsupported facts and exact aggregate stream geometry" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    for ([_]u8{ 3, 4, 5 }) |version| {
        const options: StaticWebPTestSource.Options = .{ .profile_version = version,
            .state = if (version == 5) .eligible else .unsupported };
        const plain = try StaticWebPTestSource.make(temp, &ns, options, false);
        const stream = try StaticWebPTestSource.make(temp, &ns, options, true);
        try ResponseEpochTestSource.compatibility(a, stream, &ns);
        var left = try ResponseEpochTestSource.init(a, plain, &ns, false, false); defer left.deinit();
        var right = try ResponseEpochTestSource.init(a, stream, &ns, true, false); defer right.deinit();
        try std.testing.expectEqualDeep(left.records, right.records);
        try std.testing.expectEqual(@as(usize, if (version == 5) 1 else 0), left.records.len);
        for ([_]*const Registry{ &left, &right }) |registry| {
            try std.testing.expectEqual(@as(?u32, if (version == 5) 350 else null), try Registry.resolveWidthLimit(registry, a, TestSource.file, .thumbnail));
            try std.testing.expectEqual(@as(?u32, if (version == 5) 350 else null), try Registry.resolveHeightOnlyWidth(registry, a, TestSource.file, .thumbnail, 200));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, if (version == 5) .requested_fit else null), try Registry.resolve(registry, a, TestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .thumbnail, 351, null));
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(registry, a, TestSource.file, .framed));
        }
        if (version != 5) {
            const forged = try StaticWebPTestSource.make(temp, &ns, .{ .profile_version = version }, false);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, forged, &ns, false, false));
        }
    }
}

test "static WebP refuses animated ambiguous mismatched metadata and preserves allocation failures" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    for (0..19) |mode| {
        var fields = try std.json.parseFromSliceLeaky(Value, temp, StaticWebPTestSource.metadata, .{ .allocate = .alloc_always });
        switch (mode) {
            0 => (try StaticWebPTestSource.member(&fields, "animated")).* = .{ .bool = true },
            1 => (try StaticWebPTestSource.member(&fields, "animated")).* = .{ .integer = 0 },
            2 => (try StaticWebPTestSource.member(&fields, "compression")).* = .{ .string = "unknown" },
            3 => (try StaticWebPTestSource.member(&fields, "width")).* = .{ .integer = 349 },
            4 => (try StaticWebPTestSource.member(&fields, "width")).* = .{ .string = "350" },
            5 => (try StaticWebPTestSource.member(&fields, "height")).* = .{ .integer = 0 },
            6 => (try StaticWebPTestSource.member(&fields, "transparency")).* = .{ .integer = 0 },
            7, 8 => (try StaticWebPTestSource.member(try StaticWebPTestSource.member(&fields, "metadata"), "_MW_WEBP_VERSION")).* = if (mode == 7) .{ .integer = 4 } else .{ .bool = true },
            9, 10 => (try StaticWebPTestSource.member(try StaticWebPTestSource.member(&fields, "media-metadata"), "Orientation")).* = if (mode == 9) .{ .integer = 6 } else .{ .string = "1" },
            11 => try fields.array.append(fields.array.items[3]),
            12 => fields = .{ .null = {} },
            13...18 => {
                const name: []const u8 = switch (mode) { 13 => "frameCount", 14 => "duration", 15 => "looped", 16 => "_error", 17 => "future", else => "bits" };
                var item: Value = .{ .object = .empty };
                try item.object.put(temp, "name", .{ .string = name });
                try item.object.put(temp, "value", .{ .integer = 0 });
                try fields.array.append(item);
            },
            else => unreachable,
        }
        const bytes = try std.json.Stringify.valueAlloc(temp, fields, .{});
        for ([_]bool{ false, true }) |streamed| {
            const honest = try StaticWebPTestSource.make(temp, &ns, .{ .state = .unsupported, .metadata_bytes = bytes }, streamed);
            var registry = try ResponseEpochTestSource.init(a, honest, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqual(@as(usize, 0), registry.records.len);
            const forged = try StaticWebPTestSource.make(temp, &ns, .{ .metadata_bytes = bytes }, streamed);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, forged, &ns, streamed, false));
        }
    }
    var image: Value = .{ .object = .empty };
    try image.object.put(temp, "metadata", try std.json.parseFromSliceLeaky(Value, temp, StaticWebPTestSource.metadata, .{}));
    const Check = struct { fn run(allocator: A, value: Value) !void { try staticWebPAxes(allocator, value, 350, 350); } };
    try std.testing.checkAllAllocationFailures(a, Check.run, .{image});
}

test "static WebP source scope refuses unproved epochs profiles and coherently rehashed authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    for ([_][]const u8{ response_core, registration_core }) |core| {
        for ([_]bool{ false, true }) |streamed| {
            const honest = try StaticWebPTestSource.make(temp, &ns, .{ .core = core, .state = .unsupported }, streamed);
            var registry = try ResponseEpochTestSource.init(a, honest, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqual(@as(usize, 0), registry.records.len);
            const forged = try StaticWebPTestSource.make(temp, &ns, .{ .core = core }, streamed);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, forged, &ns, streamed, false));
        }
    }
    const unknown = try StaticWebPTestSource.make(temp, &ns, .{ .core = "0000000000000000000000000000000000000000", .state = .unsupported }, false);
    try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, unknown, &ns, false, false));
    const good = try StaticWebPTestSource.make(temp, &ns, .{}, false);
    const parsed = try std.json.parseFromSliceLeaky(RawFileBatches, temp, good.raw, .{});
    for (0..5) |mode| {
        var value = try std.json.parseFromSliceLeaky(Value, temp, good.projection, .{});
        try std.testing.expectEqualStrings(replay_contract_v4, try string(value, "replay_contract"));
        _ = value.object.swapRemove("replay_contract");
        var doc = try std.json.parseFromValueLeaky(FilesDocument, temp, value, .{ .allocate = .alloc_always });
        if (mode == 0) try doc.source_profile.object.put(temp, "webp_handler_core_revision", .{ .string = registration_core });
        if (mode == 1) try doc.source_profile.object.put(temp, "webp_handler_sha256", .{ .string = "0000000000000000000000000000000000000000000000000000000000000000" });
        if (mode == 2) try doc.source_profile.object.getPtr("handler_families").?.object.getPtr("image/webp").?.object.put(temp, "handler_class", .{ .string = "MediaWiki\\Media\\BitmapHandler" });
        for ([_]bool{ false, true }) |streamed| {
            const changed = try ResponseEpochTestSource.seal(temp, doc, parsed.batches, good.site, streamed,
                if (mode == 3) replay_contract_v2 else if (mode == 4) null else replay_contract_v4);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, changed, &ns, streamed, false));
            if (streamed) try std.testing.expectError(invalid, ResponseEpochTestSource.compatibility(a, changed, &ns));
        }
    }
}

test "SVG language file model replays exact handler authority without granting rasterization" {
    // This model check cannot supply a producer callback; Book separately proves an actual language raster.
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const input = try GifGeometryTestSource.make(temp, &ns, .{ .mime = "image/svg+xml", .mediatype = "DRAWING", .width = 300, .height = 250 });
    var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, current_core, generator_sha256); defer registry.deinit();
    const streamed_input = try StreamTestSource.convert(temp, input);
    var projection_stream = StreamTestSource.Slice{ .bytes = streamed_input.projection, .chunk = 13 };
    var raw_stream = StreamTestSource.Slice{ .bytes = streamed_input.raw, .chunk = 17 };
    var projection = projection_stream.input(); var raw = raw_stream.input();
    var streamed = try Registry.initStream(a, &projection, &raw, input.site, &ns, current_core); defer streamed.deinit();
    try std.testing.expectEqualDeep(registry.records, streamed.records);
    try std.testing.expectEqualSlices(bool, registry.svg_language_file_models, streamed.svg_language_file_models);
    for ([_]*Registry{ &registry, &streamed }) |source| {
        for ([_][]const u8{ "vi", "en", "zh-hant" }) |language| {
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolveSvgLanguageModel(source, a, TestSource.file, language, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolveSvgLanguageModel(source, a, TestSource.file, language, .thumbnail, 300, 250));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(source, a, TestSource.file, language, .thumbnail, 300, 249));
        }
        for ([_]?u32{ null, 0, 301 }) |width|
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(source, a, TestSource.file, "vi", .thumbnail, width, null));
        for ([_][]const u8{ "", "VI", "vi_foo", "vi\n", "vi/evil", "zh--hant" }) |language|
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(source, a, TestSource.file, language, .thumbnail, 250, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(source, a, TestSource.file, "vi", .framed, 250, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(source, a, "Missing.svg", "vi", .thumbnail, 250, null));
    }
    // The source_core argument is the independent defaults role. Keep its
    // accepted identity while deriving the file model from unchanged f458
    // profile/base evidence, through both aggregate and normal stream APIs.
    for ([_][]const u8{ accepted_core, compatible_core }) |defaults_core| {
        var compatible_defaults = try Registry.init(a, input.projection, input.raw, input.site, &ns, defaults_core, generator_sha256);
        defer compatible_defaults.deinit();
        var compatible_projection_slice = StreamTestSource.Slice{ .bytes = streamed_input.projection, .chunk = 13 };
        var compatible_raw_slice = StreamTestSource.Slice{ .bytes = streamed_input.raw, .chunk = 17 };
        var compatible_projection = compatible_projection_slice.input();
        var compatible_raw = compatible_raw_slice.input();
        var compatible_streamed = try Registry.initStream(a, &compatible_projection, &compatible_raw, input.site, &ns, defaults_core);
        defer compatible_streamed.deinit();
        for ([_]*Registry{ &compatible_defaults, &compatible_streamed }) |compatible_registry| {
            try std.testing.expectEqualDeep(registry.records, compatible_registry.records);
            try std.testing.expectEqualSlices(bool, registry.svg_language_file_models, compatible_registry.svg_language_file_models);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolveSvgLanguageModel(compatible_registry, a, TestSource.file, "vi", .thumbnail, 250, null));
        }
    }
    // No missing or unsupported defaults authority enters either loader.
    for ([_]?[]const u8{ null, "79b81ba96674efc8a803fc956bc501d347d440d2", "0000000000000000000000000000000000000000" }) |defaults_core| {
        try std.testing.expectError(invalid, Registry.init(a, input.projection, input.raw, input.site, &ns, defaults_core, generator_sha256));
        var refused_projection_slice = StreamTestSource.Slice{ .bytes = streamed_input.projection, .chunk = 13 };
        var refused_raw_slice = StreamTestSource.Slice{ .bytes = streamed_input.raw, .chunk = 17 };
        var refused_projection = refused_projection_slice.input(); var refused_raw = refused_raw_slice.input();
        try std.testing.expectError(invalid, Registry.initStream(a, &refused_projection, &refused_raw, input.site, &ns, defaults_core));
    }
    const old = try FileTestSource.make(temp, &ns, false);
    var legacy = try Registry.init(a, old.projection, old.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(&legacy, a, TestSource.file, "vi", .thumbnail, 250, null));
    // A suffix cannot substitute for actual SVG MIME/handler identity.
    const bitmap = try GifGeometryTestSource.make(temp, &ns, .{ .width = 300, .height = 250 });
    var gif = try Registry.init(a, bitmap.projection, bitmap.raw, bitmap.site, &ns, current_core, generator_sha256); defer gif.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(&gif, a, TestSource.file, "vi", .thumbnail, 250, null));
    // Ordinary observed raster upfit was not language-qualified.
    const observed_old = try ObservedSvgTestSource.make(temp, &ns, 0);
    const observed = try RegistrationEpochTestSource.rebind(temp, &ns, observed_old, current_core, &.{ current_core, current_core }, false, replay_contract_v3);
    var upfit = try Registry.init(a, observed.projection, observed.raw, observed.site, &ns, current_core, generator_sha256); defer upfit.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&upfit, a, TestSource.file, .thumbnail, 250, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolveSvgLanguageModel(&upfit, a, TestSource.file, "vi", .thumbnail, 103, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(&upfit, a, TestSource.file, "vi", .thumbnail, 250, null));
    const foreign = try RegistrationEpochTestSource.rebind(temp, &ns, observed_old, current_core, &.{ response_core, current_core }, false, replay_contract_v3);
    var foreign_base = try Registry.init(a, foreign.projection, foreign.raw, foreign.site, &ns, current_core, generator_sha256); defer foreign_base.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgLanguageModel(&foreign_base, a, TestSource.file, "vi", .thumbnail, 103, null));
}

const JpegSupplementTestSource = struct {
    const good = "[{\"name\":\"Orientation\",\"value\":1}]";
    const rotated = "[{\"name\":\"Orientation\",\"value\":6}]";
    fn make(a: A, ns: *const namespaces.Registry, streamed: bool, mode: u8) !ObservedSvgTestSource.Fixture {
        const initial = try GifGeometryTestSource.make(a, ns, .{ .v4 = true, .mime = "image/jpeg", .width = 200, .height = 144, .metadata = good, .core = current_core });
        const doc = try std.json.parseFromSliceLeaky(FilesDocument, a, initial.projection, .{});
        const raw = try std.json.parseFromSliceLeaky(RawFileBatches, a, initial.raw, .{});
        var base = try std.json.parseFromSliceLeaky(Value, a, raw.batches[0].response, .{ .allocate = .alloc_always });
        const base_image = &base.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        if (mode == 2) base_image.object.getPtr("metadata").?.* = try std.json.parseFromSliceLeaky(Value, a, rotated, .{})
        else if (mode != 3) _ = base_image.object.swapRemove("metadata");
        var full = try std.json.parseFromSliceLeaky(Value, a, raw.batches[0].response, .{ .allocate = .alloc_always });
        const page = &full.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        const info = &page.object.getPtr("imageinfo").?.array.items[0];
        switch (mode) {
            4 => info.object.getPtr("metadata").?.* = try std.json.parseFromSliceLeaky(Value, a, rotated, .{}),
            5 => info.object.getPtr("sha1").?.* = .{ .string = "1111111111111111111111111111111111111111" },
            6 => info.object.getPtr("width").?.* = .{ .integer = 201 },
            7 => info.object.getPtr("size").?.integer += 1,
            8 => page.object.getPtr("imagerepository").?.* = .{ .string = "local" },
            9 => full.object.getPtr("query").?.object.getPtr("general").?.object.getPtr("git-hash").?.* = .{ .string = "1111111111111111111111111111111111111111" },
            10 => _ = info.object.swapRemove("metadata"),
            11 => info.object.getPtr("timestamp").?.* = .{ .string = "2000-01-01T00:00:00Z" },
            else => {},
        }
        var batches: std.ArrayList(RawFileBatch) = .empty;
        const ordinary: RawFileBatch = .{ .requests = raw.batches[0].requests, .response = try std.json.Stringify.valueAlloc(a, base, .{}) };
        const supplement: RawFileBatch = .{ .requests = raw.batches[0].requests, .response = try std.json.Stringify.valueAlloc(a, full, .{}), .jpeg_metadata_only = if (mode == 14) false else true };
        if (mode == 12) try batches.append(a, supplement);
        try batches.append(a, ordinary);
        if (mode != 1 and mode != 12) try batches.append(a, supplement);
        if (mode == 13) try batches.append(a, supplement);
        return ResponseEpochTestSource.seal(a, doc, batches.items, initial.site, streamed, if (mode == 15) null else replay_contract_v4);
    }
};

test "explicit JPEG metadata supplement fills only omitted same file metadata without changing records or height policy" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for ([_]bool{false, true}) |streamed| {
        var arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) arena.deinit();
        const complete = try JpegSupplementTestSource.make(arena.allocator(), &ns, streamed, 0);
        const omitted = try JpegSupplementTestSource.make(arena.allocator(), &ns, streamed, 1);
        var supplied = try ResponseEpochTestSource.init(a, complete, &ns, streamed, true); defer supplied.deinit();
        var lean = try ResponseEpochTestSource.init(a, omitted, &ns, streamed, true); defer lean.deinit();
        arena.deinit(); live = false;
        try std.testing.expectEqualDeep(lean.records, supplied.records);
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&lean, a, TestSource.file, .thumbnail));
        try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&supplied, a, TestSource.file, .thumbnail));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&supplied, a, TestSource.file, .thumbnail, 250, null));
        try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveHeightOnlyWidth(&supplied, a, TestSource.file, .thumbnail, 80));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&supplied, a, TestSource.file, .framed));
    }
}

test "JPEG supplemental metadata refuses contradicted identity reordered duplicate and unbound authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for ([_]bool{false, true}) |streamed| for (2..16) |mode| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const input = try JpegSupplementTestSource.make(arena.allocator(), &ns, streamed, @intCast(mode));
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, input, &ns, streamed, true));
    };
}

test "JPEG supplemental evidence preserves stream scratch and required allocation failure ownership" {
    const Check = struct {
        fn replay(a: A, input: ObservedSvgTestSource.Fixture, ns: *const namespaces.Registry) !void {
            var registry = try ResponseEpochTestSource.init(a, input, ns, true, true); defer registry.deinit();
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&registry, a, TestSource.file, .thumbnail));
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try JpegSupplementTestSource.make(arena.allocator(), &ns, true, 0);
    try Check.replay(a, input, &ns);
    try std.testing.checkAllAllocationFailures(a, Check.replay, .{input, &ns});
}

test "JPEG supplement canonical response joins existing requested alias without adding a fact" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    for ([_]bool{false, true}) |streamed| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const temp = arena.allocator();
        const initial = try JpegSupplementTestSource.make(temp, &ns, false, 0);
        const value = try std.json.parseFromSliceLeaky(Value, temp, initial.projection, .{ .allocate = .alloc_always });
        var doc = try std.json.parseFromValueLeaky(FilesDocument, temp, try replayDocumentShape(temp, value), .{});
        const original = try std.json.parseFromSliceLeaky(RawFileBatches, temp, initial.raw, .{});
        var batches = [_]RawFileBatch{original.batches[0], original.batches[1]};
        const alias = "Sary:requested-lowercase.jpg";
        const facts = try temp.alloc(FileFact, 1);
        facts[0] = doc.records[0]; facts[0].requested_file = alias; doc.records = facts;
        var response = try std.json.parseFromSliceLeaky(Value, temp, batches[0].response, .{ .allocate = .alloc_always });
        const mapping = try std.json.Stringify.valueAlloc(temp, .{.{ .from = alias, .to = TestSource.file }}, .{});
        try response.object.getPtr("query").?.object.put(temp, "normalized", try std.json.parseFromSliceLeaky(Value, temp, mapping, .{}));
        batches[0].requests = &.{alias};
        batches[0].response = try std.json.Stringify.valueAlloc(temp, response, .{});
        const input = try ResponseEpochTestSource.seal(temp, doc, &batches, initial.site, streamed, replay_contract_v4);
        var registry = try ResponseEpochTestSource.init(a, input, &ns, streamed, true); defer registry.deinit();
        for ([_][]const u8{alias, TestSource.file}) |file| {
            try std.testing.expectEqual(@as(?u32, 200), try Registry.resolveWidthLimit(&registry, a, file, .thumbnail));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, file, .thumbnail, 250, null));
        }
        try std.testing.expectEqual(@as(usize, 1), doc.records.len);
        try std.testing.expectEqualStrings(alias, doc.records[0].requested_file);
    }
}

const SourceSvgWidthTest = struct {
    fn make(a: A, ns: *const namespaces.Registry, width: u32, height: u32) !StreamTestSource.Fixture {
        const input = try FileTestSource.make(a, ns, false);
        const batches = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{});
        var response = try std.json.parseFromSliceLeaky(Value, a, batches.batches[0].response, .{ .allocate = .alloc_always });
        const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
        try image.object.put(a, "width", .{ .integer = width });
        try image.object.put(a, "height", .{ .integer = height });
        const raw = try std.json.Stringify.valueAlloc(a, RawFileBatches{ .schema = batches.schema,
            .batches = &.{.{ .requests = batches.batches[0].requests, .response = try std.json.Stringify.valueAlloc(a, response, .{}) }} }, .{});
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, input.projection, .{});
        var fact = doc.records[0]; fact.original_width = width; fact.original_height = height; doc.records = &.{fact};
        var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        doc.raw_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        return .{ .projection = try std.json.Stringify.valueAlloc(a, doc, .{}), .raw = raw, .site = TestSource.site };
    }
};

test "source authenticated SVG raster mode admits ordinary width only upscale after JSON and stream ownership" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var input_arena = std.heap.ArenaAllocator.init(a); var input_live = true; defer if (input_live) input_arena.deinit();
    // Controlled source replay with the retained EN12x25 axes. The file name
    // deliberately differs: source/config authority, never a title whitelist.
    const input = try SourceSvgWidthTest.make(input_arena.allocator(), &ns, 12, 25);
    const streamed = try StreamTestSource.convert(input_arena.allocator(), input);
    var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
    var stream_registry = try StreamTestSource.init(a, streamed, &ns, 7); defer stream_registry.deinit();
    input_arena.deinit(); input_live = false;
    try std.testing.expectEqualDeep(registry.records, stream_registry.records);
    for ([_]*const Registry{ &registry, &stream_registry }) |source| {
        try std.testing.expect(source.file_authority);
        try std.testing.expectEqual(@as(usize, 1), source.records.len);
        try std.testing.expectEqualStrings("file-logical-axes-width-bound", source.records[0].proof_kind);
        try std.testing.expectEqual(@as(u32, 12), source.records[0].original_width);
        try std.testing.expectEqual(@as(u32, 25), source.records[0].original_height);
        try std.testing.expectEqual(@as(u32, 12), source.records[0].width_px);
        for ([_]u32{ 1, 12, 13, 180, 250, 400 }) |requested|
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(source, a, TestSource.file, .thumbnail, requested, null));
        // ImageHandler uses positive PHP round:25*250/12 ->521. Physical
        // raster steps/caps must not clamp the requested logical width to12.
        const numerator: u64 = 25 * 250;
        const rounded = numerator / 12 + @as(u64, @intFromBool(numerator % 12 >= 6));
        try std.testing.expectEqual(@as(u64, 521), rounded);
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(source, a, TestSource.file, .thumbnail));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(source, a, TestSource.file, .thumbnail, 521));
        for ([_]?u32{ null, 0 }) |requested|
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .thumbnail, requested, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .thumbnail, 250, 521));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, TestSource.file, .framed, 250, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(source, a, "Unknown.svg", .thumbnail, 250, null));
    }
    registry.file_authority = false;
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
    registry.file_authority = true;
    const classification = registry.height_bound_records;
    registry.height_bound_records = &.{};
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
    registry.height_bound_records = &.{.png};
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
    registry.height_bound_records = classification;
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
}

test "ordinary SVG upscale keeps source config handler scalar and legacy refusal domains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var ns = try TestSource.namespace(a); defer ns.deinit();
    const input = try SourceSvgWidthTest.make(a, &ns, 12, 25);
    for ([_][]const u8{ "wmf_initialise_sha256", "wmf_common_sha256", "svg_handler_sha256", "image_handler_sha256", "file_sha256", "linker_sha256" }) |key| {
        var doc = try std.json.parseFromSliceLeaky(Value, a, input.projection, .{ .allocate = .alloc_always });
        try doc.object.getPtr("source_profile").?.object.put(a, key, .{ .string = "0000000000000000000000000000000000000000000000000000000000000000" });
        try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(a, doc, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256));
    }
    var absent_profile = try std.json.parseFromSliceLeaky(Value, a, input.projection, .{ .allocate = .alloc_always });
    try absent_profile.object.put(a, "source_profile", .null);
    try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(a, absent_profile, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256));
    var wrong_handler = try std.json.parseFromSliceLeaky(Value, a, input.projection, .{ .allocate = .alloc_always });
    try wrong_handler.object.getPtr("source_profile").?.object.getPtr("handler_families").?.object.getPtr("image/svg+xml").?.object.put(a, "handler_class", .{ .string = "MediaWiki\\Media\\BitmapHandler" });
    try std.testing.expectError(invalid, Registry.init(a, try std.json.Stringify.valueAlloc(a, wrong_handler, .{}), input.raw, input.site, &ns, accepted_core, generator_sha256));
    var legacy = try Registry.init(a, @embedFile("testdata/figure-sizing/figure-sizing.json"), TestSource.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    try std.testing.expect(!legacy.file_authority);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&legacy, a, TestSource.file, .thumbnail, 401, null));
    const base: Record = .{ .canonical_file = TestSource.file, .file_sha1 = "44a4d04788825a486a53b417a469d95b98113018", .file_timestamp = "2025-04-18T12:52:57Z",
        .original_width = 12, .original_height = 25, .format = .thumbnail, .width_px = 12, .height_px = null, .sizing = .requested_fit, .proof_kind = "file-logical-axes-width-bound" };
    try std.testing.expect(sourceSvgRasterLogicalWidth(base, 250, null));
    try std.testing.expect(!sourceSvgRasterLogicalWidth(base, 0, null));
    try std.testing.expect(!sourceSvgRasterLogicalWidth(base, 250, 521));
    for (0..7) |mode| {
        var changed = base;
        switch (mode) {
            0 => changed.original_width = 0,
            1 => changed.original_height = 0,
            2 => changed.format = .framed,
            3 => changed.sizing = .intrinsic,
            4 => changed.proof_kind = "thumbnail-width-not-above-original",
            5 => changed.height_px = 25,
            6 => changed.width_px = 13,
            else => unreachable,
        }
        try std.testing.expect(!sourceSvgRasterLogicalWidth(changed, 250, null));
    }
    // Positive PHP rounding, including a fraction just above UINT_MAX which
    // still rounds to UINT_MAX. Never wrap a client axis past its model domain.
    for ([_]struct { width: u32, height: u32, request: u32, allowed: bool }{
        .{ .width = 1, .height = 1, .request = std.math.maxInt(u32), .allowed = true },
        .{ .width = 1, .height = 2, .request = 2147483647, .allowed = true },
        .{ .width = 1, .height = 2, .request = 2147483648, .allowed = false },
        .{ .width = 7, .height = 11, .request = 2733161006, .allowed = true },
        .{ .width = 7, .height = 11, .request = 2733161007, .allowed = false },
        // Source binary64 rounds an exact just-below-half quotient upward.
        // Reject both a source-only u32 overflow and an in-domain discrepancy.
        .{ .width = 1717986918, .height = 1717986919, .request = 4294967293, .allowed = false },
        .{ .width = 1717986918, .height = 1717986919, .request = 4294967291, .allowed = false },
    }) |case| {
        var value = base; value.original_width = case.width; value.original_height = case.height; value.width_px = case.width;
        try std.testing.expectEqual(case.allowed, sourceSvgRasterLogicalWidth(value, case.request, null));
    }
}

test "imagemap no link policy requires actual reviewed extension source and normal message identity" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/en-koukang-imagemap/namespace-registry.tsv"));
    defer ns.deinit();
    const site = @embedFile("testdata/en-koukang-imagemap/figure-sizing.site.json");
    try std.testing.expect(try Registry.imageMapNoLinkPolicy(a, site, &ns));
    for ([_][2][]const u8{
        .{ "dc78b25afe049c3a5fa449489ed666ebb35fc2be", "0000000000000000000000000000000000000000" },
        .{ "f45897451256aa3799aecc5d7ee320ade22beaec", "0000000000000000000000000000000000000000" },
        .{ "ImageMap", "OtherMap" },
    }) |replacement| {
        const changed = try std.mem.replaceOwned(u8, a, site, replacement[0], replacement[1]);
        defer a.free(changed);
        try std.testing.expect(!try Registry.imageMapNoLinkPolicy(a, changed, &ns));
    }
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = &.{}, .file_authority = true, .image_map_no_link_policy = try Registry.imageMapNoLinkPolicy(a, site, &ns) };
    defer registry.deinit();
    const messages = @embedFile("testdata/en-koukang-imagemap/interface-messages.tsv");
    const fallbacks = @embedFile("testdata/en-koukang-imagemap/language-fallbacks.tsv");
    try registry.bindImageMapMessages(a, messages, fallbacks);
    try std.testing.expectEqualStrings("Error: No valid link was found at the end of line $1.", registry.image_map_no_link_message.?);
    const result = (try registry.imageMapNoLinkText(a, 3)).?;
    defer a.free(result);
    try std.testing.expectEqualStrings("Error: No valid link was found at the end of line 3.", result);
    try std.testing.expect(std.mem.indexOf(u8, result, "$1") == null);
    registry.image_map_no_link_policy = false;
    try std.testing.expect(try registry.imageMapNoLinkText(a, 3) == null);
    try registry.bindImageMapMessages(a, messages, fallbacks);
    try std.testing.expect(registry.image_map_no_link_message == null);
}

test "imagemap localized error message keeps unsupported grammar missing rows and explicit fallback distinctions" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var registry: Registry = .{ .arena = std.heap.ArenaAllocator.init(a), .namespace_catalog = &ns,
        .records = &.{}, .file_authority = true, .image_map_no_link_policy = true };
    defer registry.deinit();
    const header = try std.fmt.allocPrint(a, "# wikidict-interface-messages-v1\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\n", .{ns.wiki, ns.dump_date, ns.content_language}); defer a.free(header);
    const fallback = try std.fmt.allocPrint(a, "# wikidict-language-fallbacks-v1\n# wiki\t{s}\n# dump-date\t{s}\n# content-language\t{s}\n# mode\tstrict\n{s}\tfr\ten\n", .{ns.wiki, ns.dump_date, ns.content_language, ns.content_language}); defer a.free(fallback);
    const message = try std.fmt.allocPrint(a, "{s}{s}\timagemap_no_link\tM\nfr\timagemap_no_link\tV\tErreur ligne $1.\nen\timagemap_no_link\tV\tignored $1\n", .{header, ns.content_language});
    try registry.bindImageMapMessages(a, message, fallback);
    a.free(message);
    try std.testing.expectEqualStrings("Erreur ligne $1.", registry.image_map_no_link_message.?);
    const result = (try registry.imageMapNoLinkText(a, 5)).?; defer a.free(result);
    try std.testing.expectEqualStrings("Erreur ligne 5.", result);
    for ([_][]const u8{ "", "no parameter", "$1 $1", "$11", "$2", "{{PLURAL:$1|error}}", "<b>$1</b>", "&amp; $1", "[[target]] $1", "\\n $1", "''Error'' $1", "http://example.org $1", ": indented $1", "__NOTOC__ $1" }) |unsupported| {
        const row = try std.fmt.allocPrint(a, "{s}{s}\timagemap_no_link\tV\t{s}\n", .{header, ns.content_language, unsupported}); defer a.free(row);
        try registry.bindImageMapMessages(a, row, fallback);
        try std.testing.expect(registry.image_map_no_link_message == null);
        try std.testing.expect(try registry.imageMapNoLinkText(a, 3) == null);
    }
    const absent = try std.fmt.allocPrint(a, "{s}en\timagemap_no_link\tV\terror $1\n", .{header}); defer a.free(absent);
    try registry.bindImageMapMessages(a, absent, fallback);
    try std.testing.expect(registry.image_map_no_link_message == null);
    try std.testing.expectError(error.InvalidSnapshotIdentity, registry.bindImageMapMessages(a, "# wikidict-interface-messages-v1\n# wiki\twrong\n", fallback));
}


test "canonical file identity requires replayed imageinfo and survives caller input lifetime" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var input_arena = std.heap.ArenaAllocator.init(a);
    var live = true; defer if (live) input_arena.deinit();
    const temp = input_arena.allocator();
    const input = try FileTestSource.make(temp, &ns, false);
    var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, input.projection, .{ .allocate = .alloc_always });
    var batches = try std.json.parseFromSliceLeaky(RawFileBatches, temp, input.raw, .{ .allocate = .alloc_always });
    var response = try std.json.parseFromSliceLeaky(Value, temp, batches.batches[0].response, .{ .allocate = .alloc_always });
    const alias = "Sary:Nameko \xc3\xa3\xc2\x81\xc2\xaa.svg";
    // Exact imageinfo canonicaltitle is sufficient; no inferred character repair
    // or synthetic normalized/redirects mapping supplies the relationship.
    const pages = response.object.getPtr("query").?.object.getPtr("pages").?;
    try pages.array.items[0].object.put(temp, "title", .{ .string = alias });
    const records = try temp.dupe(FileFact, doc.records);
    records[0].requested_file = alias;
    doc.records = records;
    const batch_items = try temp.dupe(RawFileBatch, batches.batches);
    batch_items[0].requests = &.{alias};
    batch_items[0].response = try std.json.Stringify.valueAlloc(temp, response, .{});
    batches.batches = batch_items;
    const raw = try std.json.Stringify.valueAlloc(temp, batches, .{});
    var digest: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower); doc.raw_sha256 = &hex;
    const projection = try std.json.Stringify.valueAlloc(temp, doc, .{});
    var registry = try Registry.init(a, projection, raw, TestSource.site, &ns, accepted_core, generator_sha256);
    defer registry.deinit();
    input_arena.deinit(); live = false;
    const canonical = (try Registry.resolveCanonicalFile(&registry, a, alias)).?;
    defer a.free(canonical);
    try std.testing.expectEqualStrings(ns.ofTitle(TestSource.file).text, canonical);
    const direct = (try Registry.resolveCanonicalFile(&registry, a, TestSource.file)).?;
    defer a.free(direct);
    try std.testing.expectEqualStrings(canonical, direct);
    try std.testing.expectEqual(@as(?[]const u8, null), try Registry.resolveCanonicalFile(&registry, a, "Sary:Absent.svg"));
    registry.file_authority = false;
    try std.testing.expectEqual(@as(?[]const u8, null), try Registry.resolveCanonicalFile(&registry, a, alias));
}


test "source SVG explicit client box keeps PHP fit rounding logical height and finite native agreement" {
    const base: Record = .{ .canonical_file = TestSource.file, .file_sha1 = "44a4d04788825a486a53b417a469d95b98113018", .file_timestamp = "2025-04-18T12:52:57Z",
        .original_width = 43, .original_height = 53, .format = .thumbnail, .width_px = 43, .height_px = null, .sizing = .requested_fit, .proof_kind = "file-logical-axes-width-bound" };
    for ([_]struct { ow: u32, oh: u32, w: u32, h: u32, outw: u32, outh: u32 }{
        .{ .ow = 43, .oh = 53, .w = 181, .h = 181, .outw = 147, .outh = 181 },
        .{ .ow = 43, .oh = 53, .w = 181, .h = 1000, .outw = 181, .outh = 223 },
        .{ .ow = 108, .oh = 121, .w = 179, .h = 200, .outw = 178, .outh = 200 },
        .{ .ow = 1, .oh = 1000, .w = 2, .h = 1, .outw = 1, .outh = 1 },
        .{ .ow = 12, .oh = 25, .w = 250, .h = 521, .outw = 250, .outh = 521 },
    }) |case| {
        var value = base; value.original_width = case.ow; value.width_px = case.ow; value.original_height = case.oh;
        const actual = sourceSvgRasterExplicitBox(value, case.w, case.h) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.outw, actual.width);
        try std.testing.expectEqual(case.outh, actual.height);
    }
    for (0..7) |mode| {
        var value = base;
        switch (mode) {
            0 => value.original_width = 0,
            1 => value.original_height = 0,
            2 => value.format = .framed,
            3 => value.sizing = .intrinsic,
            4 => value.height_px = 181,
            5 => value.proof_kind = "thumbnail-width-not-above-original",
            6 => value.width_px = 44,
            else => unreachable,
        }
        try std.testing.expect(sourceSvgRasterExplicitBox(value, 181, 181) == null);
    }
    try std.testing.expect(sourceSvgRasterExplicitBox(base, 0, 181) == null);
    try std.testing.expect(sourceSvgRasterExplicitBox(base, 181, 0) == null);
    var measured = base; measured.proof_kind = "file-svg-observed-thumbnail-width"; measured.width_px = 250;
    try std.testing.expectEqual(@as(u32, 147), sourceSvgRasterExplicitBox(measured, 181, 181).?.width);
    measured.width_px = measured.original_width;
    try std.testing.expect(sourceSvgRasterExplicitBox(measured, 181, 181) == null);
    var overflow = base; overflow.original_width = 4294967294; overflow.width_px = overflow.original_width; overflow.original_height = 4294967295;
    try std.testing.expect(sourceSvgRasterExplicitBox(overflow, 4294967295, 4294967294) == null);
    // Both products fit signed64, but PHP's binary64 rounding changes which
    // width fits the u32-height boundary. Keep that disagreement unrepresented.
    var floating = base; floating.original_width = 1717986918; floating.width_px = floating.original_width; floating.original_height = 1717986919;
    try std.testing.expect(sourceSvgRasterExplicitBox(floating, 4294967293, 4294967295) == null);
}

test "explicit SVG box replay is independent from height only measured point and legacy authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var input_arena = std.heap.ArenaAllocator.init(a); var live = true; defer if (live) input_arena.deinit();
    const input = try SourceSvgWidthTest.make(input_arena.allocator(), &ns, 43, 53);
    var ordinary = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer ordinary.deinit();
    var streamed = try StreamTestSource.init(a, try StreamTestSource.convert(input_arena.allocator(), input), &ns, 17); defer streamed.deinit();
    input_arena.deinit(); live = false;
    try std.testing.expectEqualDeep(ordinary.records, streamed.records);
    for ([_]*Registry{ &ordinary, &streamed }) |registry| {
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolveSvgExplicitBox(registry, a, TestSource.file, .thumbnail, 181, 181));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, TestSource.file, .thumbnail, 181, 181));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(registry, a, TestSource.file, .thumbnail, 181));
        try std.testing.expectEqual(@as(u32, 43), registry.records[0].width_px);
        try std.testing.expectEqual(@as(?u32, null), registry.records[0].height_px);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(registry, a, "Unknown.svg", .thumbnail, 181, 181));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(registry, a, TestSource.file, .framed, 181, 181));
        for ([_]?u32{ null, 0 }) |axis| {
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(registry, a, TestSource.file, .thumbnail, axis, 181));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(registry, a, TestSource.file, .thumbnail, 181, axis));
        }
        var withheld = registry.*; withheld.file_authority = false;
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(&withheld, a, TestSource.file, .thumbnail, 181, 181));
        withheld = registry.*; withheld.height_bound_records = &.{};
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(&withheld, a, TestSource.file, .thumbnail, 181, 181));
        withheld.height_bound_records = &.{.png};
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(&withheld, a, TestSource.file, .thumbnail, 181, 181));
    }
    var legacy = try Registry.init(a, @embedFile("testdata/figure-sizing/figure-sizing.json"), TestSource.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer legacy.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveSvgExplicitBox(&legacy, a, TestSource.file, .thumbnail, 181, 181));
}

test "retained IT SVG sources preserve complete typed body media fonts actions reports and codec" {
    const Check = struct {
        fn figure(value: anytype, file: []const u8, width: u32, height: ?u32) !usize {
            var count: usize = 0;
            if (value.content == .image) {
                const span = value.content.image.span;
                const image = span.image orelse return error.TestUnexpectedResult;
                if (equal(image.file, file)) {
                    try std.testing.expectEqual(@as(?u32, width), image.width_px);
                    try std.testing.expectEqual(height, image.height_px);
                    try std.testing.expect(value.content.image.sizing == .requested_fit and value.format == .thumbnail);
                    try std.testing.expect(span.kind == .link and span.target_fragment == null);
                    // Both retained implicit description actions use the base File title.
                    try std.testing.expect(std.mem.startsWith(u8, span.target, "File:") and equal(span.target[5..], file));
                    count += 1;
                }
            }
            if (value.caption_blocks) |children| count += try blocks(children, file, width, height);
            return count;
        }
        fn parts(values: anytype, file: []const u8, width: u32, height: ?u32) anyerror!usize {
            var count: usize = 0;
            for (values) |part| switch (part.kind) {
                .@"inline" => {},
                .figure => count += try figure(part.figure orelse return error.TestUnexpectedResult, file, width, height),
                .scope => count += try parts((part.scope orelse return error.TestUnexpectedResult).parts, file, width, height),
            };
            return count;
        }
        fn table(value: anytype, file: []const u8, width: u32, height: ?u32) anyerror!usize {
            var count: usize = 0;
            if (value.caption_blocks) |children| count += try blocks(children, file, width, height);
            for (value.rows) |row| for (row.cells) |cell| {
                if (cell.blocks) |children| count += try blocks(children, file, width, height);
                if (cell.nested_table) |child| count += try table(child, file, width, height);
            };
            return count;
        }
        fn blocks(values: anytype, file: []const u8, width: u32, height: ?u32) anyerror!usize {
            var count: usize = 0;
            for (values) |block| {
                if (block.figure) |value| count += try figure(value, file, width, height);
                if (block.flow) |values_parts| count += try parts(values_parts, file, width, height);
                if (block.container) |container| count += try blocks(container.blocks, file, width, height);
                if (block.table) |value| count += try table(value, file, width, height);
            }
            return count;
        }
        fn reference(raw: ?*const anyopaque, a: A, file: []const u8, format: types.FigureFormat, width: ?u32, height: ?u32) A.Error!?types.FigureSizingPolicy {
            return (try Registry.resolve(raw, a, file, format, width, height)) orelse try Registry.resolveSvgExplicitBox(raw, a, file, format, width, height);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/it-two-svg/namespace-registry.tsv")); defer ns.deinit();
    try ns.attachLanguageConversion(@embedFile("testdata/it-two-svg/figure-siteinfo.raw.json"));
    const behavior_bytes = @embedFile("testdata/it-two-svg/behavior-switches.tsv");
    var behavior = try namespaces.behavior_switches.Registry.init(a, behavior_bytes, ns.wiki, ns.dump_date, ns.content_language, ns.source_sha256); defer behavior.deinit();
    var behavior_hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(behavior_bytes, &behavior_hash, .{});
    var images = try namespaces.image_options.Registry.init(a, @embedFile("testdata/it-two-svg/image-options.tsv"), ns.wiki, ns.dump_date, ns.content_language, ns.source_sha256, behavior_hash); defer images.deinit();
    // This component control isolates source image semantics. The complete
    // normal global-CSS/Writer path remains a separate qualification obligation.
    var styles = try encoder.table_style_profile.parseAlloc(a, ""); defer styles.deinit();
    for ([_]struct { title: []const u8, source: []const u8, sha256: []const u8, projection: []const u8, raw: []const u8, file: []const u8, width: u32, height: ?u32, caption: []const u8, derive_plain_replay: bool = false }{
        .{ .title = "R", .source = @embedFile("testdata/it-two-svg/R.expanded.wikitext"), .sha256 = "14f430c5b6b74f1b525bd23f033f6b9f4c775a04966ed7df452165ca664c47c4", .projection = @embedFile("testdata/it-two-svg/R.figure-sizing.json"), .raw = @embedFile("testdata/it-two-svg/R.figure-sizing.raw.json"), .file = "Greek Rho 03.svg", .width = 181, .height = 181, .caption = "La variante della lettera Ρ (rho) in Greco con un tratto aggiuntivo, da cui venne sviluppata la lettera R." },
        .{ .title = "pianoforte", .source = @embedFile("testdata/it-two-svg/pianoforte.expanded.wikitext"), .sha256 = "fa42727968f6d6ab181897c59bca53194789353dff01be716017228b59a97ea6", .projection = @embedFile("testdata/it-two-svg/pianoforte.figure-sizing.json"), .raw = @embedFile("testdata/it-two-svg/pianoforte.figure-sizing.raw.json"), .file = "Pianino - mechanizm angielski.svg", .width = 220, .height = null, .caption = "[3] Meccanica di un pianoforte verticale (didascalia)", .derive_plain_replay = true },
    }) |case| {
        errdefer std.debug.print("retained IT SVG source title={s}\n", .{case.title});
        var source_hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(case.source, &source_hash, .{});
        try std.testing.expectEqualStrings(case.sha256, &std.fmt.bytesToHex(source_hash, .lower));
        var fixture: StreamTestSource.Fixture = .{ .projection = case.projection, .raw = case.raw,
            .site = @embedFile("testdata/it-two-svg/figure-sizing.site.json") };
        if (case.derive_plain_replay) {
            // The retained historical producer is deliberately not allowlisted.
            // This is test-derived plain replay framing, not rewritten evidence.
            try std.testing.expectError(error.InvalidFigureSizingSource, StreamTestSource.init(a, fixture, &ns, 37));
            const old_end = std.mem.indexOfScalar(u8, fixture.projection, '\n').?;
            const old_header = try std.json.parseFromSliceLeaky(Value, a, fixture.projection[0..old_end], .{});
            try std.testing.expect(!old_header.object.contains("replay_contract"));
            const raw_end = std.mem.indexOfScalar(u8, fixture.raw, '\n').?;
            const raw_header = try std.json.parseFromSliceLeaky(Value, a, fixture.raw[0..raw_end], .{});
            try std.testing.expect(!raw_header.object.contains("record_encoding"));
            try std.testing.expectEqual(@as(i64, 0), raw_header.object.get("observed_batches").?.integer);
            fixture = try RawRecordTestSource.reheader(a, fixture, fixture.raw, replay_contract);
            const new_end = std.mem.indexOfScalar(u8, fixture.projection, '\n').?;
            var new_header = try std.json.parseFromSliceLeaky(Value, a, fixture.projection[0..new_end], .{});
            try std.testing.expectEqualStrings(replay_contract, new_header.object.get("replay_contract").?.string);
            try std.testing.expect(new_header.object.swapRemove("replay_contract"));
            // All original header fields (including profile, generator and raw
            // binding), fact-line bytes and raw response bytes remain identical.
            try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, old_header, .{}),
                try std.json.Stringify.valueAlloc(a, new_header, .{}));
            try std.testing.expectEqualSlices(u8, case.projection[old_end..], fixture.projection[new_end..]);
            try std.testing.expectEqualSlices(u8, case.raw, fixture.raw);
        }
        var p: StreamTestSource.Slice = .{ .bytes = fixture.projection, .chunk = 37 };
        var r: StreamTestSource.Slice = .{ .bytes = fixture.raw, .chunk = 41 };
        var projection = p.input(); var raw = r.input();
        var registry = try Registry.initStream(a, &projection, &raw, @embedFile("testdata/it-two-svg/figure-sizing.site.json"), &ns, current_core); defer registry.deinit();
        try std.testing.expect(projection.digest != null and raw.digest != null);
        var context: encoder.presentation_compile.Context = .{ .title = case.title, .language = "Italiano", .namespace_catalog = &ns, .behavior_switches = &behavior, .image_options = &images, .table_styles = &styles,
            .figure_sizing = .{ .ctx = &registry, .resolve_fn = Registry.resolve, .resolve_canonical_file_fn = Registry.resolveCanonicalFile, .resolve_svg_explicit_box_fn = Registry.resolveSvgExplicitBox } };
        var renderer: encoder.presentation_compile.Renderer = .{ .a = a, .context = context };
        const actual = try renderer.renderBody(case.source);
        try std.testing.expectEqual(@as(usize, 1), try Check.blocks(actual, case.file, case.width, case.height));
        // Equal-length title padding keeps every later heading source offset
        // authoritative in the full IR comparison. It is a reference syntax,
        // never a rewritten capture or a claimed second remote observation.
        const expected_source = if (case.height == null) try std.mem.replaceOwned(u8, a, case.source,
            "[[File:Pianino - mechanizm angielski.svg#Italiano|", "[[File:Pianino - mechanizm angielski.svg         |") else case.source;
        if (case.height == null) {
            try std.testing.expect(!equal(expected_source, case.source));
            try std.testing.expectEqual(case.source.len, expected_source.len);
        }
        // Independent explicit-axis oracle: only this reference source already
        // presents the two known authored bounds to the source sizing resolver.
        context.figure_sizing.?.resolve_fn = Check.reference;
        context.figure_sizing.?.resolve_svg_explicit_box_fn = null;
        var expected: encoder.presentation_compile.Renderer = .{ .a = a, .context = context };
        const expected_blocks = try expected.renderBody(expected_source);
        try std.testing.expectEqualDeep(expected_blocks, actual);
        try std.testing.expectEqualDeep(expected.fallbacks, renderer.fallbacks);
        try std.testing.expectEqualDeep(expected.media.items, renderer.media.items);
        const Section = struct { level: u8 = 2, title: []const u8 = "Italiano", blocks: []const encoder.presentation_compile.Block };
        const sections = [_]Section{.{ .blocks = actual }};
        const expected_sections = [_]Section{.{ .blocks = expected_blocks }};
        const codec = encoder.presentation_codec;
        const bytes = try codec.encodeBuildAlloc(a, &[_]encoder.presentation_compile.Span{}, &sections, types.Layout{}, try renderer.finishReferences(), renderer.media.items);
        const expected_bytes = try codec.encodeBuildAlloc(a, &[_]encoder.presentation_compile.Span{}, &expected_sections, types.Layout{}, try expected.finishReferences(), expected.media.items);
        try std.testing.expectEqualSlices(u8, expected_bytes, bytes);
        const stored = try codec.decodeAlloc(a, bytes, case.title, .language, .{ .code = "it", .heading = "Italiano" });
        const expected_stored = try codec.decodeAlloc(a, expected_bytes, case.title, .language, .{ .code = "it", .heading = "Italiano" });
        try std.testing.expectEqualDeep(expected_stored, stored);
        try std.testing.expectEqualSlices(u8, bytes, try codec.encodeAlloc(a, stored));
        try std.testing.expectEqual(@as(usize, 1), try Check.blocks(stored.entry.sections[0].blocks, case.file, case.width, case.height));
        var catalog: usize = 0;
        for (stored.entry.media) |media| if (equal(media.file, case.file)) {
            try std.testing.expect(media.kind == .image);
            try std.testing.expectEqualStrings(case.caption, media.caption);
            catalog += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), catalog);
    }
}


test "explicit SVG client box lookup preserves caller allocation failure ownership" {
    const Check = struct {
        fn run(a: A, registry: *const Registry) !void {
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
                try Registry.resolveSvgExplicitBox(registry, a, TestSource.file, .thumbnail, 181, 181));
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const input = try SourceSvgWidthTest.make(arena.allocator(), &ns, 43, 53);
    var registry = try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
    try Check.run(a, &registry);
    try std.testing.checkAllAllocationFailures(a, Check.run, .{&registry});
}


test "static WebP optional media metadata preserves absent empty and strict present authority" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source = std.heap.ArenaAllocator.init(a); defer source.deinit(); const temp = source.allocator();
    const Fields = struct {
        fn remove(value: *Value, name: []const u8) !void {
            for (value.array.items, 0..) |item, index| if (equal(try string(item, "name"), name)) {
                _ = value.array.orderedRemove(index);
                return;
            };
            return error.InvalidFixtureMetadata;
        }
    };
    // Both forms have exactly the same selected-handler meaning. Earlier
    // profiles still refuse eligible WebP even with complete static evidence.
    for ([_]bool{ false, true }) |omitted| {
        var fields = try std.json.parseFromSliceLeaky(Value, temp, StaticWebPTestSource.metadata, .{ .allocate = .alloc_always });
        if (omitted) try Fields.remove(&fields, "media-metadata") else
            (try StaticWebPTestSource.member(&fields, "media-metadata")).* = .{ .array = std.json.Array.init(temp) };
        const bytes = try std.json.Stringify.valueAlloc(temp, fields, .{});
        for ([_]u8{ 3, 4, 5 }) |version| {
            const options: StaticWebPTestSource.Options = .{ .profile_version = version,
                .state = if (version == 5) .eligible else .unsupported, .metadata_bytes = bytes };
            const plain = try StaticWebPTestSource.make(temp, &ns, options, false);
            const stream = try StaticWebPTestSource.make(temp, &ns, options, true);
            try ResponseEpochTestSource.compatibility(a, stream, &ns);
            var left = try ResponseEpochTestSource.init(a, plain, &ns, false, false); defer left.deinit();
            var right = try ResponseEpochTestSource.init(a, stream, &ns, true, false); defer right.deinit();
            try std.testing.expectEqualDeep(left.records, right.records);
            try std.testing.expectEqual(@as(usize, if (version == 5) 1 else 0), left.records.len);
            for ([_]*const Registry{ &left, &right }) |registry| {
                try std.testing.expectEqual(@as(?u32, if (version == 5) 350 else null), try Registry.resolveWidthLimit(registry, a, TestSource.file, .thumbnail));
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, if (version == 5) .requested_fit else null), try Registry.resolve(registry, a, TestSource.file, .thumbnail, 250, null));
            }
            if (version != 5) {
                const forged = try StaticWebPTestSource.make(temp, &ns, .{ .profile_version = version, .metadata_bytes = bytes }, false);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, forged, &ns, false, false));
            }
        }
        var image: Value = .{ .object = .empty };
        try image.object.put(temp, "metadata", fields);
        const Check = struct { fn run(allocator: A, value: Value) !void { try staticWebPAxes(allocator, value, 350, 350); } };
        try std.testing.checkAllAllocationFailures(a, Check.run, .{image});
    }
    for (0..12) |mode| {
        var fields = try std.json.parseFromSliceLeaky(Value, temp, StaticWebPTestSource.metadata, .{ .allocate = .alloc_always });
        switch (mode) {
            0 => (try StaticWebPTestSource.member(&fields, "media-metadata")).* = .{ .null = {} },
            1 => (try StaticWebPTestSource.member(&fields, "media-metadata")).* = .{ .object = .empty },
            2 => try fields.array.append(fields.array.items[5]),
            3, 4, 5 => {
                const nested = try StaticWebPTestSource.member(&fields, "media-metadata");
                if (mode == 5) try nested.array.append(nested.array.items[0]) else {
                    var entry: Value = .{ .object = .empty };
                    try entry.object.put(temp, "name", .{ .string = if (mode == 3) "errors" else "warnings" });
                    try entry.object.put(temp, "value", .{ .array = std.json.Array.init(temp) });
                    try nested.array.append(entry);
                }
            },
            6, 7 => (try StaticWebPTestSource.member(try StaticWebPTestSource.member(&fields, "media-metadata"), "Orientation")).* = if (mode == 6) .{ .integer = 6 } else .{ .string = "1" },
            8...11 => {
                try Fields.remove(&fields, "media-metadata");
                try Fields.remove(&fields, switch (mode) { 8 => "animated", 9 => "metadata", 10 => "width", else => "height" });
            },
            else => unreachable,
        }
        const bytes = try std.json.Stringify.valueAlloc(temp, fields, .{});
        for ([_]bool{ false, true }) |streamed| {
            const honest = try StaticWebPTestSource.make(temp, &ns, .{ .state = .unsupported, .metadata_bytes = bytes }, streamed);
            var registry = try ResponseEpochTestSource.init(a, honest, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqual(@as(usize, 0), registry.records.len);
            const forged = try StaticWebPTestSource.make(temp, &ns, .{ .metadata_bytes = bytes }, streamed);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, forged, &ns, streamed, false));
        }
    }
}


test "canonical file identity rejects cyclic invented and mismatched raw alias authority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try TestSource.namespace(a);
    defer ns.deinit();
    for ([_][]const u8{ "cycle", "invented", "mismatched" }) |mode| {
        const input = try FileTestSource.make(a, &ns, false);
        var doc = try std.json.parseFromSliceLeaky(FilesDocument, a, input.projection, .{ .allocate = .alloc_always });
        var batches = try std.json.parseFromSliceLeaky(RawFileBatches, a, input.raw, .{ .allocate = .alloc_always });
        var response = try std.json.parseFromSliceLeaky(Value, a, batches.batches[0].response, .{ .allocate = .alloc_always });
        const alias = "Sary:Captured requested alias.svg";
        const records = try a.dupe(FileFact, doc.records);
        records[0].requested_file = alias;
        doc.records = records;
        const items = try a.dupe(RawFileBatch, batches.batches);
        items[0].requests = &.{alias};
        const query = response.object.getPtr("query").?;
        if (equal(mode, "mismatched")) {
            const pages = query.object.getPtr("pages").?;
            try pages.array.items[0].object.put(a, "title", .{ .string = alias });
            try pages.array.items[0].object.getPtr("imageinfo").?.array.items[0].object.put(a, "canonicaltitle", .{ .string = "Sary:Invented canonical.svg" });
        } else {
            const mapping = if (equal(mode, "cycle"))
                "[{\"from\":\"Sary:Captured requested alias.svg\",\"to\":\"Sary:Other alias.svg\"},{\"from\":\"Sary:Other alias.svg\",\"to\":\"Sary:Captured requested alias.svg\"}]"
            else "[{\"from\":\"Sary:Captured requested alias.svg\",\"to\":\"Sary:Absent raw page.svg\"}]";
            const redirects = try std.json.parseFromSliceLeaky(Value, a, mapping, .{});
            try query.object.put(a, "redirects", redirects);
        }
        items[0].response = try std.json.Stringify.valueAlloc(a, response, .{});
        batches.batches = items;
        const raw = try std.json.Stringify.valueAlloc(a, batches, .{});
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        doc.raw_sha256 = &hex;
        const projection = try std.json.Stringify.valueAlloc(a, doc, .{});
        try std.testing.expectError(invalid, Registry.init(a, projection, raw, TestSource.site, &ns, accepted_core, generator_sha256));
    }
}

test "captured omega SVG axes retain bare frame caption actions media and complete codec" {
    const Shape = struct {
        fn spansText(a: A, out: *std.ArrayList(u8), spans: anytype) !void {
            for (spans) |span| {
                try std.testing.expect(span.image == null);
                try out.appendSlice(a, span.text);
                if (comptime @hasField(@TypeOf(span), "trail")) try out.appendSlice(a, span.trail);
            }
        }
        fn check(a: A, blocks: anytype, file: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 1), blocks.len);
            try std.testing.expect(blocks[0].kind == .paragraph and blocks[0].table == null and blocks[0].figure == null);
            const parts = blocks[0].flow orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(usize, 2), parts.len);
            try std.testing.expect(parts[0].kind == .figure and parts[1].kind == .@"inline");
            const figure = parts[0].figure orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(types.FigureFormat.framed, figure.format);
            try std.testing.expectEqual(types.FigureSizingPolicy.intrinsic, figure.content.image.sizing);
            const span = figure.content.image.span;
            const image = span.image orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(file, image.file);
            try std.testing.expect(image.width_px == null and image.height_px == null and !image.border);
            try std.testing.expect(span.kind == .link);
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "File:{s}", .{file}), span.target);
            try std.testing.expectEqual(types.FigurePlacement.float_right, figure.placement);
            try std.testing.expectEqual(types.FigureClear.right, figure.clear);
            try std.testing.expect(figure.frame_border.kind == .solid and figure.image_border.kind == .solid);
            try std.testing.expectEqual(@as(f32, 1), figure.frame_border.width.?.value);
            try std.testing.expectEqual(types.StyleLengthUnit.px, figure.frame_border.width.?.unit);
            try std.testing.expectEqual(@as(f32, 3), figure.image_insets.top.value);
            try std.testing.expectEqual(@as(f32, 6), figure.caption_padding.bottom.value);
            try std.testing.expectEqual(@as(?types.CellTextAlign, .left), figure.caption_text_align);
            var caption: std.ArrayList(u8) = .empty; defer caption.deinit(a);
            if (figure.caption_blocks) |children| {
                for (children) |child| {
                    try std.testing.expect(child.kind == .paragraph and child.table == null and child.figure == null);
                    try spansText(a, &caption, child.spans);
                    if (child.flow) |flow| for (flow) |part| {
                        try std.testing.expect(part.kind == .@"inline");
                        try spansText(a, &caption, part.spans);
                    };
                }
            } else try spansText(a, &caption, figure.caption);
            try std.testing.expectEqualStrings("Ωμέγα", caption.items);
            var following: std.ArrayList(u8) = .empty; defer following.deinit(a);
            try spansText(a, &following, parts[1].spans);
            try std.testing.expectEqualStrings(" After next", following.items);
            var links: usize = 0;
            for (parts[1].spans) |value| if (value.target.len != 0) {
                links += 1;
                try std.testing.expect(value.kind == .link);
                try std.testing.expectEqualStrings("Next", value.target);
                try std.testing.expectEqualStrings("next", value.text);
            };
            try std.testing.expectEqual(@as(usize, 1), links);
        }
    };
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var source_arena = std.heap.ArenaAllocator.init(a); var source_live = true; defer if (source_live) source_arena.deinit();
    const captured = try std.json.parseFromSliceLeaky(Value, source_arena.allocator(),
        @embedFile("testdata/el-current-image-sizing/file-info-405.json"), .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("db766c01bfb81b2d3f1156a4be71cea3ab26c028", try string(captured, "sha1"));
    try std.testing.expectEqualStrings("2009-02-26T22:25:59Z", try string(captured, "timestamp"));
    try std.testing.expectEqualStrings("image/svg+xml", try string(captured, "mime"));
    try std.testing.expectEqualStrings("DRAWING", try string(captured, "mediatype"));
    try std.testing.expectEqual(@as(u32, 150), try positive(captured, "width"));
    try std.testing.expectEqual(@as(u32, 200), try positive(captured, "height"));
    // A controlled complete Registry replay uses the exact captured dimensions
    // and metadata; the real ordinary page remains a separate Writer obligation.
    const input = try GifGeometryTestSource.make(source_arena.allocator(), &ns, .{
        .mime = try string(captured, "mime"), .mediatype = try string(captured, "mediatype"),
        .width = try positive(captured, "width"), .height = try positive(captured, "height"),
        .metadata = try std.json.Stringify.valueAlloc(source_arena.allocator(), try field(captured, "metadata"), .{}),
    });
    var registry = try StreamTestSource.init(a, try StreamTestSource.convert(source_arena.allocator(), input), &ns, 13); defer registry.deinit();
    source_arena.deinit(); source_live = false;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var text_profile = try encoder.table_style_profile.parseAlloc(temp, ""); defer text_profile.deinit();
    const compiler = encoder.presentation_compile;
    var renderer: compiler.Renderer = .{ .a = temp, .context = .{ .namespace_catalog = &ns, .table_styles = &text_profile, .figure_sizing = .{ .ctx = &registry, .resolve_fn = Registry.resolve } } };
    try std.testing.expectEqual(@as(u32, 150), registry.records[0].original_width);
    try std.testing.expectEqual(@as(u32, 200), registry.records[0].original_height);
    const source = try std.fmt.allocPrint(temp, "[[{s}|frame|Ωμέγα]]\nAfter [[Next|next]]", .{TestSource.file});
    const blocks = try renderer.renderBody(source);
    const file = ns.ofTitle(TestSource.file).text;
    try Shape.check(temp, blocks, file);
    const Section = struct { level: u8 = 2, title: []const u8 = "English", blocks: []const compiler.Block };
    const sections = [_]Section{.{ .blocks = blocks }};
    const bytes = try encoder.presentation_codec.encodeBuildAlloc(temp, &[_]compiler.Span{}, &sections, types.Layout{}, try renderer.finishReferences(), renderer.media.items);
    const stored = try encoder.presentation_codec.decodeAlloc(temp, bytes, "frame", .language, .{ .code = "en", .heading = "English" });
    try std.testing.expectEqualSlices(u8, bytes, try encoder.presentation_codec.encodeAlloc(temp, stored));
    try std.testing.expectEqual(@as(usize, 1), stored.entry.sections.len);
    try Shape.check(temp, stored.entry.sections[0].blocks, file);
    try std.testing.expectEqual(@as(usize, 1), stored.entry.media.len);
    try std.testing.expectEqualStrings(file, stored.entry.media[0].file);
    try std.testing.expect(stored.entry.media[0].kind == .image);
    try std.testing.expectEqualStrings("Ωμέγα", stored.entry.media[0].caption);
    try std.testing.expectEqual(@as(usize, 0), stored.entry.references.len);
    for ([_][]const u8{ "frame|150px|caption", "frame|x153px|caption", "frame|300x153px|caption", "frame|upright|caption" }) |options| {
        var refused: compiler.Renderer = .{ .a = temp, .context = .{ .namespace_catalog = &ns, .table_styles = &text_profile, .figure_sizing = .{ .ctx = &registry, .resolve_fn = Registry.resolve } } };
        try std.testing.expectError(error.UncompiledPresentation, refused.renderBody(try std.fmt.allocPrint(temp, "[[{s}|{s}]]", .{TestSource.file, options})));
    }
}

test "bare SVG frame refuses unauthenticated records foreign files and authored dimensions" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const fixture = try FileTestSource.make(arena.allocator(), &ns, false);
    var registry = try Registry.init(a, fixture.projection, fixture.raw, TestSource.site, &ns, accepted_core, generator_sha256); defer registry.deinit();
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .intrinsic), try Registry.resolve(&registry, a, TestSource.file, .framed, null, null));
    const native_width = registry.records[0].original_width;
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .intrinsic), try Registry.resolveWriter(&registry, a, TestSource.file, .framed, native_width, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveWriter(&registry, a, TestSource.file, .framed, native_width - 1, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveWriter(&registry, a, TestSource.file, .framed, native_width, 200));
    for ([_]struct { width: ?u32, height: ?u32 }{ .{ .width = 150, .height = null }, .{ .width = null, .height = 200 }, .{ .width = 150, .height = 200 } }) |axes|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, axes.width, axes.height));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "Foreign.svg", .framed, null, null));
    registry.file_authority = false;
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, null, null));
    registry.file_authority = true;
    registry.height_bound_records = &.{};
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .framed, null, null));
}

test "retained bathysphere TIFF page text requires explicit v7 and exact singleton metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const bytes = @embedFile("testdata/el-current-image-sizing/file-info-248.json");
    const actual = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    try std.testing.expectEqualStrings("3085d03c59348873d4e5f5dd3716376b42f4eb42", try string(actual, "sha1"));
    try tiffPageAxesIn(a, actual, 1854, 2607, true, true);
    try std.testing.expectError(invalid, tiffPageAxes(a, actual, 1854, 2607, true));
    try std.testing.expectError(invalid, tiffPageAxesIn(a, actual, 1854, 2607, false, true));
    for ([_][]const u8{ "", "0", "01", "+1", " 1", "1 ", "1.0", "1e0", "2" }) |bad| {
        var changed = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        const metadata = changed.object.getPtr("metadata").?;
        const pages = try TiffTestSource.named(metadata, "page_data");
        (try TiffTestSource.named(pages.array.items[0].object.getPtr("value").?, "page")).* = .{ .string = bad };
        try std.testing.expectError(invalid, tiffPageAxesIn(a, changed, 1854, 2607, true, true));
    }
    for ([_][]const u8{ "page_count", "first_page", "last_page" }) |name| {
        var changed = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
        (try TiffTestSource.named(changed.object.getPtr("metadata").?, name)).* = .{ .string = "1" };
        try std.testing.expectError(invalid, tiffPageAxesIn(a, changed, 1854, 2607, true, true));
    }
    try std.testing.expectError(invalid, tiffPageAxesIn(a, actual, 2607, 1854, true, true));
}

test "TIFF v7 page text replay preserves v6 unsupported facts and authenticates aggregate and stream" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const initial = try DecimalTiffTestSource.make(temp, &ns, false, "2420");
    var doc = try std.json.parseFromSliceLeaky(FilesDocument, temp, initial.projection, .{});
    const raw = try std.json.parseFromSliceLeaky(RawFileBatches, temp, initial.raw, .{});
    const batches = try temp.dupe(RawFileBatch, raw.batches);
    var response = try std.json.parseFromSliceLeaky(Value, temp, batches[0].response, .{ .allocate = .alloc_always });
    const image = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0].object.getPtr("imageinfo").?.array.items[0];
    const pages = try TiffTestSource.named(image.object.getPtr("metadata").?, "page_data");
    (try TiffTestSource.named(pages.array.items[0].object.getPtr("value").?, "page")).* = .{ .string = "1" };
    batches[0].response = try std.json.Stringify.valueAlloc(temp, response, .{});
    var fact = doc.records[0];
    for ([_][]const u8{ replay_contract_v3, replay_contract_v4, replay_contract_v6, replay_contract_v7 }) |contract| {
        const accepted = equal(contract, replay_contract_v7);
        fact.state = if (accepted) .eligible else .unsupported; doc.records = &.{fact};
        for ([_]bool{ false, true }) |streamed| {
            const input = try ResponseEpochTestSource.seal(temp, doc, batches, TestSource.site, streamed, contract);
            var registry = if (streamed) try StreamTestSource.init(a, input, &ns, 17)
                else try Registry.init(a, input.projection, input.raw, input.site, &ns, accepted_core, generator_sha256);
            defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, if (accepted) .requested_fit else null), try Registry.resolve(&registry, a, fact.canonical_file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolveDefaultTiffPage(&registry, a, fact.canonical_file, .thumbnail, 250, null));
            var wrong = fact; wrong.state = if (accepted) .unsupported else .eligible;
            var forged_doc = doc; forged_doc.records = &.{wrong};
            const forged = try ResponseEpochTestSource.seal(temp, forged_doc, batches, TestSource.site, streamed, contract);
            if (streamed) try std.testing.expectError(invalid, StreamTestSource.init(a, forged, &ns, 17))
            else try std.testing.expectError(invalid, Registry.init(a, forged.projection, forged.raw, forged.site, &ns, accepted_core, generator_sha256));
        }
    }
}


test "Figure stream diagnostic position identifies unread record without changing source errors" {
    for ([_]usize{ 1, 4, 65536 }) |chunk| {
        var source: StreamTestSource.Slice = .{ .bytes = "one\ntwo\n\n", .chunk = chunk };
        var input = source.input();
        try std.testing.expectEqual(@as(u64, 0), input.diagnosticPosition());
        const first = (try input.line(std.testing.allocator, 16)).?;
        defer std.testing.allocator.free(first);
        try std.testing.expectEqualStrings("one", first);
        try std.testing.expectEqual(@as(u64, 4), input.diagnosticPosition());
        const second = (try input.line(std.testing.allocator, 16)).?;
        defer std.testing.allocator.free(second);
        try std.testing.expectEqualStrings("two", second);
        const record_start = input.diagnosticPosition();
        try std.testing.expectEqual(@as(u64, 8), record_start);
        try std.testing.expectError(error.InvalidFigureSizingSource, input.line(std.testing.allocator, 16));
        try std.testing.expectEqual(@as(u64, 9), input.diagnosticPosition());
    }
}

const ObservedMediaVariantTestSource = struct {
    fn response(a: A, raw: []const u8, core: []const u8) ![]const u8 {
        var value = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
        const query = value.object.getPtr("query").?;
        if (!equal(try string(try field(query.*, "general"), "git-hash"), core)) return raw;
        const revisions = mediaVariant(core).?;
        for (query.object.getPtr("extensions").?.array.items) |*extension| {
            for (media_extensions, revisions) |pair, revision| {
                if (equal(try string(extension.*, "name"), pair[0])) try extension.object.put(a, "vcs-version", .{ .string = revision });
            }
        }
        return std.json.Stringify.valueAlloc(a, value, .{});
    }
    fn make(a: A, ns: *const namespaces.Registry, core: []const u8, streamed: bool) !ObservedSvgTestSource.Fixture {
        const base = try Wmf4EpochTestSource.width(a, ns, true, false, replay_contract_v3, core);
        var doc = try RegistrationEpochTestSource.document(a, base.projection);
        const revisions = mediaVariant(core).?;
        for (media_extensions, revisions) |pair, revision| try doc.source_profile.object.getPtr("media_extensions").?.object.put(a, pair[0], .{ .string = revision });
        const site = try response(a, base.site, core);
        var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(site, &hash, .{});
        try doc.source_profile.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower)) });
        const source = try std.json.parseFromSliceLeaky(RawFileBatches, a, base.raw, .{ .allocate = .alloc_always });
        const batches = try a.dupe(RawFileBatch, source.batches);
        for (batches) |*batch| batch.response = try response(a, batch.response, core);
        return ResponseEpochTestSource.seal(a, doc, batches, site, streamed, replay_contract_v3);
    }
};

test "observed complete media variants preserve normal aggregate and streamed sizing" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][]const u8{ "992ad5e3679f848254828e823860ba8b3ad3b39b", "bfe24921d500b20f2938fb8fe2a09cf5cac80161" }) |core| {
        const baseline = try Wmf4EpochTestSource.width(temp, &ns, true, false, replay_contract_v3, core);
        var original = try ResponseEpochTestSource.init(a, baseline, &ns, false, false); defer original.deinit();
        for ([_]bool{ false, true }) |streamed| {
            const input = try ObservedMediaVariantTestSource.make(temp, &ns, core, streamed);
            var registry = try ResponseEpochTestSource.init(a, input, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqualDeep(original.records, registry.records);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, 228));
        }
    }
}

test "observed media variants reject crossed sets and profile site substitution" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][]const u8{ "992ad5e3679f848254828e823860ba8b3ad3b39b", "bfe24921d500b20f2938fb8fe2a09cf5cac80161" }) |core| {
        const valid = try ObservedMediaVariantTestSource.make(temp, &ns, core, false);
        for (0..5) |mode| {
            var doc = try RegistrationEpochTestSource.document(temp, valid.projection);
            const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, valid.raw, .{ .allocate = .alloc_always });
            const batches = try temp.dupe(RawFileBatch, source.batches);
            var value = try std.json.parseFromSliceLeaky(Value, temp, batches[batches.len - 1].response, .{ .allocate = .alloc_always });
            const extensions = value.object.getPtr("query").?.object.getPtr("extensions").?;
            if (mode == 0) {
                for (wmf4_media_extensions) |pair| try doc.source_profile.object.getPtr("media_extensions").?.object.put(temp, pair[0], .{ .string = pair[1] });
            } else if (mode == 1 or mode == 2) {
                for (extensions.array.items) |*extension| if (equal(try string(extension.*, "name"), "TimedMediaHandler")) {
                    const wrong = if (mode == 2) "0000000000000000000000000000000000000000" else if (equal(core, "992ad5e3679f848254828e823860ba8b3ad3b39b")) "a27dbe9cdf6eb97e0e3fb9e8bc762a66b2d7b663" else "7755b61c361899ff83792940cf1eb20923a69bba";
                    try extension.object.put(temp, "vcs-version", .{ .string = wrong });
                };
            } else if (mode == 3) {
                try extensions.array.append(extensions.array.items[0]);
            } else {
                _ = extensions.array.orderedRemove(0);
            }
            batches[batches.len - 1].response = try std.json.Stringify.valueAlloc(temp, value, .{});
            for ([_]bool{ false, true }) |streamed| {
                const bad = try ResponseEpochTestSource.seal(temp, doc, batches, valid.site, streamed, replay_contract_v3);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
            }
        }
    }
}

test "retained AS KW media registrations retain exact complete inventories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    inline for (.{ @embedFile("testdata/observed-media-registrations/aswiktionary/figure-sizing.site.json"), @embedFile("testdata/observed-media-registrations/kwwiktionary/figure-sizing.site.json") }) |raw| {
        const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
        const query = try field(value, "query");
        const core = try string(try field(query, "general"), "git-hash");
        var expected: Value = .{ .object = .empty };
        for (media_extensions, mediaVariant(core).?) |pair, revision| try expected.object.put(a, pair[0], .{ .string = revision });
        _ = try mediaRegistration(query, try mediaProfileSet(expected));
        try expected.object.put(a, "TimedMediaHandler", .{ .string = "740f9aee79a2ed80dee5957cd6b9cbe9d0fc6fad" });
        try std.testing.expectError(invalid, mediaRegistration(query, try mediaProfileSet(expected)));
    }
}


test "same core TIFF companion requires its exact parent media registration set" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    const tiff = try TiffCompanionTestSource.make(temp, &ns, true);
    const fixture = ObservedSvgTestSource.Fixture{ .projection = tiff.projection, .raw = tiff.raw, .site = TestSource.site };
    const original = try RegistrationEpochTestSource.rebind(temp, &ns, fixture, current_core, &.{current_core}, false, replay_contract_v3);
    const doc = try RegistrationEpochTestSource.document(temp, original.projection);
    const parsed = try std.json.parseFromSliceLeaky(RawFileBatches, temp, original.raw, .{});
    for ([_][]const u8{ "992ad5e3679f848254828e823860ba8b3ad3b39b", "bfe24921d500b20f2938fb8fe2a09cf5cac80161" }) |core| {
        const batches = try temp.dupe(RawFileBatch, parsed.batches);
        batches[0].response = try ObservedMediaVariantTestSource.response(temp, try Wmf4EpochTestSource.response(temp, batches[0].response, core), core);
        const baseline_companion = try Wmf4EpochTestSource.response(temp, batches[0].tiff_metadata_response.?, core);
        const current_companion = try ObservedMediaVariantTestSource.response(temp, baseline_companion, core);
        for ([_]bool{ false, true }) |streamed| {
            batches[0].tiff_metadata_response = current_companion;
            const good = try ResponseEpochTestSource.seal(temp, doc, batches, original.site, streamed, replay_contract_v3);
            var registry = try ResponseEpochTestSource.init(a, good, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TiffCompanionTestSource.file, .thumbnail, 250, null));
            batches[0].tiff_metadata_response = baseline_companion;
            const bad = try ResponseEpochTestSource.seal(temp, doc, batches, original.site, streamed, replay_contract_v3);
            try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
        }
    }
}

test "core6c5 complete media set preserves normal aggregate and streamed sizing" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][]const u8{ "6c5fe215cf45da0b1448e7ece41bde087e7ef4e2" }) |core| {
        const baseline = try Wmf4EpochTestSource.width(temp, &ns, true, false, replay_contract_v3, core);
        var original = try ResponseEpochTestSource.init(a, baseline, &ns, false, false); defer original.deinit();
        for ([_]bool{ false, true }) |streamed| {
            const input = try ObservedMediaVariantTestSource.make(temp, &ns, core, streamed);
            var registry = try ResponseEpochTestSource.init(a, input, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqualDeep(original.records, registry.records);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, 228));
        }
    }
}

test "core6c5 media set rejects crossed sets and profile site substitution" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][]const u8{ "6c5fe215cf45da0b1448e7ece41bde087e7ef4e2" }) |core| {
        const valid = try ObservedMediaVariantTestSource.make(temp, &ns, core, false);
        for (0..5) |mode| {
            var doc = try RegistrationEpochTestSource.document(temp, valid.projection);
            const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, valid.raw, .{ .allocate = .alloc_always });
            const batches = try temp.dupe(RawFileBatch, source.batches);
            var value = try std.json.parseFromSliceLeaky(Value, temp, batches[batches.len - 1].response, .{ .allocate = .alloc_always });
            const extensions = value.object.getPtr("query").?.object.getPtr("extensions").?;
            if (mode == 0) {
                for (wmf4_media_extensions) |pair| try doc.source_profile.object.getPtr("media_extensions").?.object.put(temp, pair[0], .{ .string = pair[1] });
            } else if (mode == 1 or mode == 2) {
                for (extensions.array.items) |*extension| if (equal(try string(extension.*, "name"), "TimedMediaHandler")) {
                    const wrong = if (mode == 2) "0000000000000000000000000000000000000000" else "a27dbe9cdf6eb97e0e3fb9e8bc762a66b2d7b663";
                    try extension.object.put(temp, "vcs-version", .{ .string = wrong });
                };
            } else if (mode == 3) {
                try extensions.array.append(extensions.array.items[0]);
            } else {
                _ = extensions.array.orderedRemove(0);
            }
            batches[batches.len - 1].response = try std.json.Stringify.valueAlloc(temp, value, .{});
            for ([_]bool{ false, true }) |streamed| {
                const bad = try ResponseEpochTestSource.seal(temp, doc, batches, valid.site, streamed, replay_contract_v3);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
            }
        }
    }
}


test "retained TCY core6c5 media inventory keeps exact complete registration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const raw = @embedFile("testdata/core6c5/tcy-file-response.json");
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
    try std.testing.expectEqualStrings("5d2ae55c48f287e79604c7b15bd7334310e7bfb10ebc235dd6ca94dc91246a2b", &std.fmt.bytesToHex(hash, .lower));
    const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    const query = try field(value, "query");
    const site_general = try field(query, "general");
    const core = try string(site_general, "git-hash");
    try std.testing.expectEqualStrings("6c5fe215cf45da0b1448e7ece41bde087e7ef4e2", core);
    try std.testing.expectEqualStrings("tcywiktionary", try string(site_general, "wikiid"));
    try std.testing.expectEqualStrings("MediaWiki 1.48.0-wmf.5", try string(site_general, "generator"));
    var expected: Value = .{ .object = .empty };
    for (media_extensions, mediaVariant(core).?) |pair, revision| try expected.object.put(a, pair[0], .{ .string = revision });
    _ = try mediaRegistration(query, try mediaProfileSet(expected));
    try expected.object.put(a, "TimedMediaHandler", .{ .string = "a27dbe9cdf6eb97e0e3fb9e8bc762a66b2d7b663" });
    try std.testing.expectError(invalid, mediaRegistration(query, try mediaProfileSet(expected)));
}

test "ET coref03 complete media set preserves normal aggregate and streamed sizing" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][]const u8{ "f03f1fdaa2d112807b6ce63170eb50e86de615bd" }) |core| {
        const baseline = try Wmf4EpochTestSource.width(temp, &ns, true, false, replay_contract_v3, core);
        var original = try ResponseEpochTestSource.init(a, baseline, &ns, false, false); defer original.deinit();
        for ([_]bool{ false, true }) |streamed| {
            const input = try ObservedMediaVariantTestSource.make(temp, &ns, core, streamed);
            var registry = try ResponseEpochTestSource.init(a, input, &ns, streamed, false); defer registry.deinit();
            try std.testing.expectEqualDeep(original.records, registry.records);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, null));
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, TestSource.file, .thumbnail, 250, 228));
        }
    }
}

test "ET coref03 media set rejects crossed sets and profile site substitution" {
    const a = std.testing.allocator;
    var ns = try TestSource.namespace(a); defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    for ([_][]const u8{ "f03f1fdaa2d112807b6ce63170eb50e86de615bd" }) |core| {
        const valid = try ObservedMediaVariantTestSource.make(temp, &ns, core, false);
        for (0..5) |mode| {
            var doc = try RegistrationEpochTestSource.document(temp, valid.projection);
            const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, valid.raw, .{ .allocate = .alloc_always });
            const batches = try temp.dupe(RawFileBatch, source.batches);
            var value = try std.json.parseFromSliceLeaky(Value, temp, batches[batches.len - 1].response, .{ .allocate = .alloc_always });
            const extensions = value.object.getPtr("query").?.object.getPtr("extensions").?;
            if (mode == 0) {
                for (wmf4_media_extensions) |pair| try doc.source_profile.object.getPtr("media_extensions").?.object.put(temp, pair[0], .{ .string = pair[1] });
            } else if (mode == 1 or mode == 2) {
                for (extensions.array.items) |*extension| if (equal(try string(extension.*, "name"), "TimedMediaHandler")) {
                    const wrong = if (mode == 2) "0000000000000000000000000000000000000000" else "a27dbe9cdf6eb97e0e3fb9e8bc762a66b2d7b663";
                    try extension.object.put(temp, "vcs-version", .{ .string = wrong });
                };
            } else if (mode == 3) {
                try extensions.array.append(extensions.array.items[0]);
            } else {
                _ = extensions.array.orderedRemove(0);
            }
            batches[batches.len - 1].response = try std.json.Stringify.valueAlloc(temp, value, .{});
            for ([_]bool{ false, true }) |streamed| {
                const bad = try ResponseEpochTestSource.seal(temp, doc, batches, valid.site, streamed, replay_contract_v3);
                try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, bad, &ns, streamed, false));
            }
        }
    }
}


test "retained ET coref03 media inventory keeps exact complete registration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit(); const a = arena.allocator();
    const raw = @embedFile("testdata/et-coref03/file-response.json");
    var hash: [32]u8 = undefined; std.crypto.hash.sha2.Sha256.hash(raw, &hash, .{});
    try std.testing.expectEqualStrings("0ea98f77ec96ac4a9c9fbca8f65a58600a1ec70f0e72c464fc040cca3edd2bf1", &std.fmt.bytesToHex(hash, .lower));
    const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    const query = try field(value, "query");
    const site_general = try field(query, "general");
    const core = try string(site_general, "git-hash");
    try std.testing.expectEqualStrings("f03f1fdaa2d112807b6ce63170eb50e86de615bd", core);
    try std.testing.expectEqualStrings("etwiktionary", try string(site_general, "wikiid"));
    try std.testing.expectEqualStrings("MediaWiki 1.48.0-wmf.5", try string(site_general, "generator"));
    var expected: Value = .{ .object = .empty };
    for (media_extensions, mediaVariant(core).?) |pair, revision| try expected.object.put(a, pair[0], .{ .string = revision });
    _ = try mediaRegistration(query, try mediaProfileSet(expected));
    try expected.object.put(a, "TimedMediaHandler", .{ .string = "a27dbe9cdf6eb97e0e3fb9e8bc762a66b2d7b663" });
    try std.testing.expectError(invalid, mediaRegistration(query, try mediaProfileSet(expected)));
}

const D191RetainedTest = struct {
    const f03 = "f03f1fdaa2d112807b6ce63170eb50e86de615bd";
    const input: ResponseEpochTestSource.Fixture = .{
        .projection = @embedFile("testdata/d191-consumer/et-projection.json"),
        .raw = @embedFile("testdata/d191-consumer/et-raw.json"),
        .site = @embedFile("testdata/d191-consumer/et-site.json"),
    };
    fn document(a: A) !FilesDocument {
        const value = try std.json.parseFromSliceLeaky(Value, a, input.projection, .{ .allocate = .alloc_always });
        return std.json.parseFromValueLeaky(FilesDocument, a, try replayDocumentShape(a, value), .{ .allocate = .alloc_always });
    }
    fn init(a: A, fixture: ResponseEpochTestSource.Fixture, ns: *const namespaces.Registry, streamed: bool, source_core: []const u8) !Registry {
        if (!streamed) return Registry.init(a, fixture.projection, fixture.raw, fixture.site, ns, source_core, generator_sha256);
        var p = StreamTestSource.Slice{ .bytes = fixture.projection, .chunk = 173 };
        var r = StreamTestSource.Slice{ .bytes = fixture.raw, .chunk = 197 };
        var projection = p.input(); var raw = r.input();
        var result = try Registry.initStream(a, &projection, &raw, fixture.site, ns, source_core);
        errdefer result.deinit();
        try std.testing.expect(projection.digest != null and raw.digest != null);
        return result;
    }
    fn v5(a: A, value: *Value) !void {
        try value.object.put(a, "kind", .{ .string = "wikimedia-imagehandler-v5" });
        try value.object.put(a, "webp_handler_core_revision", .{ .string = current_core });
        try value.object.put(a, "webp_handler_sha256", .{ .string = "4a3fa93de539a2a13ce9cc9475af5e3e45037a5a576cac2df21139120593fe5a" });
        try value.object.getPtr("handler_families").?.object.put(a, webp_handler.mime,
            try std.json.parseFromSliceLeaky(Value, a, "{\"handler_class\":\"MediaWiki\\\\Media\\\\WebPHandler\",\"mediatype\":\"BITMAP\"}", .{}));
    }
};

test "d191 retained mixed ET 101 facts preserve aggregate stream and exact width authority" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/d191-consumer/et-namespace.tsv")); defer ns.deinit();
    const doc = try D191RetainedTest.document(temp);
    const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, D191RetainedTest.input.raw, .{ .allocate = .alloc_always });
    try std.testing.expectEqual(@as(usize, 101), doc.records.len);
    try std.testing.expectEqual(@as(usize, 3), source.batches.len);
    for (source.batches, [_]usize{ 1, 50, 50 }, 0..) |batch, expected, index| {
        try std.testing.expectEqual(expected, batch.requests.len);
        const value = try std.json.parseFromSliceLeaky(Value, temp, batch.response, .{});
        try std.testing.expectEqualStrings(if (index == 0) D191RetainedTest.f03 else d191_core,
            try string(try field(try field(value, "query"), "general"), "git-hash"));
    }
    var original = try D191RetainedTest.init(a, D191RetainedTest.input, &ns, false, D191RetainedTest.f03); defer original.deinit();
    const streamed = try ResponseEpochTestSource.seal(temp, doc, source.batches, D191RetainedTest.input.site, true, replay_contract_v6);
    var replayed = try D191RetainedTest.init(a, streamed, &ns, true, D191RetainedTest.f03); defer replayed.deinit();
    try std.testing.expectEqualDeep(original.records, replayed.records);
    try std.testing.expectEqualDeep(original.resolved_files, replayed.resolved_files);
    var eligible: usize = 0;
    for (doc.records) |fact| {
        if (fact.state == .eligible) {
            eligible += 1;
            const width = @min(fact.original_width, 180);
            for ([_]*Registry{ &original, &replayed }) |registry| {
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(registry, a, fact.requested_file, .thumbnail, width, null));
                // SVG has a separately source-proved upfit rule; bitmap bounds stay exact.
                if (!equal(fact.mime, "image/svg+xml"))
                    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(registry, a, fact.requested_file, .thumbnail, fact.original_width + 1, null));
            }
        } else if (fact.state == .missing) {
            try std.testing.expect(try Registry.isMissingFile(&original, a, fact.requested_file));
            try std.testing.expect(try Registry.isMissingFile(&replayed, a, fact.requested_file));
        }
    }
    try std.testing.expect(eligible > 0);
}

test "d191 mixed response rejects unknown epochs legacy profiles and incomplete or old media sets" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/d191-consumer/et-namespace.tsv")); defer ns.deinit();
    for (0..7) |mode| {
        var doc = try D191RetainedTest.document(temp);
        const source = try std.json.parseFromSliceLeaky(RawFileBatches, temp, D191RetainedTest.input.raw, .{ .allocate = .alloc_always });
        const batches = try temp.dupe(RawFileBatch, source.batches);
        var response = try std.json.parseFromSliceLeaky(Value, temp, batches[1].response, .{ .allocate = .alloc_always });
        const query = response.object.getPtr("query").?;
        const extensions = query.object.getPtr("extensions").?;
        if (mode == 0) {
            try query.object.getPtr("general").?.object.put(temp, "git-hash", .{ .string = "0000000000000000000000000000000000000000" });
        } else if (mode == 1) {
            // A complete previously known WMF set is not the observed d191 set.
            for (extensions.array.items) |*extension| for (wmf4_media_extensions) |pair| {
                if (equal(try string(extension.*, "name"), pair[0])) try extension.object.put(temp, "vcs-version", .{ .string = pair[1] });
            };
        } else if (mode == 2 or mode == 3 or mode == 4) {
            var found: ?usize = null;
            for (extensions.array.items, 0..) |extension, index| if (equal(try string(extension, "name"), "TimedMediaHandler")) { found = index; break; };
            const index = found orelse return error.TestUnexpectedResult;
            if (mode == 2) _ = extensions.array.orderedRemove(index)
            else if (mode == 3) try extensions.array.append(extensions.array.items[index])
            else try extensions.array.items[index].object.put(temp, "vcs-version", .{ .string = "0000000000000000000000000000000000000000" });
        } else if (mode == 5) {
            try D191RetainedTest.v5(temp, &doc.source_profile);
            // This is a valid historical f03 V5 header; the d191 child must veto it.
            try profile(doc.source_profile, D191RetainedTest.input.site, D191RetainedTest.f03, "", null);
        } else {
            try doc.source_profile.object.put(temp, "kind", .{ .string = "wikimedia-imagehandler-v3" });
        }
        batches[1].response = try std.json.Stringify.valueAlloc(temp, response, .{});
        for ([_]bool{ false, true }) |streamed| {
            const bad = try ResponseEpochTestSource.seal(temp, doc, batches, D191RetainedTest.input.site, streamed, replay_contract_v6);
            try std.testing.expectError(invalid, D191RetainedTest.init(a, bad, &ns, streamed, D191RetainedTest.f03));
        }
    }
    var doc = try D191RetainedTest.document(temp);
    try std.testing.expect(d191Profile(d191_core, doc.source_profile));
    try D191RetainedTest.v5(temp, &doc.source_profile);
    try std.testing.expect(!d191Profile(d191_core, doc.source_profile));
    // A d191 defaults source cannot acquire a V5 grant from a historical anchor.
    try std.testing.expectError(invalid, validateFileSource(temp, doc, doc.records.len, 3, D191RetainedTest.input.site, &ns, .{ .core = d191_core }, true, true));
    try doc.source_profile.object.put(temp, "kind", .{ .string = "wikimedia-imagehandler-v3" });
    try std.testing.expect(!d191Profile(d191_core, doc.source_profile));
}

test "Serbian WMF5 ordinary ImageInfo uses the exact selected defaults in a v6 file replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actual_site = @embedFile("testdata/sr-imageinfo-87f/imageinfo-first.raw.json");
    const old = @embedFile("testdata/figure-page-observations/sr-fuhe-served-set/figure-siteinfo.raw.json");
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-page-observations/sr-fuhe-served-set/namespace-registry.tsv"));
    defer ns.deinit();
    var old_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(old, &old_hash, .{});
    const defaults: DefaultsSource = .{ .core = accepted_core, .sha256 = old_hash };
    var doc = try D191RetainedTest.document(a);
    doc.core_revision = wmf5_imageinfo_core;
    doc.wiki = ns.wiki;
    doc.content_language = ns.content_language;
    doc.namespace_registry_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(ns.source_sha256, .lower));
    doc.records = try std.json.parseFromSliceLeaky([]const FileFact, a, @embedFile("testdata/sr-imageinfo-87f/first-records.json"), .{});
    try std.testing.expectEqual(@as(usize, 50), doc.records.len);
    const titles = try a.alloc([]const u8, doc.records.len);
    for (doc.records, titles) |record, *title| title.* = record.requested_file;
    var site_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(actual_site, &site_hash, .{});
    try doc.source_profile.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(site_hash, .lower)) });
    try doc.source_profile.object.put(a, "selected_defaults_sha256", .{ .string = sr_selected_defaults });
    try doc.source_profile.object.put(a, "observed_defaults_response_sha256", .{ .string = sr_observed_defaults });
    const batches = &[_]RawFileBatch{.{ .requests = titles, .response = actual_site }};
    for ([_][]const u8{ replay_contract_v3, replay_contract_v6, replay_contract_v7 }) |contract| {
        const fixture = try ResponseEpochTestSource.seal(a, doc, batches, actual_site, true, contract);
        var p = StreamTestSource.Slice{ .bytes = fixture.projection, .chunk = 173 };
        var r = StreamTestSource.Slice{ .bytes = fixture.raw, .chunk = 197 };
        var projection = p.input();
        var raw = r.input();
        const checked = Registry.initStreamWithDefaults(a, &projection, &raw, actual_site, &ns, defaults);
        if (!equal(contract, replay_contract_v6)) {
            try std.testing.expectError(invalid, checked);
            continue;
        }
        var result = try checked;
        defer result.deinit();
        var eligible: usize = 0;
        for (doc.records) |record| if (record.state == .eligible) {
            eligible += 1;
            const width = @min(record.original_width, 180);
            try std.testing.expect((try Registry.resolve(&result, a, record.requested_file, .thumbnail, width, null)) == .requested_fit);
        };
        try std.testing.expect(eligible > 0);
    }
    const legacy = try ResponseEpochTestSource.seal(a, doc, batches, actual_site, false, replay_contract_v6);
    try std.testing.expectError(invalid, Registry.init(a, legacy.projection, legacy.raw, actual_site, &ns, accepted_core, generator_sha256));
    for ([_]DefaultsSource{ .{ .core = accepted_core }, .{ .core = accepted_core, .sha256 = site_hash },
        .{ .core = d191_core, .sha256 = old_hash }, .{ .core = wmf5_imageinfo_core, .sha256 = old_hash } }) |crossed|
        try std.testing.expectError(invalid, validateFileSource(a, doc, 50, 1, actual_site, &ns, crossed, true, true));
    try doc.source_profile.object.put(a, "observed_defaults_response_sha256", .{ .string = sr_selected_defaults });
    try std.testing.expectError(invalid, validateFileSource(a, doc, 50, 1, actual_site, &ns, defaults, true, true));
    try std.testing.expect(!responseEpoch(wmf5_imageinfo_core));
}

const SrWmf5SvgTestSource = struct {
    const site = @embedFile("testdata/sr-imageinfo-87f/imageinfo-first.raw.json");

    fn defaults() DefaultsSource {
        var defaults_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile("testdata/figure-page-observations/sr-fuhe-served-set/figure-siteinfo.raw.json"), &defaults_hash, .{});
        return .{ .core = accepted_core, .sha256 = defaults_hash };
    }

    fn document(a: A, ns: *const namespaces.Registry) !FilesDocument {
        var doc = try D191RetainedTest.document(a);
        doc.core_revision = wmf5_imageinfo_core;
        doc.wiki = ns.wiki;
        doc.content_language = ns.content_language;
        doc.namespace_registry_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(ns.source_sha256, .lower));
        var site_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(site, &site_hash, .{});
        try doc.source_profile.object.put(a, "site_raw_sha256", .{ .string = try a.dupe(u8, &std.fmt.bytesToHex(site_hash, .lower)) });
        try doc.source_profile.object.put(a, "selected_defaults_sha256", .{ .string = sr_selected_defaults });
        try doc.source_profile.object.put(a, "observed_defaults_response_sha256", .{ .string = sr_observed_defaults });
        return doc;
    }
};

test "Serbian WMF5 requires fresh response-bound SVG height occurrences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const site = SrWmf5SvgTestSource.site;
    const fresh = try std.json.parseFromSliceLeaky(RawFileBatch, a, @embedFile("testdata/sr-svg226/current-height-batch.json"), .{});
    const second = try std.json.parseFromSliceLeaky(RawFileBatch, a, @embedFile("testdata/sr-svg226/current-height-batch-651.json"), .{});
    const archive = std.mem.trimEnd(u8, @embedFile("testdata/sr-svg226/figure-sizing.raw.json"), "\n");
    const start = (std.mem.lastIndexOfScalar(u8, archive, '\n') orelse return error.MissingTestData) + 1;
    const saved = try std.json.parseFromSliceLeaky(RawFileBatch, a, archive[start..], .{});
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-page-observations/sr-fuhe-served-set/namespace-registry.tsv"));
    defer ns.deinit();
    const defaults = SrWmf5SvgTestSource.defaults();
    var doc = try SrWmf5SvgTestSource.document(a, &ns);

    const facts = try std.json.parseFromSliceLeaky([]const FileFact, a, @embedFile("testdata/sr-svg226/current-height-facts.json"), .{});
    try std.testing.expectEqual(@as(usize, 8), facts.len);
    const base = RawFileBatch{ .requests = fresh.requests, .response = fresh.response };
    const second_base = RawFileBatch{ .requests = second.requests, .response = second.response };
    try std.testing.expect(!try base.requiresFreshSvgReceipts(wmf5_imageinfo_core));
    try std.testing.expect(try fresh.requiresFreshSvgReceipts(wmf5_imageinfo_core));
    var width_only = base;
    width_only.observed_svg_width_px = 300;
    try std.testing.expect(!try width_only.requiresFreshSvgReceipts(wmf5_imageinfo_core));
    var jpeg_only = base;
    jpeg_only.jpeg_metadata_only = true;
    try std.testing.expectError(invalid, jpeg_only.requiresFreshSvgReceipts(wmf5_imageinfo_core));
    const Check = enum { exact, non_svg_fact, old_receipts, crossed_digest, mismatched_date, stale, wrong_weekday, historical_imageinfo };
    for ([_]Check{ .exact, .non_svg_fact, .old_receipts, .crossed_digest, .mismatched_date, .stale, .wrong_weekday, .historical_imageinfo }) |mode| {
        var supplement = fresh;
        doc.records = facts;
        switch (mode) {
            .non_svg_fact => {
                const altered = try a.dupe(FileFact, facts);
                altered[0].mime = "image/jpeg";
                altered[0].mediatype = "BITMAP";
                doc.records = altered;
            },
            .exact => {},
            .old_receipts => supplement.observed_svg_occurrences = saved.observed_svg_occurrences,
            .historical_imageinfo => supplement.response = saved.response,
            .crossed_digest, .mismatched_date, .stale, .wrong_weekday => {
                const observations = try a.dupe(RawSvgHeightObservation, fresh.observed_svg_occurrences.?);
                var receipt = try std.json.parseFromSliceLeaky(Value, a, observations[0].receipt, .{});
                if (mode == .crossed_digest) try receipt.object.put(a, "imageinfo_response_sha256", .{ .string = sr_selected_defaults });
                if (mode == .mismatched_date) try receipt.object.put(a, "observed_utc", .{ .string = "2027-01-02T03:04:05Z" });
                if (mode == .stale) try receipt.object.put(a, "observed_utc", .{ .string = "2020-01-02T03:04:05Z" });
                if (mode == .stale) try receipt.object.getPtr("headers").?.object.put(a, "date", .{ .string = "Thu, 02 Jan 2020 03:04:05 GMT" });
                if (mode == .wrong_weekday) {
                    const headers = receipt.object.getPtr("headers").?;
                    const date = try string(headers.*, "date");
                    const changed = try std.mem.concat(a, u8, &.{ if (equal(date[0..3], "Mon")) "Tue" else "Mon", date[3..] });
                    try headers.object.put(a, "date", .{ .string = changed });
                }
                observations[0].receipt = try std.json.Stringify.valueAlloc(a, receipt, .{});
                supplement.observed_svg_occurrences = observations;
            },
        }
        const input = try ResponseEpochTestSource.seal(a, doc, &.{ base, second_base, supplement, second }, site, true, replay_contract_v6);
        var p = StreamTestSource.Slice{ .bytes = input.projection, .chunk = 173 };
        var r = StreamTestSource.Slice{ .bytes = input.raw, .chunk = 197 };
        var projection = p.input();
        var raw = r.input();
        const checked = Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns, defaults);
        if (mode != .exact) {
            try std.testing.expectError(invalid, checked);
            continue;
        }
        var registry = try checked;
        defer registry.deinit();
        var contexts: usize = 0;
        for (facts) |fact| {
            for (fact.observed_svg_heights.?) |observation| {
                // Zaječar's x200px SVG is the genuine upfit: its 178px output
                // requires the enclosing logical width bound to round up to 179.
                const bound: u32 = if (equal(observation.title, "Зајечар")) 179 else fact.original_width;
                try std.testing.expectEqual(@as(?u32, bound), try Registry.resolveHeightOccurrence(&registry, a, ns.wiki, observation.title, fact.canonical_file, .thumbnail, observation.options, observation.height_px));
                try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(&registry, a, ns.wiki, "Other title", fact.canonical_file, .thumbnail, observation.options, observation.height_px));
                try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOnlyWidth(&registry, a, fact.canonical_file, .thumbnail, observation.height_px));
                contexts += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 9), contexts);
    }
}

test "Serbian WMF5 explicit SVG width requires the observed PNG thumbnail and original source axes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-page-observations/sr-fuhe-served-set/namespace-registry.tsv"));
    defer ns.deinit();
    const site = SrWmf5SvgTestSource.site;
    const name = "Датотека:Sun symbol.svg";
    const response = @embedFile("testdata/sr-imageinfo-87f/sun-width75.raw.json");
    const base = RawFileBatch{ .requests = &.{name}, .response = response };
    var doc = try SrWmf5SvgTestSource.document(a, &ns);
    doc.records = &.{.{ .requested_file = name, .canonical_file = name, .state = .eligible, .batch = 0,
        .file_sha1 = "5d2d872e22ff6862ef60a05507fd4ea511c60e60", .file_timestamp = "2023-08-25T11:17:37Z",
        .original_width = 16, .original_height = 16, .mime = "image/svg+xml", .mediatype = "DRAWING",
        .observed_svg_width_px = 75, .observed_batch = 1 }};
    const Check = enum { exact, missing_thumbmime, wrong_thumbmime, wrong_height, source_url, crossed_width };
    for ([_]Check{ .exact, .missing_thumbmime, .wrong_thumbmime, .wrong_height, .source_url, .crossed_width }) |mode| {
        var observed = base;
        observed.observed_svg_width_px = 75;
        if (mode != .exact) {
            var value = try std.json.parseFromSliceLeaky(Value, a, response, .{});
            const page = &value.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
            const thumb = &page.object.getPtr("imageinfo").?.array.items[0];
            switch (mode) {
                .exact => unreachable,
                .missing_thumbmime => _ = thumb.object.swapRemove("thumbmime"),
                .wrong_thumbmime => try thumb.object.put(a, "thumbmime", .{ .string = "image/jpeg" }),
                .wrong_height => try thumb.object.put(a, "thumbheight", .{ .integer = 74 }),
                .source_url => try thumb.object.put(a, "thumburl", try field(thumb.*, "url")),
                .crossed_width => observed.observed_svg_width_px = 76,
            }
            observed.response = try std.json.Stringify.valueAlloc(a, value, .{});
        }
        const input = try ResponseEpochTestSource.seal(a, doc, &.{ base, observed }, site, true, replay_contract_v6);
        var p = StreamTestSource.Slice{ .bytes = input.projection, .chunk = 173 };
        var r = StreamTestSource.Slice{ .bytes = input.raw, .chunk = 197 };
        var projection = p.input();
        var raw = r.input();
        const checked = Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns, SrWmf5SvgTestSource.defaults());
        if (mode != .exact) {
            try std.testing.expectError(invalid, checked);
            continue;
        }
        var registry = try checked;
        defer registry.deinit();
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, 75, null));
        try std.testing.expectEqual(@as(u32, 75), registry.records[0].width_px);
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveHeightOccurrence(&registry, a, ns.wiki, "Sun", name, .thumbnail, "x75px|thumb", 75));
    }
}

test "French WMF5 SVG and JPEG supplements replay only over the dated historical v6 base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-page-observations/fr-cauannos-alias/namespace-registry.tsv"));
    defer ns.deinit();
    const expected_bytes = try dump_source.decompressZstdBytesAlloc(a, @embedFile("testdata/fr-imageinfo-87f/expected-replay.json.zst"), 128 * 1024);
    const Expected = struct { raw_header: []const u8, projection_header: []const u8, records: []const FileFact };
    const expected = try std.json.parseFromSliceLeaky(Expected, a, expected_bytes, .{});
    const captured = @embedFile("testdata/fr-imageinfo-87f/selected-batches.jsonl");
    const raw = try std.mem.concat(a, u8, &.{ expected.raw_header, captured });
    var lines = std.mem.tokenizeScalar(u8, captured, '\n');
    var batches: [7]RawFileBatch = undefined;
    for (&batches) |*batch| {
        const value = try rawStreamRecordValue(a, lines.next() orelse return error.MissingTestData, true);
        batch.* = try std.json.parseFromValueLeaky(RawFileBatch, a, value, .{});
    }
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqual(@as(usize, 250), expected.records.len);
    const header_value = try std.json.parseFromSliceLeaky(Value, a, expected.projection_header, .{});
    const header = try std.json.parseFromValueLeaky(StreamHeader, a, try replayDocumentShape(a, header_value), .{});
    const doc: FilesDocument = .{ .schema = "wikidict.figure-sizing-files.v1", .wiki = header.wiki,
        .content_language = header.content_language, .core_revision = header.core_revision,
        .namespace_registry_sha256 = header.namespace_registry_sha256, .raw_sha256 = header.raw_sha256,
        .generator_sha256 = header.generator_sha256, .source_profile = header.source_profile, .records = expected.records };
    var projection: std.ArrayList(u8) = .empty;
    try projection.appendSlice(a, expected.projection_header);
    for (expected.records) |record| {
        try projection.appendSlice(a, try std.json.Stringify.valueAlloc(a, record, .{}));
        try projection.append(a, '\n');
    }
    const site = batches[0].response;
    var registry = try ResponseEpochTestSource.init(a, .{ .projection = projection.items, .raw = raw, .site = site }, &ns, true, false);
    defer registry.deinit();
    try std.testing.expect(try Registry.resolve(&registry, a, "Fichier:75 percent.svg", .thumbnail, 120, null) == .requested_fit);
    var measured: usize = 0;
    for (registry.records) |record| if (equal(record.canonical_file, "Fichier:75 percent.svg")) {
        try std.testing.expectEqualStrings("file-svg-observed-thumbnail-width", record.proof_kind);
        try std.testing.expectEqual(@as(u32, 120), record.width_px);
        measured += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), measured);
    for ([_]struct { title: []const u8, width: u32 }{
        .{ .title = "Fichier:Mouchoir.JPG", .width = 144 }, .{ .title = "Fichier:SO2 MOL.JPG", .width = 195 },
        .{ .title = "Fichier:Tetsuyas-Mont-Blanc-Dessert.jpg", .width = 126 },
        .{ .title = "Fichier:Table a couture nommee orphee.jpg", .width = 151 },
        .{ .title = "Fichier:table a couture nommee orphee.jpg", .width = 151 },
    }) |case| try std.testing.expectEqual(@as(?u32, case.width), try Registry.resolveWidthLimit(&registry, a, case.title, .thumbnail));

    const Check = enum { legacy, v7, base, html, tiff, registration, thumbmime, jpeg_size, jpeg_orientation, retarget };
    for ([_]Check{ .legacy, .v7, .base, .html, .tiff, .registration, .thumbmime, .jpeg_size, .jpeg_orientation, .retarget }) |mode| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        var changed = batches;
        switch (mode) {
            .legacy, .v7 => {},
            .base => changed[5].observed_svg_width_px = null,
            .html => { changed[5].observed_svg_width_px = null; changed[5].observed_svg_occurrences = &.{}; },
            .tiff => changed[5].tiff_metadata_response = changed[5].response,
            .registration, .thumbmime, .jpeg_size, .jpeg_orientation, .retarget => {
                const index: usize = switch (mode) { .jpeg_size, .jpeg_orientation => 6, else => 5 };
                var value = try std.json.parseFromSliceLeaky(Value, temp, changed[index].response, .{});
                const query = value.object.getPtr("query").?;
                const page = &query.object.getPtr("pages").?.array.items[0];
                const info = &page.object.getPtr("imageinfo").?.array.items[0];
                switch (mode) {
                    .registration => {
                        var replaced = false;
                        for (query.object.getPtr("extensions").?.array.items) |*extension| {
                            if (!equal(try string(extension.*, "name"), "PagedTiffHandler")) continue;
                            try extension.object.put(temp, "vcs-version", .{ .string = current_core });
                            replaced = true;
                        }
                        try std.testing.expect(replaced);
                    },
                    .thumbmime => try info.object.put(temp, "thumbmime", .{ .string = "image/jpeg" }),
                    .jpeg_size => try info.object.put(temp, "size", .{ .integer = 1234567 }),
                    .jpeg_orientation => {
                        const rotated = try std.json.parseFromSliceLeaky(Value, temp, "[{\"name\":\"Orientation\",\"value\":6}]", .{});
                        try info.object.put(temp, "metadata", rotated);
                    },
                    .retarget => {
                        const old_alias = "Fichier:table a couture nommee orphee.jpg";
                        changed[index].requests = &.{old_alias};
                        const redirects = try std.json.Stringify.valueAlloc(temp, .{.{ .from = old_alias, .to = try string(page.*, "title") }}, .{});
                        try query.object.put(temp, "redirects", try std.json.parseFromSliceLeaky(Value, temp, redirects, .{}));
                    },
                    else => unreachable,
                }
                changed[index].response = try std.json.Stringify.valueAlloc(temp, value, .{});
            },
        }
        const streamed = mode != .legacy;
        const input = try ResponseEpochTestSource.seal(temp, doc, &changed, site, streamed, if (mode == .v7) replay_contract_v7 else replay_contract_v6);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(temp, input, &ns, streamed, false));
    }
}

test "WMF5 dated Hungarian and Greek audio states and Greek Thai Italian English SVG widths replay through their original file profiles" {
    const Case = struct { wiki: []const u8, namespace: []const u8, base: []const RawFileBatch, fresh_count: usize,
        source_profile: Value, records: []const FileFact };
    var shared = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shared.deinit();
    const backing = shared.allocator();
    const source = try dump_source.decompressZstdBytesAlloc(backing, @embedFile("testdata/current-file-observations/historical-file-facts.json.zst"), 5 * 1024 * 1024);
    const cases = try std.json.parseFromSliceLeaky([]const Case, backing, source, .{});
    try std.testing.expectEqual(@as(usize, 5), cases.len);
    var current = std.mem.tokenizeScalar(u8, @embedFile("testdata/current-file-observations/observations.jsonl"), '\n');
    var widths: usize = 0;
    var audio: usize = 0;
    for (cases) |case| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var ns = try namespaces.Registry.init(a, case.namespace);
        defer ns.deinit();
        const batches = try a.alloc(RawFileBatch, case.base.len + case.fresh_count);
        @memcpy(batches[0..case.base.len], case.base);
        for (batches[case.base.len..]) |*batch| {
            const value = try rawStreamRecordValue(a, current.next() orelse return error.MissingTestData, true);
            batch.* = try std.json.parseFromValueLeaky(RawFileBatch, a, value, .{});
        }
        const doc: FilesDocument = .{ .schema = "wikidict.figure-sizing-files.v1", .wiki = case.wiki,
            .content_language = ns.content_language, .core_revision = current_core,
            .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower), .source_profile = case.source_profile,
            .generator_sha256 = file_generator_sha256, .raw_sha256 = "", .records = case.records };
        const site = batches[0].response;
        const input = try ResponseEpochTestSource.seal(a, doc, batches, site, true, replay_contract_v6);
        var registry = try ResponseEpochTestSource.init(a, input, &ns, true, false);
        defer registry.deinit();
        for (batches[case.base.len..]) |batch| for (batch.requests) |name| {
            if (batch.observed_svg_width_px) |width| {
                var found = false;
                for (registry.records) |record| {
                    if (!equal(record.canonical_file, name)) continue;
                    try std.testing.expectEqualStrings("file-svg-observed-thumbnail-width", record.proof_kind);
                    try std.testing.expectEqual(width, record.width_px);
                    found = true;
                }
                try std.testing.expect(found);
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, name, .thumbnail, width, null));
                widths += 1;
            } else {
                try std.testing.expectEqual(equal(case.wiki, "huwiktionary"), try Registry.isMissingFile(&registry, a, name));
                try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, name, .thumbnail));
                audio += 1;
            }
        };
        // Keep the projection and the genuine file revision fixed. Each altered
        // response is resealed so the ordinary decoder must reject its evidence.
        const index = case.base.len;
        const batch = batches[index];
        var response = try std.json.parseFromSliceLeaky(Value, a, batch.response, .{});
        const page = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
        if (equal(case.wiki, "huwiktionary")) {
            try std.testing.expect(page.object.swapRemove("missing"));
        } else if (equal(case.wiki, "elwiktionary")) {
            try page.object.put(a, "imagerepository", .{ .string = "local" });
        } else {
            const image = &page.object.getPtr("imageinfo").?.array.items[0];
            try image.object.put(a, "thumbmime", .{ .string = "image/webp" });
        }
        batches[index].response = try std.json.Stringify.valueAlloc(a, response, .{});
        const changed = try ResponseEpochTestSource.seal(a, doc, batches, site, true, replay_contract_v6);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, changed, &ns, true, false));
        batches[index] = batch;
        const earlier = try ResponseEpochTestSource.seal(a, doc, batches, site, true, replay_contract_v4);
        try std.testing.expectError(invalid, ResponseEpochTestSource.init(a, earlier, &ns, true, false));
        var jpeg = batch;
        jpeg.observed_svg_width_px = null;
        jpeg.jpeg_metadata_only = true;
        try std.testing.expectError(invalid, historicalObservationScope(jpeg, &ns, case.source_profile));
        if (equal(case.wiki, "enwiktionary")) {
            try std.testing.expect(webpProfile(case.source_profile));
            var ordinary = batch;
            ordinary.observed_svg_width_px = null;
            try std.testing.expectError(invalid, historicalObservationScope(ordinary, &ns, case.source_profile));
        }
    }
    try std.testing.expect(current.next() == null);
    try std.testing.expectEqual(@as(usize, 46), widths);
    try std.testing.expectEqual(@as(usize, 4), audio);
}

test "German and Russian current ordinary ImageInfo requires its dated selected defaults and cannot add supplements" {
    const Case = struct { wiki: []const u8, namespace: []const u8, selected_defaults: []const u8, observed_defaults: []const u8,
        imageinfo: RawFileBatch, records: []const FileFact, source_profile: Value };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try dump_source.decompressZstdBytesAlloc(a, @embedFile("testdata/current-file-observations/ordinary-source.json.zst"), 512 * 1024);
    const cases = try std.json.parseFromSliceLeaky([]const Case, a, bytes, .{});
    try std.testing.expectEqual(@as(usize, 2), cases.len);
    for (cases, 0..) |case, i| {
        var ns = try namespaces.Registry.init(a, case.namespace);
        defer ns.deinit();
        var selected: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(case.selected_defaults, &selected, .{});
        const defaults: DefaultsSource = .{ .core = current_core, .sha256 = selected };
        const source_binding = ordinaryImageInfoDefaults(ns.wiki) orelse return error.MissingTestData;
        try std.testing.expect(digestMatches(case.observed_defaults, source_binding.observed));
        const doc: FilesDocument = .{ .schema = "wikidict.figure-sizing-files.v1", .wiki = case.wiki,
            .content_language = ns.content_language, .core_revision = wmf5_imageinfo_core,
            .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower), .source_profile = case.source_profile,
            .generator_sha256 = file_generator_sha256, .raw_sha256 = "", .records = case.records };
        const site = case.imageinfo.response;
        const other = cases[1 - i];
        const Check = enum { exact, selected_bytes, selected_core, observed_bytes, legacy_contract, jpeg, svg_width, svg_height };
        for ([_]Check{ .exact, .selected_bytes, .selected_core, .observed_bytes, .legacy_contract, .jpeg, .svg_width, .svg_height }) |check| {
            var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer scratch.deinit();
            const temp = scratch.allocator();
            var projected = doc;
            var expected_defaults = defaults;
            var batches = [_]RawFileBatch{ case.imageinfo, case.imageinfo };
            var count: usize = 1;
            switch (check) {
                .exact, .legacy_contract => {},
                .selected_core => expected_defaults.core = accepted_core,
                .selected_bytes => {
                    var wrong: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(other.selected_defaults, &wrong, .{});
                    expected_defaults.sha256 = wrong;
                },
                .observed_bytes => {
                    projected.source_profile = try std.json.parseFromSliceLeaky(Value, temp, try std.json.Stringify.valueAlloc(temp, case.source_profile, .{}), .{});
                    try projected.source_profile.object.put(temp, "observed_defaults_response_sha256", try field(other.source_profile, "observed_defaults_response_sha256"));
                },
                .jpeg => { count = 2; batches[1].jpeg_metadata_only = true; },
                .svg_width => { count = 2; batches[1].observed_svg_width_px = 250; },
                .svg_height => { count = 2; batches[1].observed_svg_occurrences = &.{}; },
            }
            const fixture = try ResponseEpochTestSource.seal(temp, projected, batches[0..count], site, true,
                if (check == .legacy_contract) replay_contract_v4 else replay_contract_v6);
            var p = StreamTestSource.Slice{ .bytes = fixture.projection };
            var r = StreamTestSource.Slice{ .bytes = fixture.raw };
            var projection = p.input(); var raw = r.input();
            const checked = Registry.initStreamWithDefaults(temp, &projection, &raw, site, &ns, expected_defaults);
            if (check != .exact) {
                try std.testing.expectError(invalid, checked);
                continue;
            }
            var registry = try checked;
            defer registry.deinit();
            try std.testing.expectEqual(@as(usize, 1), registry.records.len);
            const record = registry.records[0];
            const width: u32 = if (equal(case.wiki, "dewiktionary")) 3162 else 800;
            const height: u32 = if (equal(case.wiki, "dewiktionary")) 3162 else 600;
            try std.testing.expectEqualStrings(case.imageinfo.requests[0], record.canonical_file);
            try std.testing.expectEqual(width, record.original_width);
            try std.testing.expectEqual(height, record.original_height);
            try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, temp, record.canonical_file, .thumbnail, 250, null));
        }
    }
}

test "Thai and Italian current ordinary V4 ImageInfo binds its own exact SVG width supplements" {
    const Case = struct { wiki: []const u8, namespace: []const u8, selected_defaults: []const u8, observed_defaults: []const u8,
        batches: []const RawFileBatch, records: []const FileFact, source_profile: Value };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw_cases = try dump_source.decompressZstdBytesAlloc(a, @embedFile("testdata/current-file-observations/th-it-ordinary-source.json.zst"), 2 * 1024 * 1024);
    const cases = try std.json.parseFromSliceLeaky([]const Case, a, raw_cases, .{});
    try std.testing.expectEqual(@as(usize, 2), cases.len);
    for (cases) |case| {
        var ns = try namespaces.Registry.init(a, case.namespace);
        defer ns.deinit();
        const bound = ordinaryImageInfoDefaults(case.wiki) orelse return error.MissingTestData;
        try std.testing.expect(digestMatches(case.observed_defaults, bound.observed));
        var selected: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(case.selected_defaults, &selected, .{});
        const doc: FilesDocument = .{ .schema = "wikidict.figure-sizing-files.v1", .wiki = case.wiki,
            .content_language = ns.content_language, .core_revision = wmf5_imageinfo_core,
            .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower), .source_profile = case.source_profile,
            .generator_sha256 = file_generator_sha256, .raw_sha256 = "", .records = case.records };
        const site = case.batches[0].response;
        const Check = enum { genuine, unbound, jpeg, height, wrong_png };
        for ([_]Check{ .genuine, .unbound, .jpeg, .height, .wrong_png }) |check| {
            var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer scratch.deinit();
            const temp = scratch.allocator();
            const batches = try temp.dupe(RawFileBatch, case.batches);
            const observed = &batches[2];
            try std.testing.expect(observed.observed_svg_width_px != null);
            switch (check) {
                .genuine, .unbound => {},
                .jpeg => { observed.observed_svg_width_px = null; observed.jpeg_metadata_only = true; },
                .height => { observed.observed_svg_width_px = null; observed.observed_svg_occurrences = &.{}; },
                .wrong_png => {
                    var response = try std.json.parseFromSliceLeaky(Value, temp, observed.response, .{});
                    const page = &response.object.getPtr("query").?.object.getPtr("pages").?.array.items[0];
                    try page.object.getPtr("imageinfo").?.array.items[0].object.put(temp, "thumbmime", .{ .string = "image/jpeg" });
                    observed.response = try std.json.Stringify.valueAlloc(temp, response, .{});
                },
            }
            const fixture = try ResponseEpochTestSource.seal(temp, doc, batches, site, true, replay_contract_v6);
            var p = StreamTestSource.Slice{ .bytes = fixture.projection };
            var r = StreamTestSource.Slice{ .bytes = fixture.raw };
            var projection = p.input(); var raw = r.input();
            const defaults: DefaultsSource = .{ .core = current_core, .sha256 = if (check == .unbound) null else selected };
            const checked = Registry.initStreamWithDefaults(temp, &projection, &raw, site, &ns, defaults);
            if (check != .genuine) {
                try std.testing.expectError(invalid, checked);
                continue;
            }
            var registry = try checked;
            defer registry.deinit();
            var measured: usize = 0;
            for (case.batches[2..]) |batch| for (batch.requests) |file| {
                const width = batch.observed_svg_width_px orelse return error.MissingTestData;
                var found = false;
                for (registry.records) |record| {
                    if (!equal(record.canonical_file, file)) continue;
                    try std.testing.expectEqualStrings("file-svg-observed-thumbnail-width", record.proof_kind);
                    try std.testing.expectEqual(width, record.width_px);
                    found = true;
                }
                try std.testing.expect(found);
                measured += 1;
            };
            try std.testing.expectEqual(@as(usize, if (equal(ns.wiki, "thwiktionary")) 9 else 2), measured);
        }
    }
}

test "Vietnamese current SVG identity and PNG width extend only the selected historical defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/vi-imageinfo-87f/namespace-registry.tsv"));
    defer ns.deinit();
    const fixture = "testdata/vi-imageinfo-87f/";
    const raw = try dump_source.decompressZstdBytesAlloc(a, @embedFile(fixture ++ "raw.jsonl.zst"), 512 * 1024);
    const projection = try dump_source.decompressZstdBytesAlloc(a, @embedFile(fixture ++ "projection.jsonl.zst"), 128 * 1024);
    const selected = try dump_source.decompressZstdBytesAlloc(a, @embedFile(fixture ++ "selected-defaults.json.zst"), 32 * 1024);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(selected, &hash, .{});
    var frames = std.mem.tokenizeScalar(u8, raw, '\n');
    _ = frames.next() orelse return error.MissingTestData;
    const first = try rawStreamRecordValue(a, frames.next() orelse return error.MissingTestData, true);
    const site = try string(first, "response");
    for ([_]DefaultsSource{ .{ .core = accepted_core, .sha256 = hash }, .{ .core = accepted_core }, .{ .core = wmf5_imageinfo_core, .sha256 = hash } }, 0..) |defaults, index| {
        var ps = StreamTestSource.Slice{ .bytes = projection, .chunk = 173 };
        var rs = StreamTestSource.Slice{ .bytes = raw, .chunk = 197 };
        var p = ps.input();
        var r = rs.input();
        const checked = Registry.initStreamWithDefaults(a, &p, &r, site, &ns, defaults);
        if (index != 0) {
            try std.testing.expectError(invalid, checked);
            continue;
        }
        var registry = try checked;
        defer registry.deinit();
        try std.testing.expect(try Registry.isMissingFile(&registry, a, "Tập tin:Vi-hanoi-m-uy ky pê đi a.ogg"));
        try std.testing.expect((try Registry.resolve(&registry, a, "Tập tin:Wikipedia-logo-v2.svg", .thumbnail, 250, null)) == .requested_fit);
        var measured: usize = 0;
        for (registry.records) |record| if (equal(record.canonical_file, "Tập tin:Wikipedia-logo-v2.svg")) {
            try std.testing.expectEqualStrings("file-svg-observed-thumbnail-width", record.proof_kind);
            try std.testing.expectEqual(@as(u32, 250), record.width_px);
            measured += 1;
        };
        try std.testing.expectEqual(@as(usize,1), measured);
    }
}

test "ordinary German Russian and Thai ImageInfo crosses the WMF5 rollout only inside its dated v6 base" {
    const Parent = struct {
        wiki: []const u8, namespace: []const u8, selected_defaults: []const u8, source_profile: Value,
        imageinfo: ?RawFileBatch = null, batches: ?[]const RawFileBatch = null, records: []const FileFact,
    };
    const Child = struct { wiki: []const u8, rollout_batch: RawFileBatch, records: []const FileFact };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parents = try std.json.parseFromSliceLeaky([]const Parent, a, try dump_source.decompressZstdBytesAlloc(a,
        @embedFile("testdata/current-file-observations/ordinary-source.json.zst"), 512 * 1024), .{ .ignore_unknown_fields = true });
    const widths = try std.json.parseFromSliceLeaky([]const Parent, a, try dump_source.decompressZstdBytesAlloc(a,
        @embedFile("testdata/current-file-observations/th-it-ordinary-source.json.zst"), 2 * 1024 * 1024), .{ .ignore_unknown_fields = true });
    const children = try std.json.parseFromSliceLeaky([]const Child, a, try dump_source.decompressZstdBytesAlloc(a,
        @embedFile("testdata/current-file-observations/ordinary-rollout-57f.json.zst"), 512 * 1024), .{});
    try std.testing.expectEqual(@as(usize, 3), children.len);
    try std.testing.expect(!responseEpoch(wmf5_rollout_core) and !acceptedResponseCore(wmf5_rollout_core, true));
    for (children, [_]Parent{ parents[0], parents[1], widths[0] }, 0..) |child, parent, index| {
        try std.testing.expectEqualStrings(parent.wiki, child.wiki);
        const first = parent.imageinfo orelse parent.batches.?[0];
        const facts = try a.alloc(FileFact, first.requests.len + child.records.len);
        var n: usize = 0;
        for (parent.records) |fact| if (fact.batch == 0) {
            facts[n] = fact;
            n += 1;
        };
        try std.testing.expectEqual(first.requests.len, n);
        try std.testing.expectEqual(@as(usize, 50), child.records.len);
        @memcpy(facts[n..], child.records);
        std.mem.sort(FileFact, facts, {}, struct {
            fn less(_: void, left: FileFact, right: FileFact) bool { return std.mem.order(u8, left.requested_file, right.requested_file) == .lt; }
        }.less);
        var ns = try namespaces.Registry.init(a, parent.namespace);
        defer ns.deinit();
        var selected: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(parent.selected_defaults, &selected, .{});
        const defaults: DefaultsSource = .{ .core = current_core, .sha256 = selected };
        const doc: FilesDocument = .{ .schema = "wikidict.figure-sizing-files.v1", .wiki = parent.wiki,
            .content_language = ns.content_language, .core_revision = wmf5_imageinfo_core,
            .namespace_registry_sha256 = &std.fmt.bytesToHex(ns.source_sha256, .lower), .source_profile = parent.source_profile,
            .generator_sha256 = file_generator_sha256, .raw_sha256 = "", .records = facts };
        const Check = enum { exact, first_batch, parent_core, old_contract, width, height, jpeg, generator, registration, companion };
        for ([_]Check{ .exact, .first_batch, .parent_core, .old_contract, .width, .height, .jpeg, .generator, .registration, .companion }) |check| {
            // Run the projection/source/role mutations once; Thai independently exercises its width-enabled parent.
            if (index != 0 and check != .exact and !(index == 2 and check == .width)) continue;
            var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer scratch.deinit();
            const temp = scratch.allocator();
            var projected = doc;
            var batches = [_]RawFileBatch{ first, child.rollout_batch };
            switch (check) {
                .exact, .old_contract => {},
                .first_batch, .parent_core => {
                    batches[0].response = try std.mem.replaceOwned(u8, temp, first.response, wmf5_imageinfo_core, wmf5_rollout_core);
                    if (check == .parent_core) projected.core_revision = wmf5_rollout_core;
                },
                .width => batches[1].observed_svg_width_px = 250,
                .height => batches[1].observed_svg_occurrences = &.{},
                .jpeg => batches[1].jpeg_metadata_only = true,
                .generator => batches[1].response = try std.mem.replaceOwned(u8, temp, batches[1].response, "MediaWiki 1.48.0-wmf.5", "MediaWiki 1.48.0-wmf.6"),
                .registration => batches[1].response = try std.mem.replaceOwned(u8, temp, batches[1].response, "7755b61c361899ff83792940cf1eb20923a69bba", "740f9aee79a2ed80dee5957cd6b9cbe9d0fc6fad"),
                .companion => batches[1].tiff_metadata_response = first.response,
            }
            const fixture = try ResponseEpochTestSource.seal(temp, projected, &batches, if (check == .parent_core) batches[0].response else first.response,
                true, if (check == .old_contract) replay_contract_v4 else replay_contract_v6);
            var p = StreamTestSource.Slice{ .bytes = fixture.projection };
            var r = StreamTestSource.Slice{ .bytes = fixture.raw };
            var projection = p.input(); var raw = r.input();
            const checked = Registry.initStreamWithDefaults(temp, &projection, &raw, fixture.site, &ns, defaults);
            if (check != .exact) { try std.testing.expectError(invalid, checked); continue; }
            var registry = try checked;
            defer registry.deinit();
            var missing: usize = 0;
            var eligible: usize = 0;
            for (child.records) |fact| switch (fact.state) {
                .missing => { try std.testing.expect(registry.missing_files.contains(fact.requested_file)); missing += 1; },
                .eligible => {
                    const found = found: {
                        for (registry.records) |record| if (equal(record.canonical_file, fact.canonical_file)) break :found record;
                        return error.MissingTestData;
                    };
                    try std.testing.expectEqual(fact.original_width, found.original_width);
                    try std.testing.expectEqual(fact.original_height, found.original_height);
                    eligible += 1;
                },
                else => {},
            };
            try std.testing.expectEqual(([_]usize{ 3, 50, 1 })[index], missing);
            try std.testing.expectEqual(([_]usize{ 0, 0, 5 })[index], eligible);
        }
    }
    // An otherwise genuine Italian capture has a current V4 defaults binding but no rollout role.
    const italian = widths[1];
    try std.testing.expectEqualStrings("itwiktionary", italian.wiki);
    const unissued = try std.mem.replaceOwned(u8, a, italian.batches.?[0].response, wmf5_imageinfo_core, wmf5_rollout_core);
    const value = try std.json.parseFromSliceLeaky(Value, a, unissued, .{});
    try std.testing.expectError(invalid, generalWithEpoch(value, italian.wiki, "it", "//it.wiktionary.org", wmf5_rollout_core, true, .rollout_base));
}

test "Serbian original 23 JPEG thumbnails obtain width limits only from matching unrotated supplements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/figure-page-observations/sr-fuhe-served-set/namespace-registry.tsv"));
    defer ns.deinit();
    const source_defaults = @embedFile("testdata/figure-page-observations/sr-fuhe-served-set/figure-siteinfo.raw.json");
    var defaults_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source_defaults, &defaults_sha, .{});
    const projection = try dump_source.decompressZstdBytesAlloc(a, @embedFile("testdata/sr-jpeg-selected/projection.zst"), 1024 * 1024);
    var p = StreamTestSource.Slice{ .bytes = projection, .chunk = 1024 };
    var r = StreamTestSource.Slice{ .bytes = @embedFile("testdata/sr-jpeg-selected/selected.jsonl"), .chunk = 1024 };
    var projection_input = p.input();
    var raw = r.input();
    var registry = try Registry.initStreamWithDefaults(a, &projection_input, &raw, @embedFile("testdata/sr-imageinfo-87f/imageinfo-first.raw.json"), &ns, .{ .core = accepted_core, .sha256 = defaults_sha });
    defer registry.deinit();
    const Case = struct {name: []const u8, original: u32, authored: u32};
    const targets = try std.json.parseFromSliceLeaky([]const Case, a, @embedFile("testdata/sr-jpeg-selected/targets.json"), .{});
    try std.testing.expectEqual(@as(usize, 23), targets.len);
    for (targets) |entry| {
        try std.testing.expect(entry.authored > entry.original);
        try std.testing.expectEqual(@as(?u32, entry.original), try Registry.resolveWidthLimit(&registry, a, entry.name, .thumbnail));
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, entry.name, .framed));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, entry.name, .thumbnail, entry.authored, null));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, entry.name, .thumbnail, entry.original, null));
    }
    var lean_only: usize = 0;
    for (registry.records) |record| {
        if (!std.ascii.endsWithIgnoreCase(record.canonical_file,".jpg")) continue;
        for (targets) |entry| {
            if (equal(record.canonical_file,entry.name)) break;
        } else {
            try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, record.canonical_file, .thumbnail));
            lean_only += 1;
        }
    }
    try std.testing.expect(lean_only > 100);
}


test "selected Mon Figure tuple authenticates same-epoch defaults and first File batch" {
    const a = std.testing.allocator;
    const snapshots = "testdata/mon-current-figure-probe/";
    const defaults = @embedFile(snapshots ++ "figure-siteinfo.raw.json");
    var ns = try namespaces.Registry.init(a, @embedFile(snapshots ++ "namespace-registry.tsv"));
    defer ns.deinit();
    try ns.attachLanguageConversion(defaults);
    try std.testing.expectEqual(@as(?namespaces.FigureSourceDefaults, null), ns.figure_source_defaults);
    const selected = (try ns.loadCurrentMonFigureDefaults(defaults)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, 250), selected.default_thumbnail_width);
    try std.testing.expect(!selected.rtl);
    try std.testing.expectEqual(@as(?namespaces.FigureSourceDefaults, null), try ns.loadCurrentMonFigureDefaults(defaults ++ " "));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(defaults, &digest, .{});
    try std.testing.expect(ns.isCurrentMonFigureDefaults(digest));

    const projection_bytes = @embedFile(snapshots ++ "figure-sizing.json");
    const raw_bytes = @embedFile(snapshots ++ "figure-sizing.raw.json");
    const site = @embedFile(snapshots ++ "figure-sizing.site.json");
    var projection_source: StreamTestSource.Slice = .{ .bytes = projection_bytes };
    var raw_source: StreamTestSource.Slice = .{ .bytes = raw_bytes };
    var projection = projection_source.input();
    var raw = raw_source.input();
    const direct: DefaultsSource = .{ .core = namespaces.Registry.mon_current_figure_core, .sha256 = digest };
    var registry = try Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns, direct);
    defer registry.deinit();
    const file = "ဝှာင်:Giant Mudskipper (Periophthalmodon schlosseri) (15184970133).jpg";
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, file, .thumbnail, selected.default_thumbnail_width, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, file, .thumbnail, 4001, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, "ဝှာင်:Another.jpg", .thumbnail, selected.default_thumbnail_width, null));

    projection = projection_source.input();
    raw = raw_source.input();
    try std.testing.expectError(error.InvalidFigureSizingSource, Registry.checkStreamCompatibilityWithDefaults(a, &projection, &raw, site, &ns,
        .{ .core = wmf5_imageinfo_core, .sha256 = digest }));
    digest[0] ^= 1;
    projection = projection_source.input();
    raw = raw_source.input();
    try std.testing.expectError(error.InvalidFigureSizingSource, Registry.checkStreamCompatibilityWithDefaults(a, &projection, &raw, site, &ns,
        .{ .core = namespaces.Registry.mon_current_figure_core, .sha256 = digest }));
}

test "NAH exact selected JPEG certifies intrinsic axes without width authority" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/nah-huitzilin-intrinsic/namespace.tsv"));
    defer ns.deinit();
    var default_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("testdata/nah-huitzilin-intrinsic/defaults.json"), &default_sha, .{});
    const core = ns.currentFigureDefaultsCore(default_sha, true) orelse return error.MissingNahCore;
    const site = @embedFile("testdata/nah-huitzilin-intrinsic/site.json");
    var p: StreamTestSource.Slice = .{ .bytes = @embedFile("testdata/nah-huitzilin-intrinsic/projection.json") };
    var r: StreamTestSource.Slice = .{ .bytes = @embedFile("testdata/nah-huitzilin-intrinsic/raw.json") };
    var projection = p.input();
    var raw = r.input();
    var registry = try Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns,
        .{ .core = core, .sha256 = default_sha });
    defer registry.deinit();
    const authored = "File:Rubythroathummer65.jpg";
    const axes = (try Registry.resolveIntrinsicSize(&registry, a, authored)) orelse return error.MissingNahIntrinsic;
    try std.testing.expectEqual(@as(u32, 250), axes.width_px);
    try std.testing.expectEqual(@as(u32, 230), axes.height_px);
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, authored, .thumbnail));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, authored, .framed, null, null));
    try std.testing.expect((try Registry.resolveIntrinsicSize(&registry, a, "File:WhereRainbowRises.jpg")) == null);
    try std.testing.expect((try Registry.resolveIntrinsicSize(&registry, a, "File:Star-Vega.png")) == null);
}

test "Sindhi Figure catalogue replays the complete authenticated registry" {
    const a = std.testing.allocator;
    const fixture = "testdata/sd-figure-catalogue01/";
    var ns = try namespaces.Registry.init(a, @embedFile(fixture ++ "namespace-registry.tsv"));
    defer ns.deinit();
    var defaults_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile(fixture ++ "figure-siteinfo.raw.json"), &defaults_sha, .{});
    const core = ns.currentFigureDefaultsCore(defaults_sha, true) orelse return error.MissingSindhiDefaults;
    const defaults: DefaultsSource = .{ .core = core, .sha256 = defaults_sha };
    const projection_bytes = @embedFile(fixture ++ "figure-sizing.json");
    const raw_bytes = @embedFile(fixture ++ "figure-sizing.raw.json");
    const site = @embedFile(fixture ++ "figure-sizing.site.json");
    var p: StreamTestSource.Slice = .{ .bytes = projection_bytes };
    var r: StreamTestSource.Slice = .{ .bytes = raw_bytes };
    var projection = p.input();
    var raw = r.input();
    var registry = try Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns, defaults);
    defer registry.deinit();

    for ([_]struct { file: []const u8, width: u32, height: u32 }{
        .{ .file = "فائل:Bactrian Camel.jpg", .width = 226, .height = 140 },
        .{ .file = "فائل:Beagle.png", .width = 180, .height = 142 },
        .{ .file = "فائل:Germany map.gif", .width = 325, .height = 349 },
    }) |expected| {
        const intrinsic = (try Registry.resolveIntrinsicSize(&registry, a, expected.file)) orelse return error.MissingCatalogueRaster;
        try std.testing.expectEqual(expected.width, intrinsic.width_px);
        try std.testing.expectEqual(expected.height, intrinsic.height_px);
    }
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
        try Registry.resolve(&registry, a, "فائل:Simple triangle.svg", .thumbnail, 80, null));

    var rows = std.mem.splitScalar(u8, projection_bytes, '\n');
    _ = rows.next();
    var count: usize = 0;
    var missing: usize = 0;
    while (rows.next()) |line| {
        if (line.len == 0) break;
        const fact = try std.json.parseFromSlice(FileFact, a, line, .{});
        defer fact.deinit();
        count += 1;
        if (fact.value.state != .missing) continue;
        missing += 1;
        const target = try Registry.resolveCanonicalFile(&registry, a, fact.value.requested_file);
        defer if (target) |name| a.free(name);
        try std.testing.expectEqual(@as(?[]const u8, null), target);
    }
    try std.testing.expectEqual(@as(usize, 343), count);
    try std.testing.expectEqual(@as(usize, 15), missing);

    const edited = try a.dupe(u8, raw_bytes);
    defer a.free(edited);
    const observed = "2026-11-27T13:47:23Z";
    const offset = std.mem.indexOf(u8, edited, observed) orelse return error.MissingCatalogueTimestamp;
    // Change one second without changing the request, file facts or record shape.
    edited[offset + observed.len - 2] = '4';
    r = .{ .bytes = edited };
    projection = p.input();
    raw = r.input();
    try std.testing.expectError(invalid, Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns, defaults));
}

test "Indonesian full SQL Figure epoch does not widen Goan source scope" {
    try std.testing.expectEqual(SqlFileEdition.indonesian, SqlFileEdition.select(id_current_core, "idwiktionary").?);
    try std.testing.expect(gomCurrent(gom_current_core, "gomwiktionary"));
    try std.testing.expect(!gomCurrent(id_current_core, "idwiktionary"));
    try std.testing.expect(SqlFileEdition.select(gom_current_core, "gomwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(it_current_core, "idwiktionary") == null);
    try std.testing.expectEqualStrings("b179a762c5869e55c251998201f07ffb6b1e4331adaa9b02340903a91630ad0b",
        profileString(id_current_core, "idwiktionary", "wmf_common_sha256", "legacy"));
    try std.testing.expectEqualStrings("legacy",
        profileString(gom_current_core, "gomwiktionary", "wmf_common_sha256", "legacy"));

    // Project the fields read by these validators from the retained ID
    // registration response 58d1988e792a9913d9a0d5095afb4d3c164da27a45de61dcc243e99d3e8e9dcf.
    const site =
        \\{"query":{"general":{"wikiid":"idwiktionary","lang":"id","server":"//id.wiktionary.org","git-hash":"2cc57e980dd9a87e4317e8bc149645123deaaed3","generator":"MediaWiki 1.48.0-wmf.6","case":"case-sensitive","rtl":false,"thumblimits":{"0":180,"1":250,"2":400}},"extensions":[{"type":"media","name":"PagedTiffHandler","vcs-version":"0dd1254beafb560f2cd76923c1997fb7d4aacda8"},{"type":"media","name":"TimedMediaHandler","vcs-version":"8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"},{"type":"media","name":"PDF Handler","vcs-version":"0ee572467a13edd54af80ab38fed86d71cab6ebf"},{"type":"media","name":"3D","vcs-version":"9d3ea849f1ebb3aafe7d4f75228d41ef018ea488"}]}}
    ;
    const source_profile =
        \\{"kind":"wikimedia-imagehandler-v4","site_family":"wikimedia-wiktionary","handler_families":{"image/svg+xml":{"handler_class":"MediaWiki\\Media\\SvgHandler","mediatype":"DRAWING"},"image/svg":{"handler_class":"MediaWiki\\Media\\SvgHandler","mediatype":"DRAWING"},"image/jpeg":{"handler_class":"MediaWiki\\Media\\JpegHandler","mediatype":"BITMAP"},"image/png":{"handler_class":"MediaWiki\\Media\\PNGHandler","mediatype":"BITMAP"},"image/tiff":{"handler_class":"MediaWiki\\Extension\\PagedTiffHandler\\PagedTiffHandler","mediatype":"BITMAP"},"image/gif":{"handler_class":"MediaWiki\\Media\\GIFHandler","mediatype":"BITMAP"}},"png_handler_sha256":"47de6d86c665bfcce949a4199d05842a6bf3d8a39cd97af280b7c0a857a86840","paged_tiff_handler_sha256":"b7b733e254f248f0ef2f196a38675700ef3837b41ce26b96bff0d32cc9f8e6c5","paged_tiff_image_sha256":"2de8768338aaa885d38fabb04c4f844fa2bf1910dc6cf914fb2d65f8e0b41e45","local_file_sha256":"067dff585a8028a92c897ca5a021c25ef80e55c891fe305803a70e3e7cde4352","foreign_api_file_sha256":"319fd927464b5e0b633ed0386061f051a30ac87ebf2524ce275d89ddcbecf746","jpeg_handler_sha256":"be3aeaab237907ea751c5d5c99ac4c039c40ca0d1c4476a7d6fcfb4f86daf6eb","exif_bitmap_handler_sha256":"e50838b284c4a0dc013da4a405bf568144c9f63e9bd162e19da79f2dbc9f4f45","bitmap_handler_sha256":"0adb3a33a92091f2612aa4523ab304f5c1186af3d6f56e59f6584e9194e02da9","transformational_image_handler_sha256":"8abe6f37493ed21944d20385e433a0091e8c8e6b019216b41edc849a13df9970","imageinfo_api_sha256":"b070f6cbf5d1fa780ce1636f1c44a2433434f9f9b82eaf6ece6681e05efcd386","linker_sha256":"202965a43866f0bc5a2ed0f0aaa898dfb27fc91a9a78b6f205ba5f16beea96f5","image_handler_sha256":"2e4b6fd849ff0eddbf01163229305c899ab620b75e21f1c48ca63b53c0a84696","media_handler_sha256":"e40c1f45b7a314c4c71e481c0dc2d80d34a6ce80b69f50b2a73988c6158533be","file_sha256":"45f446888af647f1b175f43580daae9cf9393883c04c30af743821647b681396","svg_handler_sha256":"679fb0ddf86b0225ef270207776dad086006b9409861cb83d3e933b59260aa04","handler_factory_sha256":"d39f3a9af1f52bc351fe83ad94ad1fdd9e380e461d97d5178b9cf5d1f3f45fa7","service_wiring_sha256":"0e2da3fe702c5eab5590a331245be05c6fd5cc8321c528101295f81f4bfe8c21","wmf_common_sha256":"b179a762c5869e55c251998201f07ffb6b1e4331adaa9b02340903a91630ad0b","wmf_initialise_sha256":"39e50380e08c90c98551aed4002aaa49eebe26b2cc0a012a30258fa9c267868e","paged_tiff_manifest_sha256":"efb7202e2b197fd160daae4c0d956c2f59b06e8f4315586a04f5b0dd702e121b","timed_media_manifest_sha256":"3647c50813dac435030750cbc1805222bff5d5b4f797df03d5b3212bff8dffea","pdf_manifest_sha256":"4dc6cbcfb86ce40607fd7f3fcdbb491f05011c3b99616e297d7cda570cf46843","three_d_manifest_sha256":"b8f65b4564dd11c13427e92427479c013a1f7d2d314d4451a17197c9e033c0a3","timed_media_registration_sha256":"a3bea9ce1ce5026b983fa1f3a528f9560d02e152996151dc22d2e18320d94da9","timed_media_presets_sha256":"772087505e58bce76966aacf01031d596b63aff9d6b5b3872dfec0dab602096e","timed_media_namespaces_sha256":"a1043b29b314adb045baa66faefaf007238ae2411297760c33ced75cfcf39ed2","media_extensions":{"3D":"9d3ea849f1ebb3aafe7d4f75228d41ef018ea488","PDF Handler":"0ee572467a13edd54af80ab38fed86d71cab6ebf","PagedTiffHandler":"0dd1254beafb560f2cd76923c1997fb7d4aacda8","TimedMediaHandler":"8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"},"gif_handler_sha256":"f9ba4542bcbfbcdaee7db0c99a463b3f97e9e1e82b0e11adcae927c6638dbf52","main_config_schema_sha256":"f7cd22d03eafd54a2b7f280a9b57c37636b60c8d73b8bbf41472a032955e6657","site_raw_sha256":"6e0a3a59bdf074c9413bbfb26ef415a4d2e263aabe1111b1992e3d1b7d955dbc"}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const observed = try std.json.parseFromSliceLeaky(Value, a, site, .{});
    var source = try std.json.parseFromSliceLeaky(Value, a, source_profile, .{});
    const query = try generalWithEpoch(observed, "idwiktionary", "id", "//id.wiktionary.org", id_current_core, true, .dated_sql);
    const revisions = try mediaProfileSet(try field(source, "media_extensions"));
    const registered = try mediaRegistrationForCore(query, revisions, id_current_core);
    for (revisions, registered) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try profile(source, site, id_current_core, "idwiktionary", null);
    try std.testing.expectError(invalid, generalWithEpoch(observed, "gomwiktionary", "gom", "//gom.wiktionary.org", id_current_core, true, .gom_current));
    try std.testing.expectError(invalid, profile(source, site, id_current_core, "gomwiktionary", null));
    try source.object.put(a, "kind", .{ .string = "wikimedia-imagehandler-v5" });
    try std.testing.expectError(invalid, profile(source, site, id_current_core, "idwiktionary", null));
}

test "Tigrinya dated SQL inventory uses its own titles language defaults and file registration" {
    const edition = SqlFileEdition.select(id_current_core, "tiwiktionary").?;
    try std.testing.expectEqual(SqlFileEdition.tigrinya, edition);
    try std.testing.expect(SqlFileEdition.select(it_current_core, "tiwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(id_current_core, "fywiktionary") == null);
    var header: StreamHeader = undefined;
    header.content_language = "ti";
    header.records_count = 148;
    header.base_batches = 3;
    header.observed_batches = 0;
    try std.testing.expect(edition.matchesHeader(header));
    try std.testing.expect(!SqlFileEdition.indonesian.matchesHeader(header));
    header.records_count -= 1;
    try std.testing.expect(!edition.matchesHeader(header));
    header.records_count += 1;
    header.observed_batches = 1;
    try std.testing.expect(!edition.matchesHeader(header));
    header.observed_batches = 0;
    header.content_language = "id";
    try std.testing.expect(!edition.matchesHeader(header));

    // Fields consumed from the retained Tigrinya ImageInfo registration.
    const site =
        \\{"query":{"general":{"wikiid":"tiwiktionary","server":"//ti.wiktionary.org","lang":"ti","git-hash":"2cc57e980dd9a87e4317e8bc149645123deaaed3","generator":"MediaWiki 1.48.0-wmf.6","case":"case-sensitive","thumblimits":{"0":180,"1":250,"2":400},"rtl":false},"extensions":[{"name":"PagedTiffHandler","type":"media","vcs-version":"0dd1254beafb560f2cd76923c1997fb7d4aacda8"},{"name":"TimedMediaHandler","type":"media","vcs-version":"8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"},{"name":"PDF Handler","type":"media","vcs-version":"0ee572467a13edd54af80ab38fed86d71cab6ebf"},{"name":"3D","type":"media","vcs-version":"9d3ea849f1ebb3aafe7d4f75228d41ef018ea488"}]}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const observed = try std.json.parseFromSliceLeaky(Value, arena.allocator(), site, .{});
    const query = try generalWithEpoch(observed, "tiwiktionary", "ti", "//ti.wiktionary.org", id_current_core, true, .dated_sql);
    const expected = mediaVariant(id_current_core).?;
    const registered = try mediaRegistrationForCore(query, expected, id_current_core);
    for (registered, expected) |revision, wanted| try std.testing.expectEqualStrings(wanted, revision);
    try std.testing.expectError(invalid, generalWithEpoch(observed, "idwiktionary", "id", "//id.wiktionary.org", id_current_core, true, .dated_sql));
}


test "Aromanian SQL Figure inventory retains exact titles and rup registration" {
    const edition = SqlFileEdition.select(id_current_core, "roa_rupwiktionary").?;
    try std.testing.expectEqual(SqlFileEdition.aromanian, edition);
    try std.testing.expectEqualStrings("rup", edition.language());
    try std.testing.expect(SqlFileEdition.select(it_current_core, "roa_rupwiktionary") == null);
    var header: StreamHeader = undefined;
    header.content_language = "rup";
    header.records_count = 205;
    header.base_batches = 5;
    header.observed_batches = 0;
    try std.testing.expect(edition.matchesHeader(header));
    try std.testing.expect(!SqlFileEdition.tigrinya.matchesHeader(header));
    header.records_count -= 1;
    try std.testing.expect(!edition.matchesHeader(header));
    header.records_count += 1;
    header.observed_batches = 1;
    try std.testing.expect(!edition.matchesHeader(header));
    header.observed_batches = 0;
    header.content_language = "roa_rup";
    try std.testing.expect(!edition.matchesHeader(header));
    try std.testing.expectEqualSlices(u8, &SqlFileEdition.titleDigest("8605cea5f4dc6c9a3f27ae6a4bb98c34dd64c6e74fa2dd4bfc99b7cc05532c77"), &edition.titleHash());

    // Consumed fields from complete current ImageInfo response 3bb9f4fc2f3f08108256fcf95df1b05fa4dccf571e17982a48ea5be27dc14761.
    const site =
        \\{"query":{"general":{"wikiid":"roa_rupwiktionary","server":"//roa-rup.wiktionary.org","lang":"rup","git-hash":"2cc57e980dd9a87e4317e8bc149645123deaaed3","generator":"MediaWiki 1.48.0-wmf.6","case":"case-sensitive","thumblimits":{"0":180,"1":250,"2":400},"rtl":false},"extensions":[{"name":"3D","type":"media","vcs-version":"9d3ea849f1ebb3aafe7d4f75228d41ef018ea488"},{"name":"PDF Handler","type":"media","vcs-version":"0ee572467a13edd54af80ab38fed86d71cab6ebf"},{"name":"PagedTiffHandler","type":"media","vcs-version":"0dd1254beafb560f2cd76923c1997fb7d4aacda8"},{"name":"TimedMediaHandler","type":"media","vcs-version":"8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"}]}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const observed = try std.json.parseFromSliceLeaky(Value, arena.allocator(), site, .{});
    const query = try generalWithEpoch(observed, "roa_rupwiktionary", "rup", "//roa-rup.wiktionary.org", id_current_core, true, .dated_sql);
    try std.testing.expectError(invalid, generalWithEpoch(observed, "roa_rupwiktionary", "rup", "//roa-rup.wiktionary.org", id_current_core, true, .ordinary));
    const expected = mediaVariant(id_current_core).?;
    const registered = try mediaRegistrationForCore(query, expected, id_current_core);
    for (registered, expected) |revision, wanted| try std.testing.expectEqualStrings(wanted, revision);
    try std.testing.expectError(invalid, generalWithEpoch(observed, "roa_rupwiktionary", "roa_rup", "//roa-rup.wiktionary.org", id_current_core, true, .dated_sql));
    try std.testing.expectError(invalid, generalWithEpoch(observed, "roa_rupwiktionary", "rup", "//rup.wiktionary.org", id_current_core, true, .dated_sql));
    try std.testing.expectError(invalid, generalWithEpoch(observed, "tiwiktionary", "ti", "//ti.wiktionary.org", id_current_core, true, .dated_sql));
}

test "Aromanian dated SQL catalogue clamps authenticated unrotated JPEG width" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, @embedFile("testdata/roa-rup-static-banner/namespace-registry.tsv"));
    defer ns.deinit();
    // Independently observed defaults already admitted by the exact namespace registry.
    var defaults_sha: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&defaults_sha, "fd59dc42e199444176cbeec481df1bff9f42dc5f3ea24a67ead3037e1d90c437");
    const core = ns.currentFigureDefaultsCore(defaults_sha, true) orelse return error.MissingAromanianDefaults;
    const fixture = "testdata/roa-figure-catalogue/";
    const projection_bytes = @embedFile(fixture ++ "figure-sizing.json");
    const raw_bytes = @embedFile(fixture ++ "figure-sizing.raw.json");
    // The site operand is the byte-exact first batch response, not a second capture.
    var lines = std.mem.splitScalar(u8, raw_bytes, '\n');
    _ = lines.next() orelse return error.MissingCatalogueHeader;
    const first = try rawStreamRecordValue(temp, lines.next() orelse return error.MissingCatalogueBatch, true);
    const site = try string(first, "response");
    var p: StreamTestSource.Slice = .{ .bytes = projection_bytes };
    var r: StreamTestSource.Slice = .{ .bytes = raw_bytes };
    var projection = p.input(); var raw = r.input();
    var registry = try Registry.initStreamWithDefaults(a, &projection, &raw, site, &ns,
        .{ .core = core, .sha256 = defaults_sha });
    defer registry.deinit();
    // Dated rungâ p4060/r13909 requests 500px from this 400x271 shared JPEG.
    // Full normal replay must admit all 205 ordered SQL facts before resolution.
    const file = " Image: Lawine.jpg";
    try std.testing.expectEqual(@as(?u32, 400), try Registry.resolveWidthLimit(&registry, a, file, .thumbnail));
    const axes = (try Registry.resolveIntrinsicSize(&registry, a, file)) orelse return error.MissingLawineAxes;
    try std.testing.expectEqual(@as(u32, 400), axes.width_px);
    try std.testing.expectEqual(@as(u32, 271), axes.height_px);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, file, .thumbnail, 500, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, file, .thumbnail, 400, null));
    try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, file, .framed));
    for ([_][]const u8{ "Sterkebak.jpg", "Wiki.png", "Wikimania 2022 Vector (2022) Presentation.pdf" }) |unsupported| {
        try std.testing.expectEqual(@as(?u32, null), try Registry.resolveWidthLimit(&registry, a, unsupported, .thumbnail));
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, unsupported, .thumbnail, 250, null));
        try std.testing.expect((try Registry.resolveIntrinsicSize(&registry, a, unsupported)) == null);
    }
}

// Exact source-backed EL file role; no current default preference substitution.
const ElArsenSelectedControl = struct {
    const path = "testdata/el-arsen-selected/";
    const namespace = @embedFile(path ++ "namespace-registry.tsv");
    const defaults = @embedFile(path ++ "figure-siteinfo.raw.json");
    const site = @embedFile(path ++ "figure-sizing.site.json");
    const projection = @embedFile(path ++ "figure-sizing.json");
    const raw = @embedFile(path ++ "figure-sizing.raw.json");
    fn load(a: A, ns: *const namespaces.Registry, source: DefaultsSource, p: []const u8, r: []const u8, s: []const u8) !Registry {
        var ps: StreamTestSource.Slice = .{ .bytes = p, .chunk = 43 };
        var rs: StreamTestSource.Slice = .{ .bytes = r, .chunk = 47 };
        var pi = ps.input(); var ri = rs.input();
        return Registry.initStreamWithDefaults(a, &pi, &ri, s, ns, source);
    }
};

test "EL selected JPEG authentic Arsen role keeps frozen defaults and refuses wider authority" {
    const F = ElArsenSelectedControl;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, F.namespace); defer ns.deinit();
    try ns.attachLanguageConversion(F.defaults);
    const frozen = ns.figure_source_defaults orelse return error.MissingFrozenElDefaults;
    try std.testing.expectEqual(@as(?u32, 250), frozen.default_thumbnail_width);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(F.defaults, &digest, .{});
    const defaults: DefaultsSource = .{ .core = current_core, .sha256 = digest };
    var registry = try F.load(a, &ns, defaults, F.projection, F.raw, F.site); defer registry.deinit();
    const file = "File:Arsen 11.jpg";
    try std.testing.expectEqual(@as(usize, 1), registry.records.len);
    try std.testing.expectEqual(@as(u32, 2760), registry.records[0].original_width);
    try std.testing.expectEqual(@as(u32, 1296), registry.records[0].original_height);
    // Ordinary selected-JPEG width policy grants no additional intrinsic role.
    try std.testing.expect((try Registry.resolveIntrinsicSize(&registry, a, file)) == null);
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
        try Registry.resolve(&registry, a, file, .thumbnail, frozen.default_thumbnail_width, null));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, file, .thumbnail, 2761, null));
    // Preserve the existing bitmap two-axis fit; this is not intrinsic lookup.
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, file, .thumbnail, 250, 100));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, file, .thumbnail, null, 100));
    try std.testing.expectEqual(@as(?types.FigureSizingPolicy, null), try Registry.resolve(&registry, a, file, .framed, null, null));
    try std.testing.expect((try Registry.resolveIntrinsicSize(&registry, a, "File:Other.jpg")) == null);

    for (0..6) |which| {
        var changed = ns; var selected = defaults;
        switch (which) {
            0 => changed.wiki = "nnwiktionary",
            1 => changed.content_language = "nn",
            2 => changed.dump_date = "20261002",
            3 => changed.source_sha256[0] ^= 1,
            4 => selected.core = el_selected_jpeg_core,
            5 => { var bad = digest; bad[0] ^= 1; selected.sha256 = bad; },
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidFigureSizingSource, F.load(a, &changed, selected, F.projection, F.raw, F.site));
    }
    const other_sources = try std.mem.replaceOwned(u8, a, F.projection, el_selected_jpeg_sources,
        "0641bd2cfe64f9a0cef506a6a165b818dad212b000022d643aa9ac9480f620b7");
    try std.testing.expectError(error.InvalidFigureSizingSource, F.load(a, &ns, defaults, other_sources, F.raw, F.site));
    const other_axes = try std.mem.replaceOwned(u8, a, F.projection, "\"original_width\":2760", "\"original_width\":2761");
    try std.testing.expect(!equal(other_axes, F.projection));
    try std.testing.expectError(error.InvalidFigureSizingSource, F.load(a, &ns, defaults, other_axes, F.raw, F.site));
    const other_registration = try std.mem.replaceOwned(u8, a, F.site,
        "6f471e674841edee9a8280bdda42a6dbb83cd82c", "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc");
    try std.testing.expectError(error.InvalidFigureSizingSource, F.load(a, &ns, defaults, F.projection, F.raw, other_registration));
}

test "EL selected JPEG pea page binds both original 250px figures to their own axes" {
    const F = ElArsenSelectedControl;
    const root = "testdata/el-pea-selected/";
    const projection = @embedFile(root ++ "figure-sizing.json");
    const raw = @embedFile(root ++ "figure-sizing.raw.json");
    const site = @embedFile(root ++ "figure-sizing.site.json");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ns = try namespaces.Registry.init(a, F.namespace);
    defer ns.deinit();
    try ns.attachLanguageConversion(F.defaults);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(F.defaults, &sha, .{});
    const defaults: DefaultsSource = .{ .core = current_core, .sha256 = sha };
    var registry = try F.load(a, &ns, defaults, projection, raw, site);
    defer registry.deinit();
    const names = selectedJpegFiles(ns.wiki, site) orelse return error.MissingSelectedJpeg;
    try std.testing.expectEqual(@as(usize, 2), registry.records.len);
    for (names, [_]u32{2736, 3888}, [_]u32{3648, 2600}) |name, width, height| {
        const record = for (registry.records) |candidate| {
            if (equal(candidate.canonical_file, name)) break candidate;
        } else return error.MissingSelectedJpeg;
        try std.testing.expectEqual(width, record.original_width);
        try std.testing.expectEqual(height, record.original_height);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
            try Registry.resolve(&registry, a, name, .thumbnail, 250, null));
        try std.testing.expect((try Registry.resolveIntrinsicSize(&registry, a, name)) == null);
    }
    const swapped = try std.mem.replaceOwned(u8, a, projection, "PeaspodsJuly08.jpg", "Arsen 11.jpg");
    try std.testing.expectError(error.InvalidFigureSizingSource, F.load(a, &ns, defaults, swapped, raw, site));
    try std.testing.expectError(error.InvalidFigureSizingSource, F.load(a, &ns, defaults, projection, raw, F.site));
}

// Actual Python capture-files outputs, five unchanged HTTP observations and
// the complete ordered dated-SQL title set. No invented ImageInfo response.
const FjFigureCapture = struct {
    const fixture = "testdata/fj-current-figure/";
    const namespace = @embedFile(fixture ++ "namespace-registry.tsv");
    const defaults = @embedFile(fixture ++ "figure-siteinfo.raw.json");
    const projection = @embedFile(fixture ++ "figure-sizing.json");
    const raw = @embedFile(fixture ++ "figure-sizing.raw.json");
    const site = @embedFile(fixture ++ "figure-sizing.site.json");
    fn load(a: A, ns: *const namespaces.Registry, pbytes: []const u8, rbytes: []const u8, sbytes: []const u8, binding: DefaultsSource) !Registry {
        var p: StreamTestSource.Slice = .{ .bytes = pbytes };
        var r: StreamTestSource.Slice = .{ .bytes = rbytes };
        var projection_input = p.input(); var raw_input = r.input();
        return Registry.initStreamWithDefaults(a, &projection_input, &raw_input, sbytes, ns, binding);
    }
    fn source(ns: *const namespaces.Registry) !DefaultsSource {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(defaults, &digest, .{});
        return .{ .core = ns.currentFigureDefaultsCore(digest, true) orelse return error.MissingFijianDefaults, .sha256 = digest };
    }
};

test "Fijian actual full SQL Figure capture replays all rows without unsupported authority" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, FjFigureCapture.namespace); defer ns.deinit();
    const source = try FjFigureCapture.source(&ns);
    var registry = try FjFigureCapture.load(a, &ns, FjFigureCapture.projection, FjFigureCapture.raw, FjFigureCapture.site, source);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const temp = arena.allocator();
    var lines = std.mem.splitScalar(u8, FjFigureCapture.projection, '\n');
    _ = lines.next() orelse return error.MissingHeader;
    var eligible: usize = 0; var missing: usize = 0; var unsupported: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const fact = try std.json.parseFromSliceLeaky(FileFact, temp, line, .{});
        const width = @min(@as(u32, 250), fact.original_width);
        const resolved = try Registry.resolveWriter(&registry, temp, fact.requested_file, .thumbnail, if (width == 0) 1 else width, null);
        switch (fact.state) {
            .tiff_default_page => return error.UnexpectedTiffInFijianCapture,
            .eligible => {
                eligible += 1;
                if (resolved == null) std.debug.print("FJ_UNRESOLVED_ELIGIBLE file={s} mime={s} axes={d}x{d}\n", .{fact.requested_file, fact.mime, fact.original_width, fact.original_height});
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), resolved);
            },
            .missing => { missing += 1; try std.testing.expect(try Registry.isMissingFile(&registry, temp, fact.requested_file)); try std.testing.expect(resolved == null); },
            .unsupported => { unsupported += 1; try std.testing.expect(resolved == null); try std.testing.expect(!try Registry.isMissingFile(&registry, temp, fact.requested_file)); },
        }
    }
    std.debug.print("FJ_FIGURE_REPLAY eligible={d} missing={d} unsupported={d} core={s}\n", .{eligible, missing, unsupported, source.core.?});
    try std.testing.expectEqual(@as(usize, 199), eligible);
    try std.testing.expectEqual(@as(usize, 3), missing);
    try std.testing.expectEqual(@as(usize, 21), unsupported);
    try std.testing.expect(try Registry.resolveWriter(&registry, temp, "not-a-captured-file.png", .thumbnail, 250, null) == null);
}

const FjFigureMutation = struct {
    fn header(a: A, bytes: []const u8, key: []const u8, value: Value) ![]const u8 {
        const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.MissingHeader;
        var object = try std.json.parseFromSliceLeaky(Value, a, bytes[0..end], .{});
        try object.object.put(a, key, value);
        return std.mem.concat(a, u8, &.{try std.json.Stringify.valueAlloc(a, object, .{}), bytes[end..]});
    }
    fn refused(a: A, ns: *const namespaces.Registry, p: []const u8, r: []const u8, source_binding: DefaultsSource) !void {
        try std.testing.expectError(invalid, FjFigureCapture.load(a, ns, p, r, FjFigureCapture.site, source_binding));
    }
    fn plainRaw(a: A, mixed: bool) ![]const u8 {
        var lines = std.mem.splitScalar(u8, FjFigureCapture.raw, '\n');
        var h = try std.json.parseFromSliceLeaky(Value, a, lines.next().?, .{});
        _ = h.object.swapRemove("record_encoding");
        var out: std.ArrayList(u8) = .empty;
        try StreamTestSource.append(a, &out, h);
        var index: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var batch = try rawStreamRecordValue(a, line, true);
            if (mixed and index == 1) {
                const before = try string(batch, "response");
                const changed = try std.mem.replaceOwned(u8, a, before, fj_current_core, id_current_core);
                try std.testing.expect(!equal(before, changed));
                try batch.object.put(a, "response", .{ .string = changed });
            }
            try StreamTestSource.append(a, &out, batch);
            index += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), index);
        return out.toOwnedSlice(a);
    }
    fn reseal(a: A, raw: []const u8) ![]const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        const p = try header(a, FjFigureCapture.projection, "raw_sha256", .{ .string = hex });
        return header(a, p, "raw_bytes", .{ .integer = @intCast(raw.len) });
    }
};

test "Fijian full SQL Figure refuses incomplete supplemental and borrowed identity inputs" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, FjFigureCapture.namespace); defer ns.deinit();
    const binding = try FjFigureCapture.source(&ns);
    for ([_]i64{0, 222, 224}) |count| try FjFigureMutation.refused(a, &ns,
        try FjFigureMutation.header(temp, FjFigureCapture.projection, "records_count", .{ .integer = count }), FjFigureCapture.raw, binding);
    for ([_]struct { key: []const u8, value: Value }{
        .{ .key = "base_batches", .value = .{ .integer = 0 } },
        .{ .key = "observed_batches", .value = .{ .integer = 1 } },
        .{ .key = "replay_contract", .value = .{ .string = "wikidict.figure-files-replay.v5" } },
        .{ .key = "core_revision", .value = .{ .string = id_current_core } },
        .{ .key = "wiki", .value = .{ .string = "idwiktionary" } },
        .{ .key = "content_language", .value = .{ .string = "id" } },
    }) |change| try FjFigureMutation.refused(a, &ns,
        try FjFigureMutation.header(temp, FjFigureCapture.projection, change.key, change.value), FjFigureCapture.raw, binding);
    try FjFigureMutation.refused(a, &ns, FjFigureCapture.projection, FjFigureCapture.raw, .{ .core = id_current_core, .sha256 = binding.sha256 });
    try FjFigureMutation.refused(a, &ns, FjFigureCapture.projection, FjFigureCapture.raw, .{ .core = fj_current_core });
    var wrong_digest = binding.sha256.?; wrong_digest[0] ^= 1;
    try FjFigureMutation.refused(a, &ns, FjFigureCapture.projection, FjFigureCapture.raw, .{ .core = fj_current_core, .sha256 = wrong_digest });
    ns.source_sha256[0] ^= 1;
    try FjFigureMutation.refused(a, &ns, FjFigureCapture.projection, FjFigureCapture.raw, binding);
}

test "Fijian full SQL Figure refuses title reordering duplication and raw corruption" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, FjFigureCapture.namespace); defer ns.deinit();
    const binding = try FjFigureCapture.source(&ns);
    var lines = std.mem.splitScalar(u8, FjFigureCapture.projection, '\n');
    const h = lines.next().?; const first = lines.next().?; const second = lines.next().?;
    const rest = FjFigureCapture.projection[h.len + first.len + second.len + 3 ..];
    const reordered = try std.mem.concat(temp, u8, &.{h, "\n", second, "\n", first, "\n", rest});
    try FjFigureMutation.refused(a, &ns, reordered, FjFigureCapture.raw, binding);
    const duplicate = try std.mem.concat(temp, u8, &.{h, "\n", first, "\n", first, "\n", rest});
    try FjFigureMutation.refused(a, &ns, duplicate, FjFigureCapture.raw, binding);
    const truncated = FjFigureCapture.raw[0 .. FjFigureCapture.raw.len - 17];
    try FjFigureMutation.refused(a, &ns, FjFigureCapture.projection, truncated, binding);
}

test "Fijian full SQL Figure retains exact profile and complete media registration set" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, FjFigureCapture.namespace); defer ns.deinit();
    const binding = try FjFigureCapture.source(&ns);
    const tuple = mediaVariant(fj_current_core).?;
    try std.testing.expect(mediaSetAccepted(fj_current_core, tuple));
    try std.testing.expect(!mediaSetAccepted(fj_current_core, mediaVariant(id_current_core).?));
    for (0..tuple.len) |i| {
        var changed = tuple; changed[i] = media_extensions[i][1];
        try std.testing.expect(!mediaSetAccepted(fj_current_core, changed));
    }
    try std.testing.expect(!acceptedResponseCore(fj_current_core, true));
    try std.testing.expect(SqlFileEdition.select(fj_current_core, "idwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(id_current_core, "fjwiktionary") == null);
    for ([_][2][]const u8{
        .{"ff7c3b173e23b949a6235e21e2f7958940a3a3b6eec0c12e43d23da00856c5a3", "b179a762c5869e55c251998201f07ffb6b1e4331adaa9b02340903a91630ad0b"},
        .{"8caa27997faf3780e0a4e5968a7c11b79b9d497ddc39fab4eddffafea880dcb0", "39e50380e08c90c98551aed4002aaa49eebe26b2cc0a012a30258fa9c267868e"},
        .{"0d2bbd9a1280af0737d120ebbab18e794683ec3ab36d22c22e81ecdf902dd6fc", "3647c50813dac435030750cbc1805222bff5d5b4f797df03d5b3212bff8dffea"},
        .{"0576cdf9e81728d8980d2f841faeb27f37eab25307194d5c801f3bd94ee9b093", "772087505e58bce76966aacf01031d596b63aff9d6b5b3872dfec0dab602096e"},
        .{"f0249d3edd22bc57468000a39959d2dfc959dc4e", "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"},
    }) |pair| {
        const changed = try std.mem.replaceOwned(u8, temp, FjFigureCapture.projection, pair[0], pair[1]);
        try std.testing.expect(!equal(changed, FjFigureCapture.projection));
        try FjFigureMutation.refused(a, &ns, changed, FjFigureCapture.raw, binding);
    }
}

test "Fijian full SQL Figure rejects resealed mixed core batch after valid plain replay" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, FjFigureCapture.namespace); defer ns.deinit();
    const binding = try FjFigureCapture.source(&ns);
    const plain = try FjFigureMutation.plainRaw(temp, false);
    const projection = try FjFigureMutation.reseal(temp, plain);
    var accepted = try FjFigureCapture.load(a, &ns, projection, plain, FjFigureCapture.site, binding);
    accepted.deinit();
    const changed = try FjFigureMutation.plainRaw(temp, true);
    const changed_projection = try FjFigureMutation.reseal(temp, changed);
    try FjFigureMutation.refused(a, &ns, changed_projection, changed, binding);
}

// Actual Python capture-files outputs, four unchanged HTTP observations and
// the complete ordered dated-SQL title set. No invented ImageInfo response.
const ChrFigureCapture = struct {
    const fixture = "testdata/chr-current-figure/";
    const namespace = @embedFile(fixture ++ "namespace-registry.tsv");
    const defaults = @embedFile(fixture ++ "figure-siteinfo.raw.json");
    const projection = @embedFile(fixture ++ "figure-sizing.json");
    const raw = @embedFile(fixture ++ "figure-sizing.raw.json");
    const site = @embedFile(fixture ++ "figure-sizing.site.json");
    fn load(a: A, ns: *const namespaces.Registry, pbytes: []const u8, rbytes: []const u8, sbytes: []const u8, binding: DefaultsSource) !Registry {
        var p: StreamTestSource.Slice = .{ .bytes = pbytes };
        var r: StreamTestSource.Slice = .{ .bytes = rbytes };
        var projection_input = p.input(); var raw_input = r.input();
        return Registry.initStreamWithDefaults(a, &projection_input, &raw_input, sbytes, ns, binding);
    }
    fn source(ns: *const namespaces.Registry) !DefaultsSource {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(defaults, &digest, .{});
        return .{ .core = ns.currentFigureDefaultsCore(digest, true) orelse return error.MissingCherokeeDefaults, .sha256 = digest };
    }
};

test "Cherokee actual full SQL Figure capture replays all rows without unsupported authority" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, ChrFigureCapture.namespace); defer ns.deinit();
    const source = try ChrFigureCapture.source(&ns);
    var registry = try ChrFigureCapture.load(a, &ns, ChrFigureCapture.projection, ChrFigureCapture.raw, ChrFigureCapture.site, source);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const temp = arena.allocator();
    var lines = std.mem.splitScalar(u8, ChrFigureCapture.projection, '\n');
    _ = lines.next() orelse return error.MissingHeader;
    var eligible: usize = 0; var missing: usize = 0; var unsupported: usize = 0;
    var png_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const fact = try std.json.parseFromSliceLeaky(FileFact, temp, line, .{});
        const width = @min(@as(u32, 250), fact.original_width);
        const resolved = try Registry.resolveWriter(&registry, temp, fact.requested_file, .thumbnail, if (width == 0) 1 else width, null);
        switch (fact.state) {
            .tiff_default_page => return error.UnexpectedTiffInCherokeeCapture,
            .eligible => {
                eligible += 1;
                if (resolved == null) std.debug.print("CHR_UNRESOLVED_ELIGIBLE file={s} mime={s} axes={d}x{d}\n", .{fact.requested_file, fact.mime, fact.original_width, fact.original_height});
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), resolved);
                if (equal(fact.mime, "image/png")) {
                    png_count += 1;
                    const index = registry.fileRecordIndex(fact.requested_file) orelse return error.MissingPngRecord;
                    const record = registry.records[index];
                    try std.testing.expectEqualStrings(fact.file_sha1, record.file_sha1);
                    try std.testing.expectEqualStrings(fact.file_timestamp, record.file_timestamp);
                    try std.testing.expectEqualStrings(fact.canonical_file, registry.resolved_files[index]);
                    const intrinsic = (try Registry.resolveIntrinsicSize(&registry, temp, fact.requested_file)).?;
                    try std.testing.expectEqual(fact.original_width, intrinsic.width_px);
                    try std.testing.expectEqual(fact.original_height, intrinsic.height_px);
                    try std.testing.expectEqual(@as(?u32, fact.original_width),
                        try Registry.resolveWriterWidthLimit(&registry, temp, fact.requested_file, .thumbnail));
                    try std.testing.expect(try Registry.resolveWriter(&registry, temp, fact.requested_file,
                        .thumbnail, fact.original_width + 1, null) == null);
                }
            },
            .missing => { missing += 1; try std.testing.expect(try Registry.isMissingFile(&registry, temp, fact.requested_file)); try std.testing.expect(resolved == null); },
            .unsupported => { unsupported += 1; try std.testing.expect(resolved == null); try std.testing.expect(!try Registry.isMissingFile(&registry, temp, fact.requested_file)); },
        }
    }
    std.debug.print("CHR_FIGURE_REPLAY eligible={d} missing={d} unsupported={d} core={s}\n", .{eligible, missing, unsupported, source.core.?});
    try std.testing.expectEqual(@as(usize, 184), eligible);
    try std.testing.expectEqual(@as(usize, 59), png_count);
    // Independent literal axes and redirect identity from the frozen capture.
    const redirected = (try Registry.resolveIntrinsicSize(&registry, temp, "File:(R)-3-phenyl-cyclohanone.png")).?;
    try std.testing.expectEqual(@as(u32, 417), redirected.width_px);
    try std.testing.expectEqual(@as(u32, 114), redirected.height_px);
    try std.testing.expectEqualStrings("(R)-3-phenyl-cyclohexanone.png",
        (try Registry.resolveWriterCanonicalFile(&registry, temp, "File:(R)-3-phenyl-cyclohanone.png")).?);
    try std.testing.expectEqual(@as(?u32, 48),
        try Registry.resolveWriterWidthLimit(&registry, temp, "File:2rightarrow.png", .thumbnail));
    try std.testing.expectEqual(@as(usize, 2), missing);
    try std.testing.expectEqual(@as(usize, 3), unsupported);
    try std.testing.expect(try Registry.resolveWriter(&registry, temp, "not-a-captured-file.png", .thumbnail, 250, null) == null);
}

const ChrFigureMutation = struct {
    fn header(a: A, bytes: []const u8, key: []const u8, value: Value) ![]const u8 {
        const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.MissingHeader;
        var object = try std.json.parseFromSliceLeaky(Value, a, bytes[0..end], .{});
        try object.object.put(a, key, value);
        return std.mem.concat(a, u8, &.{try std.json.Stringify.valueAlloc(a, object, .{}), bytes[end..]});
    }
    fn refused(a: A, ns: *const namespaces.Registry, p: []const u8, r: []const u8, source_binding: DefaultsSource) !void {
        try std.testing.expectError(invalid, ChrFigureCapture.load(a, ns, p, r, ChrFigureCapture.site, source_binding));
    }
    fn plainRaw(a: A, mixed: bool) ![]const u8 {
        var lines = std.mem.splitScalar(u8, ChrFigureCapture.raw, '\n');
        var h = try std.json.parseFromSliceLeaky(Value, a, lines.next().?, .{});
        _ = h.object.swapRemove("record_encoding");
        var out: std.ArrayList(u8) = .empty;
        try StreamTestSource.append(a, &out, h);
        var index: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var batch = try rawStreamRecordValue(a, line, true);
            if (mixed and index == 1) {
                const before = try string(batch, "response");
                const changed = try std.mem.replaceOwned(u8, a, before, chr_current_core, id_current_core);
                try std.testing.expect(!equal(before, changed));
                try batch.object.put(a, "response", .{ .string = changed });
            }
            try StreamTestSource.append(a, &out, batch);
            index += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), index);
        return out.toOwnedSlice(a);
    }
    fn reseal(a: A, raw: []const u8) ![]const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        const p = try header(a, ChrFigureCapture.projection, "raw_sha256", .{ .string = hex });
        return header(a, p, "raw_bytes", .{ .integer = @intCast(raw.len) });
    }
};

test "Cherokee full SQL Figure refuses incomplete supplemental and borrowed identity inputs" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, ChrFigureCapture.namespace); defer ns.deinit();
    const binding = try ChrFigureCapture.source(&ns);
    for ([_]i64{0, 188, 190}) |count| try ChrFigureMutation.refused(a, &ns,
        try ChrFigureMutation.header(temp, ChrFigureCapture.projection, "records_count", .{ .integer = count }), ChrFigureCapture.raw, binding);
    for ([_]struct { key: []const u8, value: Value }{
        .{ .key = "base_batches", .value = .{ .integer = 0 } },
        .{ .key = "observed_batches", .value = .{ .integer = 1 } },
        .{ .key = "replay_contract", .value = .{ .string = "wikidict.figure-files-replay.v5" } },
        .{ .key = "core_revision", .value = .{ .string = id_current_core } },
        .{ .key = "wiki", .value = .{ .string = "idwiktionary" } },
        .{ .key = "content_language", .value = .{ .string = "id" } },
    }) |change| try ChrFigureMutation.refused(a, &ns,
        try ChrFigureMutation.header(temp, ChrFigureCapture.projection, change.key, change.value), ChrFigureCapture.raw, binding);
    try ChrFigureMutation.refused(a, &ns, ChrFigureCapture.projection, ChrFigureCapture.raw, .{ .core = id_current_core, .sha256 = binding.sha256 });
    try ChrFigureMutation.refused(a, &ns, ChrFigureCapture.projection, ChrFigureCapture.raw, .{ .core = chr_current_core });
    var wrong_digest = binding.sha256.?; wrong_digest[0] ^= 1;
    try ChrFigureMutation.refused(a, &ns, ChrFigureCapture.projection, ChrFigureCapture.raw, .{ .core = chr_current_core, .sha256 = wrong_digest });
    ns.source_sha256[0] ^= 1;
    try ChrFigureMutation.refused(a, &ns, ChrFigureCapture.projection, ChrFigureCapture.raw, binding);
}

test "Cherokee full SQL Figure refuses title reordering duplication and raw corruption" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, ChrFigureCapture.namespace); defer ns.deinit();
    const binding = try ChrFigureCapture.source(&ns);
    var lines = std.mem.splitScalar(u8, ChrFigureCapture.projection, '\n');
    const h = lines.next().?; const first = lines.next().?; const second = lines.next().?;
    const rest = ChrFigureCapture.projection[h.len + first.len + second.len + 3 ..];
    const reordered = try std.mem.concat(temp, u8, &.{h, "\n", second, "\n", first, "\n", rest});
    try ChrFigureMutation.refused(a, &ns, reordered, ChrFigureCapture.raw, binding);
    const duplicate = try std.mem.concat(temp, u8, &.{h, "\n", first, "\n", first, "\n", rest});
    try ChrFigureMutation.refused(a, &ns, duplicate, ChrFigureCapture.raw, binding);
    const truncated = ChrFigureCapture.raw[0 .. ChrFigureCapture.raw.len - 17];
    try ChrFigureMutation.refused(a, &ns, ChrFigureCapture.projection, truncated, binding);
}

test "Cherokee full SQL Figure retains exact profile and complete media registration set" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, ChrFigureCapture.namespace); defer ns.deinit();
    const binding = try ChrFigureCapture.source(&ns);
    const tuple = mediaVariant(chr_current_core).?;
    try std.testing.expect(mediaSetAccepted(chr_current_core, tuple));
    try std.testing.expect(!mediaSetAccepted(chr_current_core, mediaVariant(id_current_core).?));
    for (0..tuple.len) |i| {
        var changed = tuple; changed[i] = media_extensions[i][1];
        try std.testing.expect(!mediaSetAccepted(chr_current_core, changed));
    }
    try std.testing.expect(!acceptedResponseCore(chr_current_core, true));
    try std.testing.expect(SqlFileEdition.select(chr_current_core, "idwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(id_current_core, "chrwiktionary") == null);
    for ([_][2][]const u8{
        .{"ff7c3b173e23b949a6235e21e2f7958940a3a3b6eec0c12e43d23da00856c5a3", "b179a762c5869e55c251998201f07ffb6b1e4331adaa9b02340903a91630ad0b"},
        .{"4cfb479a505727cf091fa166bbfe973bc9dcc4d2fb5f08f6cef3dce8c34ac069", "39e50380e08c90c98551aed4002aaa49eebe26b2cc0a012a30258fa9c267868e"},
        .{"0d2bbd9a1280af0737d120ebbab18e794683ec3ab36d22c22e81ecdf902dd6fc", "3647c50813dac435030750cbc1805222bff5d5b4f797df03d5b3212bff8dffea"},
        .{"0576cdf9e81728d8980d2f841faeb27f37eab25307194d5c801f3bd94ee9b093", "772087505e58bce76966aacf01031d596b63aff9d6b5b3872dfec0dab602096e"},
        .{"f0249d3edd22bc57468000a39959d2dfc959dc4e", "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"},
    }) |pair| {
        const changed = try std.mem.replaceOwned(u8, temp, ChrFigureCapture.projection, pair[0], pair[1]);
        try std.testing.expect(!equal(changed, ChrFigureCapture.projection));
        try ChrFigureMutation.refused(a, &ns, changed, ChrFigureCapture.raw, binding);
    }
}

test "Cherokee full SQL Figure rejects resealed mixed core batch after valid plain replay" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, ChrFigureCapture.namespace); defer ns.deinit();
    const binding = try ChrFigureCapture.source(&ns);
    const plain = try ChrFigureMutation.plainRaw(temp, false);
    const projection = try ChrFigureMutation.reseal(temp, plain);
    var accepted = try ChrFigureCapture.load(a, &ns, projection, plain, ChrFigureCapture.site, binding);
    accepted.deinit();
    const changed = try ChrFigureMutation.plainRaw(temp, true);
    const changed_projection = try ChrFigureMutation.reseal(temp, changed);
    try ChrFigureMutation.refused(a, &ns, changed_projection, changed, binding);
}

test "Cherokee Figure defaults retain exact current core and authenticated preference" {
    const a = std.testing.allocator;
    var registry = try namespaces.Registry.init(a, ChrFigureCapture.namespace);
    defer registry.deinit();
    const raw = ChrFigureCapture.defaults;
    try registry.attachLanguageConversion(raw);
    const conversion_before = registry.literal_link_titles;
    const manual_before = registry.manual_conversion_context;
    try std.testing.expect(registry.figure_source_defaults == null);
    const actual = try registry.loadCurrentFigureDefaults(raw, true);
    std.debug.print("CHR_DEFAULTS_OBSERVED selected={any} namespace={s} defaults_bytes={d}\n", .{
        actual != null, std.fmt.bytesToHex(registry.source_sha256, .lower), raw.len });
    try std.testing.expect(actual != null);
    const defaults = actual.?;
    try std.testing.expect(!defaults.rtl);
    try std.testing.expectEqual(@as(?u32, 250), defaults.default_thumbnail_width);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const core = registry.currentFigureDefaultsCore(digest, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("0166e5e0b2b36580c0e973edc627ca5436b8d51f", core);
    try std.testing.expect(!std.mem.eql(u8, core, namespaces.Registry.id_current_figure_core));
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, false) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    try std.testing.expectEqual(conversion_before, registry.literal_link_titles);
    try std.testing.expectEqual(manual_before, registry.manual_conversion_context);
}

test "Cherokee Figure defaults refuse changed source namespace edition date and core" {
    const a = std.testing.allocator;
    var registry = try namespaces.Registry.init(a, ChrFigureCapture.namespace);
    defer registry.deinit();
    const raw = ChrFigureCapture.defaults;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw[0 .. raw.len - 1], true) == null);
    const changed_core = try std.mem.replaceOwned(u8, a, raw,
        "0166e5e0b2b36580c0e973edc627ca5436b8d51f", namespaces.Registry.id_current_figure_core);
    defer a.free(changed_core);
    try std.testing.expect(!std.mem.eql(u8, raw, changed_core));
    try std.testing.expect(try registry.loadCurrentFigureDefaults(changed_core, true) == null);
    registry.wiki = "idwiktionary";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.wiki = "chrwiktionary"; registry.content_language = "id";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.content_language = "chr"; registry.dump_date = "20260901";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.dump_date = "20261001"; registry.source_sha256[0] ^= 1;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    try std.testing.expect(registry.manual_conversion_context == null);
}

test "Cherokee Figure exact profile fields and media registration refuse borrowed authority" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, ChrFigureCapture.namespace); defer ns.deinit();
    const binding = try ChrFigureCapture.source(&ns);
    const end = std.mem.indexOfScalar(u8, ChrFigureCapture.projection, '\n').?;
    const header = try std.json.parseFromSliceLeaky(Value, temp, ChrFigureCapture.projection[0..end], .{});
    const source_profile = try field(header, "source_profile");
    var fields = source_profile.object.iterator();
    while (fields.next()) |pair| {
        if (pair.value_ptr.* != .string) continue;
        var changed = try std.json.parseFromSliceLeaky(Value, temp,
            try std.json.Stringify.valueAlloc(temp, source_profile, .{}), .{});
        const original = pair.value_ptr.string;
        const replacement = try temp.dupe(u8, original);
        try std.testing.expect(replacement.len > 0);
        replacement[0] = if (original[0] == '0') '1' else '0';
        try changed.object.put(temp, pair.key_ptr.*, .{ .string = replacement });
        try ChrFigureMutation.refused(a, &ns,
            try ChrFigureMutation.header(temp, ChrFigureCapture.projection, "source_profile", changed), ChrFigureCapture.raw, binding);
    }
    // Direct registration branch controls use the actual captured first response.
    const literal_set = [_][]const u8{
        "0dd1254beafb560f2cd76923c1997fb7d4aacda8", "f0249d3edd22bc57468000a39959d2dfc959dc4e",
        "0ee572467a13edd54af80ab38fed86d71cab6ebf", "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488",
    };
    const site = try std.json.parseFromSliceLeaky(Value, temp, ChrFigureCapture.site, .{});
    const query = try field(site, "query");
    const registered = try mediaRegistrationForCore(query, literal_set, chr_current_core);
    for (literal_set, registered) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    for (0..4) |case| {
        var altered = try std.json.parseFromSliceLeaky(Value, temp,
            try std.json.Stringify.valueAlloc(temp, query, .{}), .{});
        const extensions = altered.object.getPtr("extensions").?;
        const index = for (extensions.array.items, 0..) |item, i| {
            const kind = item.object.get("type") orelse continue;
            if (kind == .string and equal(kind.string, "media")) break i;
        } else return error.MissingMediaRegistration;
        switch (case) {
            0 => { _ = extensions.array.orderedRemove(index); },
            1 => try extensions.array.append(extensions.array.items[index]),
            2 => try extensions.array.items[index].object.put(temp, "vcs-version", .{ .string = "0000000000000000000000000000000000000000" }),
            3 => try extensions.array.items[index].object.put(temp, "name", .{ .string = "UnreviewedHandler" }),
            else => unreachable,
        }
        try std.testing.expectError(invalid, mediaRegistrationForCore(altered, literal_set, chr_current_core));
    }
    try std.testing.expect(!acceptedResponseCore(chr_current_core, true));
    try std.testing.expect(!acceptedResponseCore(chr_current_core, false));
    try std.testing.expect(SqlFileEdition.select(chr_current_core, "fjwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(fj_current_core, "chrwiktionary") == null);
}

// Exact dated RW normal capture and mutation controls; execution remains separate.
const RwFigureCapture = struct {
    const fixture = "testdata/rw-current-figure/";
    const namespace = @embedFile(fixture ++ "namespace-registry.tsv");
    const defaults = @embedFile(fixture ++ "figure-siteinfo.raw.json");
    const projection = @embedFile(fixture ++ "figure-sizing.json");
    const raw = @embedFile(fixture ++ "figure-sizing.raw.json");
    const site = @embedFile(fixture ++ "figure-sizing.site.json");
    fn load(a: A, ns: *const namespaces.Registry, pbytes: []const u8, rbytes: []const u8, sbytes: []const u8, binding: DefaultsSource) !Registry {
        var p: StreamTestSource.Slice = .{ .bytes = pbytes };
        var r: StreamTestSource.Slice = .{ .bytes = rbytes };
        var projection_input = p.input(); var raw_input = r.input();
        return Registry.initStreamWithDefaults(a, &projection_input, &raw_input, sbytes, ns, binding);
    }
    fn source(ns: *const namespaces.Registry) !DefaultsSource {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(defaults, &digest, .{});
        return .{ .core = ns.currentFigureDefaultsCore(digest, true) orelse return error.MissingRwandanDefaults, .sha256 = digest };
    }
};

test "Rwandan actual full SQL Figure capture replays all rows without unsupported authority" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, RwFigureCapture.namespace); defer ns.deinit();
    const source = try RwFigureCapture.source(&ns);
    var registry = try RwFigureCapture.load(a, &ns, RwFigureCapture.projection, RwFigureCapture.raw, RwFigureCapture.site, source);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const temp = arena.allocator();
    var lines = std.mem.splitScalar(u8, RwFigureCapture.projection, '\n');
    _ = lines.next() orelse return error.MissingHeader;
    var eligible: usize = 0; var missing: usize = 0; var unsupported: usize = 0;
    var png_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const fact = try std.json.parseFromSliceLeaky(FileFact, temp, line, .{});
        const width = @min(@as(u32, 250), fact.original_width);
        const resolved = try Registry.resolveWriter(&registry, temp, fact.requested_file, .thumbnail, if (width == 0) 1 else width, null);
        switch (fact.state) {
            .tiff_default_page => return error.UnexpectedTiffInRwandanCapture,
            .eligible => {
                eligible += 1;
                if (resolved == null) std.debug.print("RW_UNRESOLVED_ELIGIBLE file={s} mime={s} axes={d}x{d}\n", .{fact.requested_file, fact.mime, fact.original_width, fact.original_height});
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), resolved);
                if (equal(fact.mime, "image/png")) {
                    png_count += 1;
                    const index = registry.fileRecordIndex(fact.requested_file) orelse return error.MissingPngRecord;
                    const record = registry.records[index];
                    try std.testing.expectEqualStrings(fact.file_sha1, record.file_sha1);
                    try std.testing.expectEqualStrings(fact.file_timestamp, record.file_timestamp);
                    try std.testing.expectEqualStrings(fact.canonical_file, registry.resolved_files[index]);
                    const intrinsic = (try Registry.resolveIntrinsicSize(&registry, temp, fact.requested_file)).?;
                    try std.testing.expectEqual(fact.original_width, intrinsic.width_px);
                    try std.testing.expectEqual(fact.original_height, intrinsic.height_px);
                    try std.testing.expectEqual(@as(?u32, fact.original_width),
                        try Registry.resolveWriterWidthLimit(&registry, temp, fact.requested_file, .thumbnail));
                    try std.testing.expect(try Registry.resolveWriter(&registry, temp, fact.requested_file,
                        .thumbnail, fact.original_width + 1, null) == null);
                }
            },
            .missing => { missing += 1; try std.testing.expect(try Registry.isMissingFile(&registry, temp, fact.requested_file)); try std.testing.expect(resolved == null); },
            .unsupported => { unsupported += 1; try std.testing.expect(resolved == null); try std.testing.expect(!try Registry.isMissingFile(&registry, temp, fact.requested_file)); },
        }
    }
    std.debug.print("RW_FIGURE_REPLAY eligible={d} missing={d} unsupported={d} core={s}\n", .{eligible, missing, unsupported, source.core.?});
    try std.testing.expectEqual(@as(usize, 151), eligible);
    try std.testing.expectEqual(@as(usize, 50), png_count);
    // Independent literal ImageInfo facts for the actual Itumba photograph.
    const itumba = "Dosiye:A man walks through heavy rain under an umbrella in Kigali, Rwanda. Emmanuel Kwizera.jpg";
    const intrinsic = (try Registry.resolveIntrinsicSize(&registry, temp, itumba)).?;
    try std.testing.expectEqual(@as(u32, 1459), intrinsic.width_px);
    try std.testing.expectEqual(@as(u32, 973), intrinsic.height_px);
    const photo_index = registry.fileRecordIndex(itumba) orelse return error.MissingItumbaFile;
    try std.testing.expectEqualStrings("cd6d124f44485e1f3a7d69f097e3727d157d5e20", registry.records[photo_index].file_sha1);
    try std.testing.expectEqualStrings("2020-02-25T11:12:50Z", registry.records[photo_index].file_timestamp);
    try std.testing.expectEqual(@as(?u32, 48),
        try Registry.resolveWriterWidthLimit(&registry, temp, "Dosiye:2rightarrow.png", .thumbnail));
    try std.testing.expect(try Registry.isMissingFile(&registry, temp, "Dosiye:Sterkebak.jpg"));
    try std.testing.expect(!try Registry.isMissingFile(&registry, temp, "Dosiye:Wikimania 2022 Vector (2022) Presentation.pdf"));
    try std.testing.expectEqual(@as(usize, 1), missing);
    try std.testing.expectEqual(@as(usize, 1), unsupported);
    try std.testing.expect(try Registry.resolveWriter(&registry, temp, "not-a-captured-file.png", .thumbnail, 250, null) == null);
}

const RwFigureMutation = struct {
    fn header(a: A, bytes: []const u8, key: []const u8, value: Value) ![]const u8 {
        const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.MissingHeader;
        var object = try std.json.parseFromSliceLeaky(Value, a, bytes[0..end], .{});
        try object.object.put(a, key, value);
        return std.mem.concat(a, u8, &.{try std.json.Stringify.valueAlloc(a, object, .{}), bytes[end..]});
    }
    fn refused(a: A, ns: *const namespaces.Registry, p: []const u8, r: []const u8, source_binding: DefaultsSource) !void {
        try std.testing.expectError(invalid, RwFigureCapture.load(a, ns, p, r, RwFigureCapture.site, source_binding));
    }
    fn plainRaw(a: A, mixed: bool) ![]const u8 {
        var lines = std.mem.splitScalar(u8, RwFigureCapture.raw, '\n');
        var h = try std.json.parseFromSliceLeaky(Value, a, lines.next().?, .{});
        _ = h.object.swapRemove("record_encoding");
        var out: std.ArrayList(u8) = .empty;
        try StreamTestSource.append(a, &out, h);
        var index: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var batch = try rawStreamRecordValue(a, line, true);
            if (mixed and index == 1) {
                const before = try string(batch, "response");
                const changed = try std.mem.replaceOwned(u8, a, before, rw_current_core, id_current_core);
                try std.testing.expect(!equal(before, changed));
                try batch.object.put(a, "response", .{ .string = changed });
            }
            try StreamTestSource.append(a, &out, batch);
            index += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), index);
        return out.toOwnedSlice(a);
    }
    fn reseal(a: A, raw: []const u8) ![]const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        const p = try header(a, RwFigureCapture.projection, "raw_sha256", .{ .string = hex });
        return header(a, p, "raw_bytes", .{ .integer = @intCast(raw.len) });
    }
};

test "Rwandan full SQL Figure refuses incomplete supplemental and borrowed identity inputs" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, RwFigureCapture.namespace); defer ns.deinit();
    const binding = try RwFigureCapture.source(&ns);
    for ([_]i64{0, 152, 154}) |count| try RwFigureMutation.refused(a, &ns,
        try RwFigureMutation.header(temp, RwFigureCapture.projection, "records_count", .{ .integer = count }), RwFigureCapture.raw, binding);
    for ([_]struct { key: []const u8, value: Value }{
        .{ .key = "base_batches", .value = .{ .integer = 0 } },
        .{ .key = "observed_batches", .value = .{ .integer = 1 } },
        .{ .key = "replay_contract", .value = .{ .string = "wikidict.figure-files-replay.v5" } },
        .{ .key = "core_revision", .value = .{ .string = id_current_core } },
        .{ .key = "wiki", .value = .{ .string = "idwiktionary" } },
        .{ .key = "content_language", .value = .{ .string = "id" } },
    }) |change| try RwFigureMutation.refused(a, &ns,
        try RwFigureMutation.header(temp, RwFigureCapture.projection, change.key, change.value), RwFigureCapture.raw, binding);
    try RwFigureMutation.refused(a, &ns, RwFigureCapture.projection, RwFigureCapture.raw, .{ .core = id_current_core, .sha256 = binding.sha256 });
    try RwFigureMutation.refused(a, &ns, RwFigureCapture.projection, RwFigureCapture.raw, .{ .core = rw_current_core });
    var wrong_digest = binding.sha256.?; wrong_digest[0] ^= 1;
    try RwFigureMutation.refused(a, &ns, RwFigureCapture.projection, RwFigureCapture.raw, .{ .core = rw_current_core, .sha256 = wrong_digest });
    ns.source_sha256[0] ^= 1;
    try RwFigureMutation.refused(a, &ns, RwFigureCapture.projection, RwFigureCapture.raw, binding);
}

test "Rwandan full SQL Figure refuses title reordering duplication and raw corruption" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, RwFigureCapture.namespace); defer ns.deinit();
    const binding = try RwFigureCapture.source(&ns);
    var lines = std.mem.splitScalar(u8, RwFigureCapture.projection, '\n');
    const h = lines.next().?; const first = lines.next().?; const second = lines.next().?;
    const rest = RwFigureCapture.projection[h.len + first.len + second.len + 3 ..];
    const reordered = try std.mem.concat(temp, u8, &.{h, "\n", second, "\n", first, "\n", rest});
    try RwFigureMutation.refused(a, &ns, reordered, RwFigureCapture.raw, binding);
    const duplicate = try std.mem.concat(temp, u8, &.{h, "\n", first, "\n", first, "\n", rest});
    try RwFigureMutation.refused(a, &ns, duplicate, RwFigureCapture.raw, binding);
    const truncated = RwFigureCapture.raw[0 .. RwFigureCapture.raw.len - 17];
    try RwFigureMutation.refused(a, &ns, RwFigureCapture.projection, truncated, binding);
}

test "Rwandan full SQL Figure retains exact profile and complete media registration set" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, RwFigureCapture.namespace); defer ns.deinit();
    const binding = try RwFigureCapture.source(&ns);
    const tuple = mediaVariant(rw_current_core).?;
    try std.testing.expect(mediaSetAccepted(rw_current_core, tuple));
    try std.testing.expect(!mediaSetAccepted(rw_current_core, mediaVariant(id_current_core).?));
    for (0..tuple.len) |i| {
        var changed = tuple; changed[i] = media_extensions[i][1];
        try std.testing.expect(!mediaSetAccepted(rw_current_core, changed));
    }
    try std.testing.expect(!acceptedResponseCore(rw_current_core, true));
    try std.testing.expect(SqlFileEdition.select(rw_current_core, "idwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(id_current_core, "rwwiktionary") == null);
    for ([_][2][]const u8{
        .{"ff7c3b173e23b949a6235e21e2f7958940a3a3b6eec0c12e43d23da00856c5a3", "b179a762c5869e55c251998201f07ffb6b1e4331adaa9b02340903a91630ad0b"},
        .{"3d3267e2f112364a4d2922aee868842756bfd0175b9c171fd61e1faff2f96fd4", "39e50380e08c90c98551aed4002aaa49eebe26b2cc0a012a30258fa9c267868e"},
        .{"0d2bbd9a1280af0737d120ebbab18e794683ec3ab36d22c22e81ecdf902dd6fc", "3647c50813dac435030750cbc1805222bff5d5b4f797df03d5b3212bff8dffea"},
        .{"0576cdf9e81728d8980d2f841faeb27f37eab25307194d5c801f3bd94ee9b093", "772087505e58bce76966aacf01031d596b63aff9d6b5b3872dfec0dab602096e"},
        .{"f0249d3edd22bc57468000a39959d2dfc959dc4e", "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc"},
    }) |pair| {
        const changed = try std.mem.replaceOwned(u8, temp, RwFigureCapture.projection, pair[0], pair[1]);
        try std.testing.expect(!equal(changed, RwFigureCapture.projection));
        try RwFigureMutation.refused(a, &ns, changed, RwFigureCapture.raw, binding);
    }
}

test "Rwandan full SQL Figure rejects resealed mixed core batch after valid plain replay" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, RwFigureCapture.namespace); defer ns.deinit();
    const binding = try RwFigureCapture.source(&ns);
    const plain = try RwFigureMutation.plainRaw(temp, false);
    const projection = try RwFigureMutation.reseal(temp, plain);
    var accepted = try RwFigureCapture.load(a, &ns, projection, plain, RwFigureCapture.site, binding);
    accepted.deinit();
    const changed = try RwFigureMutation.plainRaw(temp, true);
    const changed_projection = try RwFigureMutation.reseal(temp, changed);
    try RwFigureMutation.refused(a, &ns, changed_projection, changed, binding);
}

test "Rwandan Figure defaults retain exact current core and authenticated preference" {
    const a = std.testing.allocator;
    var registry = try namespaces.Registry.init(a, RwFigureCapture.namespace);
    defer registry.deinit();
    const raw = RwFigureCapture.defaults;
    try registry.attachLanguageConversion(raw);
    const conversion_before = registry.literal_link_titles;
    const manual_before = registry.manual_conversion_context;
    try std.testing.expect(registry.figure_source_defaults == null);
    const actual = try registry.loadCurrentFigureDefaults(raw, true);
    std.debug.print("RW_DEFAULTS_OBSERVED selected={any} namespace={s} defaults_bytes={d}\n", .{
        actual != null, std.fmt.bytesToHex(registry.source_sha256, .lower), raw.len });
    try std.testing.expect(actual != null);
    const defaults = actual.?;
    try std.testing.expect(!defaults.rtl);
    try std.testing.expectEqual(@as(?u32, 250), defaults.default_thumbnail_width);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const core = registry.currentFigureDefaultsCore(digest, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("254d63631a948d3b0cdc0cb4646fe1e886703410", core);
    try std.testing.expect(!std.mem.eql(u8, core, namespaces.Registry.id_current_figure_core));
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, false) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    try std.testing.expectEqual(conversion_before, registry.literal_link_titles);
    try std.testing.expectEqual(manual_before, registry.manual_conversion_context);
}

test "Rwandan Figure defaults refuse changed source namespace edition date and core" {
    const a = std.testing.allocator;
    var registry = try namespaces.Registry.init(a, RwFigureCapture.namespace);
    defer registry.deinit();
    const raw = RwFigureCapture.defaults;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw[0 .. raw.len - 1], true) == null);
    const changed_core = try std.mem.replaceOwned(u8, a, raw,
        "254d63631a948d3b0cdc0cb4646fe1e886703410", namespaces.Registry.id_current_figure_core);
    defer a.free(changed_core);
    try std.testing.expect(!std.mem.eql(u8, raw, changed_core));
    try std.testing.expect(try registry.loadCurrentFigureDefaults(changed_core, true) == null);
    registry.wiki = "idwiktionary";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.wiki = "rwwiktionary"; registry.content_language = "id";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.content_language = "rw"; registry.dump_date = "20260901";
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    registry.dump_date = "20261001"; registry.source_sha256[0] ^= 1;
    try std.testing.expect(try registry.loadCurrentFigureDefaults(raw, true) == null);
    try std.testing.expect(registry.figure_source_defaults == null);
    try std.testing.expect(registry.manual_conversion_context == null);
}

test "Rwandan Figure exact profile fields and media registration refuse borrowed authority" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit(); const temp = arena.allocator();
    var ns = try namespaces.Registry.init(a, RwFigureCapture.namespace); defer ns.deinit();
    const binding = try RwFigureCapture.source(&ns);
    const end = std.mem.indexOfScalar(u8, RwFigureCapture.projection, '\n').?;
    const header = try std.json.parseFromSliceLeaky(Value, temp, RwFigureCapture.projection[0..end], .{});
    const source_profile = try field(header, "source_profile");
    var fields = source_profile.object.iterator();
    while (fields.next()) |pair| {
        if (pair.value_ptr.* != .string) continue;
        var changed = try std.json.parseFromSliceLeaky(Value, temp,
            try std.json.Stringify.valueAlloc(temp, source_profile, .{}), .{});
        const original = pair.value_ptr.string;
        const replacement = try temp.dupe(u8, original);
        try std.testing.expect(replacement.len > 0);
        replacement[0] = if (original[0] == '0') '1' else '0';
        try changed.object.put(temp, pair.key_ptr.*, .{ .string = replacement });
        try RwFigureMutation.refused(a, &ns,
            try RwFigureMutation.header(temp, RwFigureCapture.projection, "source_profile", changed), RwFigureCapture.raw, binding);
    }
    // Direct registration branch controls use the actual captured first response.
    const literal_set = [_][]const u8{
        "0dd1254beafb560f2cd76923c1997fb7d4aacda8", "f0249d3edd22bc57468000a39959d2dfc959dc4e",
        "0ee572467a13edd54af80ab38fed86d71cab6ebf", "9d3ea849f1ebb3aafe7d4f75228d41ef018ea488",
    };
    const site = try std.json.parseFromSliceLeaky(Value, temp, RwFigureCapture.site, .{});
    const query = try field(site, "query");
    const registered = try mediaRegistrationForCore(query, literal_set, rw_current_core);
    for (literal_set, registered) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    for (0..4) |case| {
        var altered = try std.json.parseFromSliceLeaky(Value, temp,
            try std.json.Stringify.valueAlloc(temp, query, .{}), .{});
        const extensions = altered.object.getPtr("extensions").?;
        const index = for (extensions.array.items, 0..) |item, i| {
            const kind = item.object.get("type") orelse continue;
            if (kind == .string and equal(kind.string, "media")) break i;
        } else return error.MissingMediaRegistration;
        switch (case) {
            0 => { _ = extensions.array.orderedRemove(index); },
            1 => try extensions.array.append(extensions.array.items[index]),
            2 => try extensions.array.items[index].object.put(temp, "vcs-version", .{ .string = "0000000000000000000000000000000000000000" }),
            3 => try extensions.array.items[index].object.put(temp, "name", .{ .string = "UnreviewedHandler" }),
            else => unreachable,
        }
        try std.testing.expectError(invalid, mediaRegistrationForCore(altered, literal_set, rw_current_core));
    }
    try std.testing.expect(!acceptedResponseCore(rw_current_core, true));
    try std.testing.expect(!acceptedResponseCore(rw_current_core, false));
    try std.testing.expect(SqlFileEdition.select(rw_current_core, "fjwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(fj_current_core, "rwwiktionary") == null);
}

const GvFigureCapture = struct {
    const fixture = "testdata/gv-current-figure/";
    const namespace = @embedFile(fixture ++ "namespace-registry.tsv");
    const defaults = @embedFile(fixture ++ "figure-siteinfo.raw.json");
    const projection = @embedFile(fixture ++ "figure-sizing.json");
    const raw = @embedFile(fixture ++ "figure-sizing.raw.json");
    const site = @embedFile(fixture ++ "figure-sizing.site.json");
    const map = "Coadan:IsleOfMan SheadingsAndParishes-en.svg";
    const logo = "Coadan:Wikipedia-logo-v2-gv.png";

    fn source(ns: *const namespaces.Registry) !DefaultsSource {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(defaults, &digest, .{});
        return .{
            .core = ns.currentFigureDefaultsCore(digest, true) orelse return error.MissingManxFigureDefaults,
            .sha256 = digest,
        };
    }

    fn load(a: A, ns: *const namespaces.Registry, pbytes: []const u8, rbytes: []const u8, sbytes: []const u8, binding: DefaultsSource) !Registry {
        var p: StreamTestSource.Slice = .{ .bytes = pbytes };
        var r: StreamTestSource.Slice = .{ .bytes = rbytes };
        var projection_input = p.input();
        var raw_input = r.input();
        return Registry.initStreamWithDefaults(a, &projection_input, &raw_input, sbytes, ns, binding);
    }

    fn changeHeader(a: A, p: []const u8, key: []const u8, item: Value) ![]const u8 {
        const end = std.mem.indexOfScalar(u8, p, '\n') orelse return error.MissingHeader;
        var value = try std.json.parseFromSliceLeaky(Value, a, p[0..end], .{});
        try value.object.put(a, key, item);
        return std.mem.concat(a, u8, &.{ try std.json.Stringify.valueAlloc(a, value, .{}), p[end..] });
    }
};

test "Manx current Figure replays the exact dated SQL inventory and both Mannin files" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, GvFigureCapture.namespace);
    defer ns.deinit();
    const binding = try GvFigureCapture.source(&ns);
    var registry = try GvFigureCapture.load(a, &ns, GvFigureCapture.projection, GvFigureCapture.raw, GvFigureCapture.site, binding);
    defer registry.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();

    var lines = std.mem.splitScalar(u8, GvFigureCapture.projection, '\n');
    _ = lines.next() orelse return error.MissingHeader;
    var eligible: usize = 0;
    var unsupported: usize = 0;
    var missing: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const fact = try std.json.parseFromSliceLeaky(FileFact, temp, line, .{});
        const width = @max(1, @min(@as(u32, 250), fact.original_width));
        const policy = try Registry.resolveWriter(&registry, temp, fact.requested_file, .thumbnail, width, null);
        const is_missing = try Registry.isMissingFile(&registry, temp, fact.requested_file);
        switch (fact.state) {
            .eligible => {
                eligible += 1;
                try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), policy);
                try std.testing.expect(!is_missing);
            },
            .unsupported => {
                unsupported += 1;
                try std.testing.expect(policy == null);
                try std.testing.expect(!is_missing);
            },
            .missing => {
                missing += 1;
                try std.testing.expect(policy == null);
                try std.testing.expect(is_missing);
            },
            .tiff_default_page => return error.UnexpectedTiffInManxCapture,
        }
        _ = scratch.reset(.retain_capacity);
    }
    try std.testing.expectEqual(@as(usize, 211), eligible);
    try std.testing.expectEqual(@as(usize, 4), unsupported);
    try std.testing.expectEqual(@as(usize, 0), missing);

    const files = [_]struct {
        name: []const u8, sha: []const u8, timestamp: []const u8,
        width: u32, height: u32, authored_width: u32,
    }{
        .{ .name = GvFigureCapture.map, .sha = "d0b469a406a7bddd33f6d594b3d967a3424cd501",
            .timestamp = "2008-01-17T12:48:28Z", .width = 1200, .height = 1100, .authored_width = 150 },
        .{ .name = GvFigureCapture.logo, .sha = "280bd526dcb1e3a74b9f23666dc9c3a87e356421",
            .timestamp = "2013-03-10T13:43:09Z", .width = 135, .height = 155, .authored_width = 50 },
    };
    for (files) |file| {
        const index = registry.fileRecordIndex(file.name) orelse return error.MissingManninFile;
        const record = registry.records[index];
        try std.testing.expectEqualStrings(file.name, registry.resolved_files[index]);
        try std.testing.expectEqualStrings(file.sha, record.file_sha1);
        try std.testing.expectEqualStrings(file.timestamp, record.file_timestamp);
        try std.testing.expectEqual(file.width, record.original_width);
        try std.testing.expectEqual(file.height, record.original_height);
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit),
            try Registry.resolveWriter(&registry, temp, file.name, .thumbnail, file.authored_width, null));
        try std.testing.expect(try Registry.resolveWriter(&registry, temp, file.name, .thumbnail, 0, null) == null);
        try std.testing.expect(try Registry.resolveWriter(&registry, temp, file.name, .framed, file.authored_width, null) == null);
    }
    const logo_axes = (try Registry.resolveIntrinsicSize(&registry, temp, GvFigureCapture.logo)) orelse return error.MissingManninIntrinsicAxes;
    try std.testing.expectEqual(@as(u32, 135), logo_axes.width_px);
    try std.testing.expectEqual(@as(u32, 155), logo_axes.height_px);
    try std.testing.expect(try Registry.resolveWriter(&registry, temp, GvFigureCapture.logo, .thumbnail, 136, null) == null);
    try std.testing.expect(try Registry.resolveWriter(&registry, temp, GvFigureCapture.map, .thumbnail, 150, 10) == null);
    try std.testing.expect(try Registry.resolveWriter(&registry, temp, "Coadan:Qx-unlisted-test.png", .thumbnail, 50, null) == null);
    try std.testing.expect(!try Registry.isMissingFile(&registry, temp, "Coadan:Qx-unlisted-test.png"));
    std.debug.print("GV_FIGURE_REPLAY eligible={d} unsupported={d} missing={d} core={s}\n",
        .{ eligible, unsupported, missing, binding.core.? });
}

test "Manx current Figure refuses borrowed and incomplete SQL Figure authority" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, GvFigureCapture.namespace);
    defer ns.deinit();
    const binding = try GvFigureCapture.source(&ns);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    try std.testing.expect(!acceptedResponseCore(gv_current_core, true));
    try std.testing.expect(SqlFileEdition.select(gv_current_core, "rwwiktionary") == null);
    try std.testing.expect(SqlFileEdition.select(rw_current_core, "gvwiktionary") == null);

    for ([_]struct { key: []const u8, item: Value }{
        .{ .key = "records_count", .item = .{ .integer = 214 } },
        .{ .key = "observed_batches", .item = .{ .integer = 1 } },
        .{ .key = "wiki", .item = .{ .string = "rwwiktionary" } },
        .{ .key = "core_revision", .item = .{ .string = rw_current_core } },
        .{ .key = "replay_contract", .item = .{ .string = "wikidict.figure-files-replay.v5" } },
    }) |case| {
        const changed = try GvFigureCapture.changeHeader(temp, GvFigureCapture.projection, case.key, case.item);
        try std.testing.expectError(invalid, GvFigureCapture.load(a, &ns, changed, GvFigureCapture.raw, GvFigureCapture.site, binding));
    }
    const end = std.mem.indexOfScalar(u8, GvFigureCapture.projection, '\n') orelse return error.MissingHeader;
    var header = try std.json.parseFromSliceLeaky(Value, temp, GvFigureCapture.projection[0..end], .{});
    const source_profile = header.object.getPtr("source_profile").?;
    const revisions = source_profile.object.getPtr("media_extensions").?;
    try revisions.object.put(temp, "TimedMediaHandler", .{ .string = "8d9c271fb65e04e13a16acc5d5ed7da1cc51accc" });
    const wrong_registration = try std.mem.concat(temp, u8, &.{
        try std.json.Stringify.valueAlloc(temp, header, .{}), GvFigureCapture.projection[end..],
    });
    try std.testing.expectError(invalid, GvFigureCapture.load(a, &ns, wrong_registration, GvFigureCapture.raw, GvFigureCapture.site, binding));
    var wrong_hash = binding.sha256.?;
    wrong_hash[0] ^= 1;
    for ([_]DefaultsSource{ .{ .core = null }, .{ .core = gv_current_core },
        .{ .core = rw_current_core, .sha256 = binding.sha256 }, .{ .core = gv_current_core, .sha256 = wrong_hash },
    }) |source| {
        try std.testing.expectError(invalid, GvFigureCapture.load(a, &ns, GvFigureCapture.projection, GvFigureCapture.raw, GvFigureCapture.site, source));
    }
    const raw = GvFigureCapture.raw;
    try std.testing.expectError(invalid, GvFigureCapture.load(a, &ns, GvFigureCapture.projection, raw[0 .. raw.len - 1], GvFigureCapture.site, binding));
    ns.source_sha256[0] ^= 1;
    try std.testing.expectError(invalid, GvFigureCapture.load(a, &ns, GvFigureCapture.projection, raw, GvFigureCapture.site, binding));
}

test "Manx WMF7 Figure binds actual defaults and first media registration across epochs" {
    const a = std.testing.allocator;
    var ns = try namespaces.Registry.init(a, GvFigureCapture.namespace);
    defer ns.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const defaults = @embedFile("testdata/gv-current-figure/defaults-wmf7.envelope.json");
    const compressed = @embedFile("testdata/gv-current-figure/first-wmf7.tar.gz");
    try std.testing.expect(digestMatches(compressed, "1744a00b59c2d74c4d613b5c90f4e3edf5ac94878cdf5bb83eb54fe794140c9e"));
    var input: std.Io.Reader = .fixed(compressed);
    var inflate: std.compress.flate.Decompress = .init(&input, .gzip, &.{});
    const tar_bytes = try inflate.reader.allocRemaining(temp, .limited(160 * 1024));
    try std.testing.expect(inflate.err == null and inflate.state == .end);
    var tar: std.Io.Reader = .fixed(tar_bytes);
    var name: [128]u8 = undefined;
    var link: [128]u8 = undefined;
    var members = std.tar.Iterator.init(&tar, .{ .file_name_buffer = &name, .link_name_buffer = &link });
    const site = while (try members.next()) |member| {
        if (!equal(member.name, "file-metadata.response-000001-01.raw.json")) continue;
        try std.testing.expect(member.kind == .file and member.size == 107345);
        break try tar.take(107345);
    } else return error.MissingFirstResponse;
    try std.testing.expect(digestMatches(defaults, "2d70ef86c3e95a1f8fbcb560061582a09d6972de40aa35a77001a9d2c5afadfc"));
    try std.testing.expect(digestMatches(site, "17e92f191ee266068b0868b7bd96849404c699ac7722ff3f5aaaa6ced95ff670"));
    const bound = (try ns.loadCurrentFigureDefaults(defaults, true)) orelse return error.MissingManxFigureDefaults;
    try std.testing.expect(!bound.rtl);
    try std.testing.expectEqual(@as(?u32, 250), bound.default_thumbnail_width);
    try std.testing.expect(try ns.loadCurrentFigureDefaults(defaults, false) == null);

    const current = SqlFileEdition.select(gv_wmf7_core, ns.wiki).?;
    const previous = SqlFileEdition.select(gv_current_core, ns.wiki).?;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(defaults, &digest, .{});
    const old_binding = try GvFigureCapture.source(&ns);
    try std.testing.expect(current.defaultsMatch(&ns, digest));
    try std.testing.expect(!previous.defaultsMatch(&ns, digest));
    try std.testing.expect(!current.defaultsMatch(&ns, old_binding.sha256.?));
    try std.testing.expect(previous.defaultsMatch(&ns, old_binding.sha256.?));
    try std.testing.expectEqualStrings(gv_wmf7_core, ns.currentFigureDefaultsCore(digest, true).?);
    try std.testing.expect(SqlFileEdition.select(gv_wmf7_core, "rwwiktionary") == null);
    try std.testing.expect(!acceptedResponseCore(gv_wmf7_core, true));

    const old_site = try std.json.parseFromSliceLeaky(Value, temp, GvFigureCapture.site, .{});
    const server = "//gv.wiktionary.org";
    const old_query = try generalWithEpoch(old_site, ns.wiki, "gv", server, gv_current_core, true, .dated_sql);
    const old_registration = try mediaRegistration(old_query, null);
    const header_end = std.mem.indexOfScalar(u8, GvFigureCapture.projection, '\n') orelse return error.MissingHeader;
    const old_header = try std.json.parseFromSliceLeaky(Value, temp, GvFigureCapture.projection[0..header_end], .{});
    const old_profile = try field(old_header, "source_profile");
    try profile(old_profile, GvFigureCapture.site, gv_current_core, ns.wiki, null);
    try std.testing.expect(!mediaSetAccepted(gv_wmf7_core, old_registration));
    try std.testing.expectError(invalid, profile(old_profile, GvFigureCapture.site, gv_wmf7_core, ns.wiki, null));
    const response = try std.json.parseFromSliceLeaky(Value, temp, site, .{});
    const query = try generalWithEpoch(response, ns.wiki, "gv", server, gv_wmf7_core, true, .dated_sql);
    const revisions = try mediaRegistration(query, null);

    // The reference header supplies the 23 unchanged leaf hashes. The five
    // replacements are independent measurements of the WMF7 source files.
    const changed_fields = [_][2][]const u8{
        .{ "file_sha256", "fd577578d66a1a11373631d9be513d6c6d6c21a4b1d71604b29136796193516c" },
        .{ "main_config_schema_sha256", "f863d211b55d54812df8c59e459b8b8f6064d7aaed5823fb0dd96c2303624ab0" },
        .{ "service_wiring_sha256", "f99ff3c9359cd9bac0982bbdad94f4424cdc6dc8efbb3612e198399bf758341b" },
        .{ "wmf_common_sha256", "d2d10c1fcfa4d2119de6c8204fc22ca08f44bd4ef32f51b599ce113669fb6a32" },
        .{ "wmf_initialise_sha256", "7e712b17fc468fdd6522cb12af4291341601f303d2bc5d3874c5ff1ec52e1b7d" },
    };
    var current_profile = old_profile;
    var previous_values: [changed_fields.len]Value = undefined;
    for (changed_fields, 0..) |pair, i| {
        const slot = current_profile.object.getPtr(pair[0]) orelse return error.MissingProfileField;
        previous_values[i] = slot.*;
        slot.* = .{ .string = pair[1] };
    }
    const extensions = current_profile.object.getPtr("media_extensions") orelse return error.MissingRegistration;
    for (media_extensions, revisions) |extension, revision| {
        const slot = extensions.object.getPtr(extension[0]) orelse return error.MissingRegistration;
        slot.* = .{ .string = revision };
    }
    const site_hash = current_profile.object.getPtr("site_raw_sha256") orelse return error.MissingSiteHash;
    site_hash.* = .{ .string = "17e92f191ee266068b0868b7bd96849404c699ac7722ff3f5aaaa6ced95ff670" };
    try profile(current_profile, site, gv_wmf7_core, ns.wiki, null);
    try std.testing.expectError(invalid, profile(current_profile, GvFigureCapture.site, gv_wmf7_core, ns.wiki, null));
    try std.testing.expectError(invalid, profile(current_profile, site, gv_current_core, ns.wiki, null));
    for (changed_fields, previous_values) |pair, previous_value| {
        const slot = current_profile.object.getPtr(pair[0]).?;
        slot.* = previous_value;
        try std.testing.expectError(invalid, profile(current_profile, site, gv_wmf7_core, ns.wiki, null));
        slot.* = .{ .string = pair[1] };
    }
    try std.testing.expect(!mediaSetAccepted(gv_current_core, revisions));
    try std.testing.expectError(invalid, mediaRegistration(query, old_registration));
    for ([_]usize{ 1, 2 }) |changed_extension| {
        var mixed = revisions;
        mixed[changed_extension] = old_registration[changed_extension];
        try std.testing.expect(!mediaSetAccepted(gv_wmf7_core, mixed));
    }
    try std.testing.expectError(invalid, generalWithEpoch(response, ns.wiki, "gv", server, gv_wmf7_core, true, .ordinary));
    const mixed_general = response.object.get("query").?.object.get("general").?;
    var wrong_generator = mixed_general;
    try wrong_generator.object.put(temp, "generator", .{ .string = "MediaWiki 1.48.0-wmf.6" });
    var wrong_query = query;
    try wrong_query.object.put(temp, "general", wrong_generator);
    var wrong_response = response;
    try wrong_response.object.put(temp, "query", wrong_query);
    try std.testing.expectError(invalid, generalWithEpoch(wrong_response, ns.wiki, "gv", server, gv_wmf7_core, true, .dated_sql));
    std.debug.print("GV_WMF7_DEFAULTS_FIRST_REGISTRATION_MATCHED\n", .{});
}

test "WMF9 ordinary SQL needs the V4 leaves, exact registration and deployment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const site =
        \\{"query":{"general":{"wikiid":"piwiktionary","lang":"pi","server":"//pi.wiktionary.org","git-hash":"1926376d4a1eb25801d603d6df59268826efd4bb","generator":"MediaWiki 1.48.0-wmf.9","rtl":false,"case":"case-sensitive","thumblimits":{"0":180,"1":250,"2":400}}}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(Value, a, site, .{});
    const server = "//pi.wiktionary.org";
    _ = try generalWithEpoch(parsed, "piwiktionary", "pi", server, wmf9_core, true, .wmf9_sql);
    try std.testing.expectError(invalid, generalWithEpoch(parsed, "piwiktionary", "pi", server, wmf9_core, false, .wmf9_sql));
    try std.testing.expectError(invalid, generalWithEpoch(parsed, "piwiktionary", "pi", server, wmf9_core, true, .ordinary));
    try std.testing.expectError(invalid, generalWithEpoch(parsed, "piwiktionary", "pi", server, gv_wmf7_core, true, .wmf9_sql));
    try std.testing.expect(!compatibleResponseCore(current_core, wmf9_core, true));

    const end = std.mem.indexOfScalar(u8, GvFigureCapture.projection, '\n') orelse return error.MissingHeader;
    const header = try std.json.parseFromSliceLeaky(Value, a, GvFigureCapture.projection[0..end], .{});
    var model = try field(header, "source_profile");
    const old_handler = try field(model, "bitmap_handler_sha256");
    for (wmf9_profile_strings) |pair| model.object.getPtr(pair[0]).?.* = .{ .string = pair[1] };
    const extensions = model.object.getPtr("media_extensions").?;
    const revisions = mediaVariant(wmf9_core).?;
    for (media_extensions, revisions) |pair, revision| extensions.object.getPtr(pair[0]).?.* = .{ .string = revision };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(site, &digest, .{});
    const hex_digest = std.fmt.bytesToHex(digest, .lower);
    model.object.getPtr("site_raw_sha256").?.* = .{ .string = &hex_digest };
    try profile(model, site, wmf9_core, "piwiktionary", null);
    for (0..revisions.len) |i| {
        var mixed = revisions;
        mixed[i] = mediaVariant(gv_wmf7_core).?[i];
        try std.testing.expect(!mediaSetAccepted(wmf9_core, mixed));
    }
    model.object.getPtr("bitmap_handler_sha256").?.* = old_handler;
    try std.testing.expectError(invalid, profile(model, site, wmf9_core, "piwiktionary", null));
}

test "Limburgish XCF thumbnail proof preserves unsupported file classification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const image = try std.json.parseFromSliceLeaky(Value, a,
        \\{"size":1833,"metadata":[{"name":"colorType","value":"truecolour-alpha"}]}
    , .{});
    var fact = FileFact{
        .requested_file = "Plaetje:Blank file.xcf", .canonical_file = "Plaetje:Blank file.xcf", .batch = 15,
        .file_sha1 = "e1f6d0aa446e24054fb60d0f4cbfea268449b0be", .file_timestamp = "2015-09-08T22:08:12Z",
        .original_width = 640, .original_height = 400, .mime = "image/x-xcf",
        .mediatype = "BITMAP", .state = .unsupported,
    };
    try std.testing.expect(xcfThumbnailAxes(fact, wmf9_core, "shared", image));
    try std.testing.expect(!xcfThumbnailAxes(fact, current_core, "shared", image));
    try std.testing.expect(!xcfThumbnailAxes(fact, wmf9_core, "local", image));
    try std.testing.expect(!xcfThumbnailAxes(fact, wmf9_core, "shared", try std.json.parseFromSliceLeaky(Value, a, "{\"size\":1833}", .{})));
    fact.state = .eligible;
    try std.testing.expect(!xcfThumbnailAxes(fact, wmf9_core, "shared", image));
    fact.state = .unsupported;
    fact.original_width = 0;
    try std.testing.expect(!xcfThumbnailAxes(fact, wmf9_core, "shared", image));
    fact.original_width = 640;
    var ns = try TestSource.namespace(std.testing.allocator);
    defer ns.deinit();
    const key = try canonicalFile(a, &ns, "Blank file.xcf");
    const registry = Registry{ .arena = arena, .namespace_catalog = &ns, .file_authority = true,
        .records = &.{boundedThumbnailRecord(fact, key)}, .height_bound_records = &.{.none} };
    for ([_]u32{ 1, 250, 640 }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, key, .thumbnail, width, null));
    for ([_]?u32{ null, 0, 641 }) |width|
        try std.testing.expect(try Registry.resolve(&registry, a, key, .thumbnail, width, null) == null);
    try std.testing.expect(try Registry.resolve(&registry, a, key, .thumbnail, 250, 156) == null);
    try std.testing.expect(try Registry.resolve(&registry, a, key, .framed, null, null) == null);
    try std.testing.expect(try Registry.resolveDefaultTiffPage(&registry, a, key, .thumbnail, 250, null) == null);
    try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, key) == null);
}

test "Bengali WMF9 simple WebP grants bounded thumbnail widths only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = "চিত্র:GSLV F16 during Liftoff carrying NISAR.webp";
    const fact = FileFact{
        .requested_file = title, .canonical_file = title, .batch = 128,
        .file_sha1 = "d9fba7953c2c21ebb1f01a05f9e7e51157408655", .file_timestamp = "2025-11-23T06:23:28Z",
        .original_width = 2152, .original_height = 2852, .mime = "image/webp", .mediatype = "BITMAP", .state = .unsupported,
    };
    const raw =
        \\{"size":33894,"metadata":[{"name":"compression","value":"lossy"},{"name":"width","value":2152},{"name":"height","value":2852},{"name":"metadata","value":[{"name":"_MW_WEBP_VERSION","value":2}]}]}
    ;
    const image = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    try std.testing.expect(try webpThumbnailAxes(a, fact, wmf9_core, "shared", image));
    try std.testing.expect(!try webpThumbnailAxes(a, fact, current_core, "shared", image));
    try std.testing.expect(!try webpThumbnailAxes(a, fact, wmf9_core, "local", image));
    try std.testing.expectError(invalid, staticWebPAxes(a, image, 2152, 2852));
    try std.testing.expectError(invalid, staticWebPAxesIn(a, image, 2152, 2851, true));
    var v3 = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    const members = v3.object.getPtr("metadata").?;
    (try StaticWebPTestSource.member(try StaticWebPTestSource.member(members, "metadata"), "_MW_WEBP_VERSION")).* = .{ .integer = 3 };
    try members.array.append(try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"bits\",\"value\":8}", .{}));
    try std.testing.expect(try webpThumbnailAxes(a, fact, wmf9_core, "shared", v3));
    try std.testing.expectError(invalid, staticWebPAxes(a, v3, 2152, 2852));
    (try StaticWebPTestSource.member(members, "bits")).* = .{ .integer = 16 };
    try std.testing.expect(!try webpThumbnailAxes(a, fact, wmf9_core, "shared", v3));
    for (0..4) |mode| {
        var altered = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        const fields = altered.object.getPtr("metadata").?;
        switch (mode) {
            0 => (try StaticWebPTestSource.member(try StaticWebPTestSource.member(fields, "metadata"), "_MW_WEBP_VERSION")).* = .{ .integer = 3 },
            1 => (try StaticWebPTestSource.member(fields, "compression")).* = .{ .string = "unknown" },
            2 => try fields.array.append(try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"animated\",\"value\":true}", .{})),
            else => try fields.array.append(try std.json.parseFromSliceLeaky(Value, a, "{\"name\":\"transparency\",\"value\":false}", .{})),
        }
        try std.testing.expect(!try webpThumbnailAxes(a, fact, wmf9_core, "shared", altered));
    }
    var ns = try TestSource.namespace(std.testing.allocator);
    defer ns.deinit();
    const key = try canonicalFile(a, &ns, "GSLV F16 during Liftoff carrying NISAR.webp");
    const registry = Registry{ .arena = arena, .namespace_catalog = &ns, .file_authority = true,
        .records = &.{boundedThumbnailRecord(fact, key)}, .height_bound_records = &.{.none} };
    for ([_]u32{ 1, 250, 2152 }) |width|
        try std.testing.expectEqual(@as(?types.FigureSizingPolicy, .requested_fit), try Registry.resolve(&registry, a, key, .thumbnail, width, null));
    try std.testing.expect(try Registry.resolve(&registry, a, key, .thumbnail, 2153, null) == null);
    try std.testing.expect(try Registry.resolve(&registry, a, key, .thumbnail, 250, 250) == null);
    try std.testing.expect(try Registry.resolve(&registry, a, key, .framed, null, null) == null);
    try std.testing.expect(try Registry.resolveIntrinsicSize(&registry, a, key) == null);
}

test "case-sensitive repository PNG requires exact Commons capitalization and page flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const canonical = "Ficheiro:Aries.png";
    const requested = "Ficheiro:aries.png";
    const page = try std.json.parseFromSliceLeaky(Value, a, "{\"missing\":true,\"known\":true}", .{});
    try std.testing.expect(sharedPngKey(requested, canonical, page));
    for ([_][]const u8{ "File:aries.png", "Ficheiro:Aries.png", "Ficheiro:arIes.png", "Ficheiro:aries.PNG", "Ficheiro:" }) |other|
        try std.testing.expect(!sharedPngKey(other, canonical, page));
    for ([_][]const u8{
        "{\"missing\":true}",
        "{\"missing\":false,\"known\":true}",
        "{\"missing\":true,\"known\":1}",
        "{\"missing\":true,\"known\":true,\"pageid\":123}",
    }) |raw| {
        const invalid_page = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        try std.testing.expect(!sharedPngKey(requested, canonical, invalid_page));
    }
}
