//! Source proposal only: no codec tag, media-kind alias or reader dispatch.
const std = @import("std");

/// Exact milliseconds; no float rounding and no duration inference.
pub const Clip = struct {
    start_ms: u32,
    end_ms: u32,
    pub fn valid(self: Clip) bool { return self.start_ms < self.end_ms; }
};
pub const Source = struct {
    url: []const u8,
    mime: []const u8,
    transcode_key: []const u8,
    width_px: u32,
    height_px: u32,
};
pub const Control = struct {
    width_px: u32,
    height_px: u32,
    requested: Clip,
    /// Bounds retained in each source URL fragment; NOT measured playable duration.
    observed: Clip,
    poster_url: []const u8,
    sources: []const Source,

    /// Canonical UTF-8 URI-component spelling of this exact authored filename.
    /// Never decode a remote URL, infer aliases, or case-fold a File target.
    pub fn matchesFile(self: Control, file: []const u8) bool {
        if (!self.valid() or file.len == 0 or file.len > 1024 or !std.unicode.utf8ValidateSlice(file)) return false;
        var encoded: [3072]u8 = undefined;
        var n: usize = 0;
        const hex = "0123456789ABCDEF";
        for (file) |c| {
            if (c < 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "/\\?#%", c) != null) return false;
            if (c == ' ') {
                encoded[n] = '_'; n += 1;
            } else if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-().", c) != null) {
                encoded[n] = c; n += 1;
            } else {
                encoded[n] = '%'; encoded[n + 1] = hex[c >> 4]; encoded[n + 2] = hex[c & 15]; n += 3;
            }
        }
        for (self.sources) |source| {
            const repository = sourceRepository(source, self.observed) orelse return false;
            if (!std.mem.eql(u8, repository.file, encoded[0..n])) return false;
        }
        return true;
    }

    pub fn valid(self: Control) bool {
        if (!axis(self.width_px) or !axis(self.height_px) or
            !self.requested.valid() or !self.observed.valid() or
            self.observed.start_ms != self.requested.start_ms or self.observed.end_ms > self.requested.end_ms or
            self.sources.len == 0 or self.sources.len > 8) return false;
        var repository: ?Repository = null;
        for (self.sources, 0..) |source, i| {
            if (!axis(source.width_px) or !axis(source.height_px)) return false;
            const selected = sourceRepository(source, self.observed) orelse return false;
            if (repository) |first| {
                if (!std.mem.eql(u8, first.directory, selected.directory)) return false;
            } else repository = selected;
            for (self.sources[0..i]) |prior| if (std.mem.eql(u8, prior.url, source.url) or
                std.mem.eql(u8, prior.transcode_key, source.transcode_key)) return false;
        }
        return posterMatches(self.poster_url, repository.?, self.width_px, self.requested.start_ms);
    }
};
fn axis(n: u32) bool { return n > 0 and n <= 65535; }
const Repository = struct { directory: []const u8, file: []const u8, output: []const u8 };
fn lowerHex(c: u8) bool { return std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'); }
fn upperHex(c: u8) ?u8 {
    if (std.ascii.isDigit(c)) return c - '0';
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}
// Closed URI path-component syntax: ASCII unreserved plus literal parentheses
// and canonical percent escapes. No control, slash, backslash, URL delimiter or
// percent re-encoding. This is structural validation, not file identity authority.
fn fileComponent(s: []const u8) bool {
    if (s.len == 0 or s.len > 1024 or !std.mem.endsWith(u8, s, ".webm")) return false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-().", c) != null) continue;
        if (c != '%' or i + 2 >= s.len) return false;
        const hi = upperHex(s[i + 1]) orelse return false;
        const lo = upperHex(s[i + 2]) orelse return false;
        const decoded = hi * 16 + lo;
        if (decoded < 0x20 or decoded == 0x7f or std.mem.indexOfScalar(u8, "/\\?#%", decoded) != null) return false;
        i += 2;
    }
    return true;
}
fn repositoryPath(s: []const u8) ?Repository {
    var parts = std.mem.splitScalar(u8, s, '/');
    const one = parts.next() orelse return null;
    const two = parts.next() orelse return null;
    const file = parts.next() orelse return null;
    const output = parts.next() orelse return null;
    if (parts.next() != null or one.len != 1 or two.len != 2 or two[0] != one[0] or
        !lowerHex(one[0]) or !lowerHex(two[1]) or !fileComponent(file) or output.len == 0) return null;
    return .{ .directory = s[0 .. one.len + two.len + file.len + 2], .file = file, .output = output };
}
fn clockText(ms: u32, buffer: []u8) ?[]const u8 {
    const seconds = ms / 1000;
    const whole = std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}:{d:0>2}", .{seconds / 3600, (seconds / 60) % 60, seconds % 60}) catch return null;
    if (ms % 1000 == 0) return whole;
    const fraction = std.fmt.bufPrint(buffer[whole.len..], ".{d:0>3}", .{ms % 1000}) catch return null;
    var n = whole.len + fraction.len;
    while (buffer[n - 1] == '0') n -= 1;
    return buffer[0..n];
}
fn sourceRepository(source: Source, clip: Clip) ?Repository {
    const suffix: []const u8 = if (std.mem.eql(u8, source.mime, "video/webm; codecs=\"vp9, opus\"")) ".vp9.webm"
        else if (std.mem.eql(u8, source.mime, "video/quicktime; codecs=\"mp4v\"")) ".mpeg4.mov" else return null;
    var key_buffer: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buffer, "{d}p{s}", .{source.height_px, suffix}) catch return null;
    if (!std.mem.eql(u8, key, source.transcode_key)) return null;
    const prefix = "https://upload.wikimedia.org/wikipedia/commons/transcoded/";
    if (source.url.len > 4096 or !std.mem.startsWith(u8, source.url, prefix)) return null;
    const remainder = source.url[prefix.len..];
    const hash = std.mem.indexOfScalar(u8, remainder, '#') orelse return null;
    const selected = repositoryPath(remainder[0..hash]) orelse return null;
    if (selected.output.len != selected.file.len + 1 + key.len or
        !std.mem.startsWith(u8, selected.output, selected.file) or selected.output[selected.file.len] != '.' or
        !std.mem.eql(u8, selected.output[selected.file.len + 1..], key)) return null;
    var first_buffer: [32]u8 = undefined; var last_buffer: [32]u8 = undefined; var fragment_buffer: [80]u8 = undefined;
    const first = clockText(clip.start_ms, &first_buffer) orelse return null;
    const last = clockText(clip.end_ms, &last_buffer) orelse return null;
    const fragment = std.fmt.bufPrint(&fragment_buffer, "t={s},{s}", .{first,last}) catch return null;
    if (!std.mem.eql(u8, remainder[hash + 1..], fragment)) return null;
    return selected;
}
fn posterMatches(url: []const u8, source: Repository, width: u32, start_ms: u32) bool {
    const prefix = "https://thumb.wikimedia.org/wikipedia/commons/thumb/";
    if (url.len > 4096 or !std.mem.startsWith(u8, url, prefix)) return false;
    const remainder = url[prefix.len..];
    const question = std.mem.indexOfScalar(u8, remainder, '?') orelse return false;
    const selected = repositoryPath(remainder[0..question]) orelse return false;
    if (!std.mem.eql(u8, selected.directory, source.directory)) return false;
    // The elected first grammar observes integral poster seek times. Fractional
    // poster requests need their own exact URI spelling, never rounding here.
    if (start_ms % 1000 != 0) return false;
    var buffer: [64]u8 = undefined;
    const lead = std.fmt.bufPrint(&buffer, "{d}px-seek%3D{d}-", .{width, start_ms / 1000}) catch return false;
    if (selected.output.len != lead.len + selected.file.len + 4 or !std.mem.startsWith(u8, selected.output, lead) or
        !std.mem.eql(u8, selected.output[lead.len..][0..selected.file.len], selected.file) or
        !std.mem.endsWith(u8, selected.output, ".jpg")) return false;
    const query = remainder[question + 1..];
    const begin = "utm_source="; const end = ".wiktionary.org&utm_campaign=parser";
    if (!std.mem.startsWith(u8, query, begin) or !std.mem.endsWith(u8, query, end) or query.len <= begin.len + end.len) return false;
    const edition = query[begin.len .. query.len - end.len];
    for (edition) |c| if (!(c >= 'a' and c <= 'z') and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}
/// Proposed content arm only. The existing Figure keeps its placement, clear,
/// margins, caption blocks and paint. The File action does not wrap controls.
/// controls=true, preload=none, autoplay=false are fixed semantics of this arm.
pub fn ContentFor(comptime Span: type) type {
    return struct { action: Span, control: Control };
}

test "video requested and observed clip bounds stay distinct" {
    const requested: Clip = .{ .start_ms = 1000, .end_ms = 4000 };
    const observed: Clip = .{ .start_ms = 1000, .end_ms = 1817 };
    try std.testing.expect(requested.valid() and observed.valid());
    try std.testing.expect(!std.meta.eql(requested, observed));
    try std.testing.expect(!(Clip{ .start_ms = 1000, .end_ms = 1000 }).valid());
}


test "video MIME URI and each retained source fragment form a closed structural domain" {
    const path = "https://upload.wikimedia.org/wikipedia/commons/transcoded/8/84/C_dalam_BISINDO.webm/C_dalam_BISINDO.webm.240p.vp9.webm";
    const source: Source = .{ .url = path ++ "#t=00:00:01,00:00:01.817", .mime = "video/webm; codecs=\"vp9, opus\"",
        .transcode_key = "240p.vp9.webm", .width_px = 426, .height_px = 240 };
    const control: Control = .{ .width_px = 250, .height_px = 141,
        .requested = .{ .start_ms = 1000, .end_ms = 4000 }, .observed = .{ .start_ms = 1000, .end_ms = 1817 },
        .poster_url = "https://thumb.wikimedia.org/wikipedia/commons/thumb/8/84/C_dalam_BISINDO.webm/250px-seek%3D1-C_dalam_BISINDO.webm.jpg?utm_source=id.wiktionary.org&utm_campaign=parser",
        .sources = &.{source} };
    try std.testing.expect(control.valid());
    for ([_][]const u8{ "video/webm-junk", "video/webm", "video/webm; codecs=\"vp9\"", "video/webm; codecs=\"vp9, opus\";extra=x" }) |mime| {
        var changed = source; changed.mime = mime; var candidate = control; candidate.sources = &.{changed};
        try std.testing.expect(!candidate.valid());
    }
    for ([_][]const u8{ "https://", "https://upload.wikimedia.org/", path,
        path ++ "?x=1#t=00:00:01,00:00:01.817", path ++ "#t=00:00:01,00:00:04",
        path ++ "#t=00:00:01,00:00:01.817#x", path ++ "#t=1,1.817" }) |url| {
        var changed = source; changed.url = url; var candidate = control; candidate.sources = &.{changed};
        try std.testing.expect(!candidate.valid());
    }
    var candidate = control; candidate.observed.end_ms = 4000; try std.testing.expect(!candidate.valid());
    candidate = control; candidate.sources = &.{source,source}; try std.testing.expect(!candidate.valid());
    candidate = control; candidate.poster_url = "https://"; try std.testing.expect(!candidate.valid());
    var changed = source; changed.transcode_key = "360p.vp9.webm"; candidate = control; candidate.sources = &.{changed};
    try std.testing.expect(!candidate.valid());
    try std.testing.expect(!fileComponent("C%2Fdalam.webm"));
    try std.testing.expect(!fileComponent("C%252Fdalam.webm"));
    try std.testing.expect(!fileComponent("C%00dalam.webm"));
}
