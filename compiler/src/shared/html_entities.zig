const std = @import("std");
const comptime_hash_map = @import("comptime_hash_map.zig");
const entity_data = @import("html_entities_data.zig");

pub const Entry = comptime_hash_map.Entry;
pub const ComptimeHashMap = comptime_hash_map.ComptimeHashMap;
pub const AutoContext = comptime_hash_map.AutoContext;
pub const StringContext = comptime_hash_map.StringContext;

pub const NamedEntityEntry = Entry([]const u8, []const u8);

pub const named_entity_entries = entity_data.namedEntityEntries(NamedEntityEntry);
pub const malformed_entity_entries = &[_]NamedEntityEntry{
    .{ .key = "emdash", .value = "—" },
    .{ .key = "endash", .value = "–" },
    .{ .key = "mdsash", .value = "—" },
    .{ .key = "dmash", .value = "—" },
    .{ .key = "squo", .value = "’" },
    .{ .key = "bnsp", .value = "\u{a0}" },
    .{ .key = "nsbp", .value = "\u{a0}" },
    .{ .key = "egravre", .value = "è" },
};

pub const all_entity_entries = named_entity_entries ++ malformed_entity_entries;
const radix = 26;
const first_letters = 'z' - 'A' + 1;
const Prefix = struct { first: u16, min_len: u8, max_len: u8 };
pub const max_spelling_len = blk: {
    @setEvalBranchQuota(10_000);
    var max: usize = 0;
    for (all_entity_entries) |entry| max = @max(max, entry.key.len);
    break :blk max;
};
const alias_bit: u16 = 1 << 15;

fn prefixOf(name: []const u8) ?usize {
    if (name.len < 2 or name.len > 255) return null;
    const a = name[0] -% 'A';
    const b = std.ascii.toLower(name[1]) -% 'a';
    if (a >= first_letters or b >= radix) return null;
    return @as(usize, a) * radix + b;
}

// Each two-letter prefix stores only its observed range of lengths.
// A bucket may contain different case spellings. Always compare the exact name.
const layout = blk: {
    @setEvalBranchQuota(200_000);
    var prefixes: [first_letters * radix]Prefix = @splat(.{ .first = 0, .min_len = 255, .max_len = 0 });
    var keys: usize = 0;
    var values: usize = 0;
    for (all_entity_entries) |entry| {
        const p = &prefixes[prefixOf(entry.key).?];
        const len: u8 = @intCast(entry.key.len);
        p.min_len = @min(p.min_len, len);
        p.max_len = @max(p.max_len, len);
        keys += len;
        values += entry.value.len;
    }
    if (values >= alias_bit) @compileError("entity values exceed the compact offset range");
    var buckets: usize = 0;
    for (&prefixes) |*p| {
        p.first = @intCast(buckets);
        if (p.max_len != 0) buckets += 1 + p.max_len - p.min_len;
    }
    break :blk .{ .prefixes = prefixes, .buckets = buckets, .keys = keys, .values = values };
};

fn bucketFor(name: []const u8) ?usize {
    const p = layout.prefixes[prefixOf(name) orelse return null];
    if (name.len < p.min_len or name.len > p.max_len) return null;
    return p.first + (name.len - p.min_len);
}

const EntityIndex = struct {
    starts: [layout.buckets + 1]u16,
    offsets: [all_entity_entries.len + 1]struct { key: u16, value: u16 },
    keys: [layout.keys]u8,
    values: [layout.values]u8,

    fn init() EntityIndex {
        @setEvalBranchQuota(1_000_000);
        var result: EntityIndex = undefined;
        result.starts = @splat(0);
        for (all_entity_entries) |entry| result.starts[bucketFor(entry.key).? + 1] += 1;
        for (1..result.starts.len) |i| result.starts[i] += result.starts[i - 1];
        var next = result.starts;
        var order: [all_entity_entries.len]u16 = undefined;
        for (all_entity_entries, 0..) |entry, i| {
            const bucket = bucketFor(entry.key).?;
            order[next[bucket]] = @intCast(i);
            next[bucket] += 1;
        }
        var key: u16 = 0;
        var value: u16 = 0;
        for (order, 0..) |source, i| {
            const entry = all_entity_entries[source];
            const flags: u16 = if (source >= named_entity_entries.len) alias_bit else 0;
            result.offsets[i] = .{ .key = key, .value = value | flags };
            @memcpy(result.keys[key..][0..entry.key.len], entry.key);
            @memcpy(result.values[value..][0..entry.value.len], entry.value);
            key += @intCast(entry.key.len);
            value += @intCast(entry.value.len);
        }
        result.offsets[order.len] = .{ .key = key, .value = value };
        return result;
    }
};
const index = EntityIndex.init();

inline fn sameName(entity: []const u8, candidate: []const u8) bool {
    return switch (entity.len) {
        inline 2...16 => |n| std.mem.eql(u8, entity[0..n], candidate[0..n]),
        else => std.mem.eql(u8, entity, candidate),
    };
}

fn lookup(entity: []const u8, comptime allow_dump_aliases: bool) ?[]const u8 {
    const bucket = bucketFor(entity) orelse return null;
    for (index.starts[bucket]..index.starts[bucket + 1]) |i| {
        const off = index.offsets[i];
        const name = index.keys[off.key..][0..entity.len];
        if (!sameName(entity, name)) continue;
        if (!allow_dump_aliases and off.value & alias_bit != 0) return null;
        return index.values[off.value & ~alias_bit .. index.offsets[i + 1].value & ~alias_bit];
    }
    return null;
}

pub fn lookupHtmlNamedEntity(entity: []const u8) ?[]const u8 {
    return lookup(entity, false);
}

pub fn lookupNamedEntity(entity: []const u8) ?[]const u8 {
    return lookup(entity, true);
}

pub const NamedEntityMap = struct {
    pub fn init() NamedEntityMap {
        return .{};
    }

    pub fn get(_: NamedEntityMap, name: []const u8) ?[]const u8 {
        return lookupNamedEntity(name);
    }

    pub fn contains(self: NamedEntityMap, name: []const u8) bool {
        return self.get(name) != null;
    }
};
pub const named_entities = NamedEntityMap.init();

test "compact entity lookup preserves every canonical spelling and dump-only alias" {
    for (named_entity_entries) |entry|
        try std.testing.expectEqualStrings(entry.value, lookupHtmlNamedEntity(entry.key).?);
    for (malformed_entity_entries) |entry| {
        try std.testing.expectEqualStrings(entry.value, lookupNamedEntity(entry.key).?);
        try std.testing.expect(lookupHtmlNamedEntity(entry.key) == null);
    }
    for ([_][]const u8{ "", "7", "lT", "lt;", "NoSuchEntity", "CounterClockwiseContourIntegralX" }) |name|
        try std.testing.expect(lookupNamedEntity(name) == null);
}

test "lookupNamedEntity covers html5 named references" {
    try std.testing.expectEqualStrings("\u{2267}\u{338}", lookupNamedEntity("NotGreaterFullEqual").?);
    try std.testing.expectEqualStrings("\u{2233}", lookupNamedEntity("CounterClockwiseContourIntegral").?);
    try std.testing.expectEqualStrings("\n", lookupNamedEntity("NewLine").?);
    try std.testing.expectEqualStrings("\t", lookupNamedEntity("Tab").?);
}

test "lookupNamedEntity preserves malformed dump aliases" {
    try std.testing.expectEqualStrings("—", lookupNamedEntity("emdash").?);
    try std.testing.expectEqualStrings("\u{a0}", lookupNamedEntity("nsbp").?);
}

test "canonical HTML entity lookup excludes dump typo aliases" {
    try std.testing.expectEqualStrings("©", lookupHtmlNamedEntity("copy").?);
    try std.testing.expectEqualStrings("\u{2267}\u{338}", lookupHtmlNamedEntity("NotGreaterFullEqual").?);
    try std.testing.expect(lookupHtmlNamedEntity("emdash") == null);
    try std.testing.expect(lookupHtmlNamedEntity("nsbp") == null);
}
