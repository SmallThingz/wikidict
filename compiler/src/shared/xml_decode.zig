const std = @import("std");
pub const html_entities = @import("html_entities.zig");

const max_decode_passes = 8;

pub fn decodeAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try decodeInto(&out, allocator, input);
    return out.toOwnedSlice(allocator);
}

pub fn decodeSinglePassAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try decodeSinglePassInto(&out, allocator, input);
    return out.toOwnedSlice(allocator);
}

pub fn decodeInto(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void {
    var first_amp = std.mem.findScalar(u8, input, '&') orelse {
        out.clearRetainingCapacity();
        return out.appendSlice(allocator, input);
    };
    var temp: std.ArrayList(u8) = .empty;
    defer temp.deinit(allocator);

    var current = input;
    var pass: usize = 0;
    while (true) : (pass += 1) {
        const target = if ((pass & 1) == 0) out else &temp;
        const changed = try decodePass(target, allocator, current, first_amp);
        const next_amp = if (changed and pass + 1 < max_decode_passes) std.mem.findScalar(u8, target.items, '&') else null;
        if (next_amp == null) {
            if (target != out) {
                out.items.len = 0;
                try out.appendSlice(allocator, target.items);
            }
            return;
        }
        current = target.items;
        first_amp = next_amp.?;
    }
}

pub fn decodeSinglePassInto(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8) !void {
    const first_amp = std.mem.findScalar(u8, input, '&') orelse {
        out.clearRetainingCapacity();
        return out.appendSlice(allocator, input);
    };
    _ = try decodePass(out, allocator, input, first_amp);
}

fn decodePass(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8, first_amp: usize) !bool {
    out.items.len = 0;
    var literal_start: usize = 0;
    var cursor = first_amp;
    while (cursor < input.len) {
        const amp = if (input[cursor] == '&') cursor else std.mem.findScalarPos(u8, input, cursor + 1, '&') orelse break;
        cursor = amp + 1;
        const rest = input[cursor..];
        var numeric_buffer: [4]u8 = undefined;
        var consumed: usize = undefined;
        const value: []const u8 = value: {
            // Match the common XML spellings including their terminators.
            const common: ?[]const u8 = if (rest.len == 0) null else switch (rest[0]) {
                'q' => if (std.mem.startsWith(u8, rest, "quot;")) "\"" else null,
                'a' => if (std.mem.startsWith(u8, rest, "amp;")) "&" else if (std.mem.startsWith(u8, rest, "apos;")) "'" else null,
                'l' => if (std.mem.startsWith(u8, rest, "lt;")) "<" else null,
                'g' => if (std.mem.startsWith(u8, rest, "gt;")) ">" else null,
                else => null,
            };
            if (common) |text| {
                consumed = switch (text[0]) {
                    '<', '>' => 3,
                    '&' => 4,
                    else => 5,
                };
                break :value text;
            }
            // Numeric references may contain arbitrarily many leading zeroes.
            if (std.mem.startsWith(u8, rest, "#") or std.mem.startsWith(u8, rest, "amp#")) {
                var semi: usize = 0;
                while (semi < rest.len and (std.ascii.isAlphanumeric(rest[semi]) or rest[semi] == '#')) : (semi += 1) {}
                if (semi == rest.len or rest[semi] != ';') continue;
                consumed = semi + 1;
                const digits = if (rest[0] == '#') rest[1..semi] else rest[4..semi];
                const hex = digits.len > 0 and (digits[0] == 'x' or digits[0] == 'X');
                const cp = if (hex) std.fmt.parseInt(u21, digits[1..], 16) catch continue else std.fmt.parseInt(u21, digits, 10) catch continue;
                const n = std.unicode.utf8Encode(cp, &numeric_buffer) catch continue;
                break :value numeric_buffer[0..n];
            }
            if (rest.len < 3 or !std.ascii.isAlphabetic(rest[0]) or !std.ascii.isAlphabetic(rest[1])) continue;
            const limit = @min(rest.len, html_entities.max_spelling_len + 1);
            const semi = entityEnd(rest[0..limit]) orelse continue;
            consumed = semi + 1;
            break :value html_entities.lookupNamedEntity(rest[0..semi]) orelse {
                // An unrecognized spelling is literal. Resume at an embedded
                // ampersand if it begins a separate reference.
                cursor += std.mem.findScalar(u8, rest[0..semi], '&') orelse consumed;
                continue;
            };
        };
        if (amp != literal_start) try out.appendSlice(allocator, input[literal_start..amp]);
        try out.appendSlice(allocator, value);
        cursor += consumed;
        literal_start = cursor;
    }
    try out.appendSlice(allocator, input[literal_start..]);
    return literal_start != 0;
}

// Most names end in the first eight bytes. Use a fixed-width comparison
// even on short windows where the general slice search selects a scalar loop.
inline fn entityEnd(window: []const u8) ?usize {
    if (window.len < 8) return std.mem.findScalar(u8, window, ';');
    const block: @Vector(8, u8) = window[0..8].*;
    const delimiters = block == @as(@Vector(8, u8), @splat(';'));
    if (std.simd.firstTrue(delimiters)) |i| return i;
    return std.mem.findScalarPos(u8, window, 8, ';');
}

test "decode xml entities" {
    const got = try decodeAlloc(std.testing.allocator, "a &amp; b &lt;c&gt; &#x1F4A1;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("a & b <c> 💡", got);
}

test "decode xml entities recursively decodes double-escaped named and numeric references" {
    const got = try decodeAlloc(std.testing.allocator, "&amp;copy; &amp;#169; &amp;#xA9; &amp;amp;copy;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("© © © ©", got);
}

test "decode xml entities handles known malformed aliases from the dump" {
    const got = try decodeAlloc(std.testing.allocator, "&emdash; &endash; &squo; &amp#91; &nsbp;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("— – ’ [  ", got);
}

test "decode xml entities covers html5 named references from the shared table" {
    const got = try decodeAlloc(std.testing.allocator, "&NotGreaterFullEqual; &CounterClockwiseContourIntegral; &Tab;&NewLine;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("\u{2267}\u{338} \u{2233} \t\n", got);
}

test "decode xml entities does not let literal ampersands swallow later valid entities" {
    const got = try decodeAlloc(
        std.testing.allocator,
        "|publisher=John Wiley &amp; Sons, Inc.\n|year=&amp;copy;1999\n|section=&amp;sect;1.2",
    );
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        "|publisher=John Wiley & Sons, Inc.\n|year=©1999\n|section=§1.2",
        got,
    );
}

test "decode xml entities single pass preserves literal encoded entity text" {
    const got = try decodeSinglePassAlloc(std.testing.allocator, "&amp;quot; &amp;amp; &amp;#169;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("&quot; &amp; &#169;", got);
}

test "decode copies literal runs across scan boundaries and preserves malformed references" {
    const prefix = "é" ++ @as([127]u8, @splat('z'));
    const input = prefix ++ "&unknown;&amp;&bad# &lt;" ++ prefix ++ "&";
    const got = try decodeSinglePassAlloc(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(prefix ++ "&unknown;&&bad# <" ++ prefix ++ "&", got);
}

test "numeric XML references can exceed the longest named entity without accepting separators" {
    const zeroes = @as([64]u8, @splat('0'));
    const input = "&#" ++ zeroes ++ "65;&amp#x41;&#6_5;&#x+41;&&bogus&amp;";
    const got = try decodeSinglePassAlloc(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("AA&#6_5;&#x+41;&&bogus&", got);
}

test "unescaped and empty input replace a reused destination in both decode modes" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    inline for (.{ decodeSinglePassInto, decodeInto }) |decode| {
        try decode(&out, a, "x&amp;y");
        try std.testing.expectEqualStrings("x&y", out.items);
        try decode(&out, a, "Frysk");
        try std.testing.expectEqualStrings("Frysk", out.items);
        try decode(&out, a, "");
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
    }
}
