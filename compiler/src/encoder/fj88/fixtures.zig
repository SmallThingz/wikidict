pub const Case = struct { title: []const u8, action: []const u8, source: []const u8, hash: []const u8, first: bool };
pub const cases = [_]Case{
    .{ .title = "papilio", .action = "bebe", .source = @embedFile("fixtures/139685-0.wikitext"), .hash = "6612f25b4421faff700210fe7b2100d69143a1e3167ebd3b8612f99d928a8284", .first = true },
    .{ .title = "papilio", .action = "bebe", .source = @embedFile("fixtures/139685-1.wikitext"), .hash = "b1f3444f351063c7cc35baac5c70d8bd9e40259101805167c154a4889226a4ff", .first = false },
    .{ .title = "пиво", .action = "bia", .source = @embedFile("fixtures/168302-0.wikitext"), .hash = "095be276020bf60a56d67c80293d60413ce360b8aa37b57d6a8e5e52e7576a79", .first = true },
    .{ .title = "пиво", .action = "bia", .source = @embedFile("fixtures/168302-1.wikitext"), .hash = "e407aa4350aa0ec733f517bd7a78240509b0e39ae096ad7936bf7394dd1caf04", .first = false },
};
pub const ns = @embedFile("fixtures/namespace-registry.tsv");
pub const interwiki = @embedFile("fixtures/interwiki-map.tsv");
pub const behavior = @embedFile("fixtures/behavior-switches.tsv");
pub const ns_hash = "754e3527169b7eeb2cbb7a55df940938da00130ab8a8dc9c0584e009e03104a5";
pub const interwiki_hash = "26910a96a0cf3359a17e6c728464405365a02331de74bd6068ede53d89b30c6d";
pub const behavior_hash = "533c180fffd83c1fb4e9830f010d2e49544d996eccd02d4e020cca3d6d97a209";
