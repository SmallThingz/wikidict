const std = @import("std");

pub const Language = enum {
    en, cy, ku, eu, fr, id, ms, vi, la, eo, de, es, pt, ta, gd, pl, ca, gl, it, nl, kw, zza, af, br, cs, ga, sk, mul, gv, da, bg,

    pub fn label(self: Language) []const u8 {
        return switch (self) { .en => "Baarle", .cy => "Bretnish", .ku => "Kurdish", .eu => "Bascish", .fr => "Frangish", .id => "Indoneeshish", .ms => "Malayish", .vi => "Vietnamish", .la => "Ladjyn", .eo => "Esperanto", .de => "Germaanish", .es => "Spaainish", .pt => "Portiugish", .ta => "Tamilish",
            .gd => "Gaelg Albinagh", .pl => "Polynnish", .ca => "Cataloanish", .gl => "Galeeshish", .it => "Iddaalish", .nl => "Ollanish", .kw => "Cornish", .zza => "Zazaki", .af => "Affrickaanish", .br => "Britaanish", .cs => "Sheckish", .ga => "Yernish", .sk => "Slovackish", .mul => "Eddyrashoonagh", .gv => "Gaelg", .da => "Danvargish", .bg => "Bulgeyrish" };
    }
    pub fn name(self: Language) []const u8 {
        return switch (self) { .en => "English", .cy => "Welsh", .ku => "Kurdish", .eu => "Basque", .fr => "French", .id => "Indonesian", .ms => "Malay", .vi => "Vietnamese", .la => "Latin", .eo => "Esperanto", .de => "German", .es => "Spanish", .pt => "Portuguese", .ta => "Tamil",
            .gd => "Scottish Gaelic", .pl => "Polish", .ca => "Catalan", .gl => "Galician", .it => "Italian", .nl => "Dutch", .kw => "Cornish", .zza => "Zaza", .af => "Afrikaans", .br => "Breton", .cs => "Czech", .ga => "Irish", .sk => "Slovak", .mul => "Multiple languages", .gv => "Gaelg", .da => "Danish", .bg => "Bulgarian" };
    }
};

pub const Part = enum {
    noun, verb, preposition, adjective, symbol, proper_noun, pronoun,

    pub fn label(self: Part) []const u8 {
        return switch (self) { .noun => "Ennymockle", .verb => "Breear", .preposition => "Roie-Ockle", .adjective => "Marennym", .symbol => "Cowrey", .proper_noun => "Ennym Cair", .pronoun => "Far-Ennym" };
    }
    pub fn name(self: Part) []const u8 {
        return switch (self) { .noun => "Noun", .verb => "Verb", .preposition => "Preposition", .adjective => "Adjective", .symbol => "Symbol", .proper_noun => "Proper noun", .pronoun => "Pronoun" };
    }
};

pub const Located = struct {
    language: Language,
    parent: usize, // H2 opening in the expanded page
    start: usize, // heading opening in the expanded page
    end: usize, // exclusive end of the heading line
    part: ?Part,
    etymology_start: ?usize = null,
    requires_whole_owner: bool = false,
    copy_through_body: bool = false,
    direct_definitions: ?usize = null,
    required_copy_end: ?usize = null, // End of an independently proved sense within a multi-owner page.
};

pub const Owned = struct {
    language: Language,
    part: Part,
    source: []const u8,
    parent_title: usize,
    child_title: usize,
    etymology_title: ?usize = null,
    direct_definitions: ?usize = null,
};

fn ordinary(source: anytype) bool {
    return !source.unknown and !source.lost_missing_range and source.ranges.len == 0 and
        source.literal_curly_ranges.len == 0 and source.generated_links.len == 0 and source.generated_source == null;
}

const Heading = struct { call: []const u8, title: []const u8, level: u3, part: ?Part = null };
const headings = [_]Heading{
    .{ .call = "{{-noun-}}", .title = "Ennymockle", .level = 3, .part = .noun },
    .{ .call = "{{-verb-}}", .title = "Breear", .level = 3, .part = .verb },
    .{ .call = "{{-phon-}}", .title = "Coraaghey", .level = 3 },
    .{ .call = "{{-syn-}}", .title = "Co-Cheayllagh", .level = 4 },
};

fn headingAt(line: []const u8, level: u3, title: []const u8) bool {
    const marks = "===="[0..level];
    return line.len == marks.len * 2 + title.len and std.mem.startsWith(u8, line, marks) and
        std.mem.endsWith(u8, line, marks) and std.mem.eql(u8, line[level..][0..title.len], title);
}

fn declared(line: []const u8) ?Language {
    if (line.len != 8 or !std.mem.startsWith(u8, line, "{{=") or !std.mem.endsWith(u8, line, "=}}")) return null;
    const lang = std.meta.stringToEnum(Language, line[3..5]) orelse return null;
    return switch (lang) {
        .ta, .gd, .pl, .ca, .gl, .it, .nl, .kw, .zza, .af, .br, .cs, .ga, .sk, .mul, .gv, .da, .bg => null, // Dedicated observers require the complete article.
        else => lang,
    };
}

fn observedPage(returned: anytype, prepared: anytype, observed: anytype) bool {
    const text = prepared.bytes;
    const observed_text = observed.page_html_source orelse return false;
    return ordinary(returned) and ordinary(prepared) and std.mem.eql(u8, returned.bytes, text) and
        observed.page_wiki_scope_complete and observed_text.ptr == text.ptr and observed_text.len == text.len;
}

// This edition uses comma-separated unpiped alternatives within a numbered
// sense. A trailing italic parenthesis qualifies the last alternative.
fn vietnameseLinkedDefinitions(gloss: []const u8) bool {
    var lines = std.mem.splitScalar(u8, gloss, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "# ")) return false;
        var alternatives = line[2..];
        if (std.mem.indexOf(u8, alternatives, " ''(")) |at| {
            if (!std.mem.endsWith(u8, alternatives, ")''") or alternatives.len <= at + 7) return false;
            const qualifier = alternatives[at + 4 .. alternatives.len - 3];
            if (std.mem.trim(u8, qualifier, " ").len != qualifier.len or
                std.mem.indexOfAny(u8, qualifier, "[]{}<>|:#'()\r\n\t") != null) return false;
            alternatives = alternatives[0..at];
        }
        var links = std.mem.splitSequence(u8, alternatives, ", ");
        while (links.next()) |link| {
            if (manxLinkField(link, "[[", "]]") == null) return false;
        }
    }
    return true;
}

// Both language routes require their own indexed providers and the complete copied gloss.
pub fn observeLinkedNoun(comptime lang: Language, a: std.mem.Allocator, title: []const u8, raw: []const u8, returned: anytype,
    prepared: anytype, observed: anytype) ![]const Located
{
    const calls = comptime "{{=" ++ @tagName(lang) ++ "=}}\n{{-noun-}}\n{{pn}}\n";
    if (!std.mem.startsWith(u8, raw, calls)) return &.{};
    return observeLinkedNounGloss(lang, a, title, raw[calls.len..], returned, prepared, observed);
}

fn observeLinkedNounGloss(comptime lang: Language, a: std.mem.Allocator, title: []const u8, gloss: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    const single_link = gloss.len > "# [[]]".len and std.mem.startsWith(u8, gloss, "# [[") and
        std.mem.endsWith(u8, gloss, "]]") and std.mem.indexOfAny(u8, gloss[4 .. gloss.len - 2], "[]|#\r\n<>{}") == null;
    if (!single_link and (lang != .vi or !vietnameseLinkedDefinitions(gloss))) return &.{};

    const category = comptime switch (lang) {
        .en => "__NOEDITSECTION__[[Category:Baarle]]\n",
        .eu => "__NOEDITSECTION__[[Category:Bascish]]\n",
        .vi => "__NOEDITSECTION__[[Ronney:Vietnamish]]\n",
        else => @compileError("Missing indexed single-link noun banner"),
    };
    const root_heading = comptime "==" ++ lang.label() ++ "==";
    const parent = root_heading ++ "\n__NOEDITSECTION__\n";
    const child = "===Ennymockle===";
    const opening = category ++ parent ++ child ++ "\n'''";
    const text = prepared.bytes;
    if (!observedPage(returned, prepared, observed) or !std.mem.startsWith(u8, text, opening)) return &.{};
    const rest = text[opening.len..];
    if (!std.mem.startsWith(u8, rest, title)) return &.{};
    const tail = rest[title.len..];
    if (!std.mem.startsWith(u8, tail, "'''\n") or !std.mem.eql(u8, tail[4..], gloss)) return &.{};
    const root_at = category.len;
    const noun_at = root_at + parent.len;
    if (!std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{root_at, noun_at})) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = lang, .parent = root_at, .start = root_at, .end = root_at + root_heading.len, .part = null },
        .{ .language = lang, .parent = root_at, .start = noun_at, .end = noun_at + child.len, .part = .noun, .copy_through_body = lang == .en },
    });
}

fn consume(text: *[]const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, text.*, prefix)) return false;
    text.* = text.*[prefix.len..];
    return true;
}

// Recognize only a complete ordinary reply for the indexed Esperanto adjective,
// its marked plural, single linked sense and child antonym list.
pub const GermanNounGender = enum {
    m,
    f,
    n,

    fir,

    fn renderedMarker(self: GermanNounGender) []const u8 {
        return switch (self) {
            .m => "''fir.''",
            .f => "''bwo.''",
            .n => "''n''",
            .fir => "<span title=\"firrynagh\">''fir.''</span>",
        };
    }
};

const german_plural_noun_calls = "{{=de=}}\n{{-noun-}}\n{{pn}} ";

pub fn germanPluralGender(raw: []const u8) ?GermanNounGender {
    var rest = raw;
    if (!consume(&rest, german_plural_noun_calls)) return null;
    inline for (.{ GermanNounGender.m, GermanNounGender.f, GermanNounGender.n, GermanNounGender.fir }) |gender| {
        if (std.mem.startsWith(u8, rest, "{{" ++ @tagName(gender) ++ "}} ")) return gender;
    }
    return null;
}

// A plural can repeat the article title without a link. The dated forms also
// have a two-choice spelling with a literal italic "ny" between bold forms.
fn germanPluralSpelling(title: []const u8, gender: GermanNounGender, genitive: ?[]const u8, forms: []const u8) ?[]const u8 {
    const prefix = "{{p}}: '''";
    const suffix = "''')";
    if (!std.mem.startsWith(u8, forms, prefix) or !std.mem.endsWith(u8, forms, suffix) or
        forms.len <= prefix.len + suffix.len) return null;
    const value = forms[prefix.len .. forms.len - suffix.len];
    if (manxLinkField(value, "[[", "]]") != null) return value;
    const gen = genitive orelse return null;
    var alternatives = std.mem.splitSequence(u8, value, "''' ''ny'' '''");
    const first = alternatives.first();
    const second = alternatives.next();
    if (alternatives.next() != null) return null;
    if (gender == .f) {
        const first_target = manxLinkField(first, "[[", "]]") orelse return null;
        const second_target = manxLinkField(second orelse return null, "[[", "]]") orelse return null;
        if (std.mem.eql(u8, first_target, second_target)) return null;
    } else {
        // In the unlinked-title case the original has one linked genitive.
        _ = manxLinkField(gen, "[[", "]]") orelse return null;
        if (manxLinkField(first, "", "") == null or !std.mem.eql(u8, first, title)) return null;
        if (second) |alternative| {
            const target = manxLinkField(alternative, "[[", "]]") orelse return null;
            if (gender != .n or std.mem.eql(u8, target, title)) return null;
        }
    }
    return value;
}

pub fn observeGermanPluralNoun(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed)) return &.{};
    const gender = germanPluralGender(raw) orelse return &.{};
    const tail = raw[german_plural_noun_calls.len + 4 + @tagName(gender).len ..];
    const line_end = std.mem.indexOfScalar(u8, tail, '\n') orelse return &.{};
    var forms = tail[0..line_end];
    if (!consume(&forms, " (")) return &.{};
    const genitive_prefix = "''gienneydagh'': '''";
    const genitive_end = "''', ";
    const genitive: ?[]const u8 = if (consume(&forms, genitive_prefix)) field: {
        const comma = std.mem.indexOf(u8, forms, genitive_end) orelse return &.{};
        const value = forms[0..comma];
        if (gender == .f) {
            if (manxLinkField(title, "", "") == null or !std.mem.eql(u8, title, value)) return &.{};
        } else {
            var variants = std.mem.splitSequence(u8, value, "''' ''ny'' '''");
            const first = manxLinkField(variants.first(), "[[", "]]") orelse return &.{};
            if (variants.next()) |next| {
                const second = manxLinkField(next, "[[", "]]") orelse return &.{};
                if (std.mem.eql(u8, first, second) or variants.next() != null) return &.{};
            }
        }
        forms = forms[comma + genitive_end.len ..];
        break :field value;
    } else null;
    const plural = germanPluralSpelling(title, gender, genitive, forms) orelse return &.{};
    const sense = tail[line_end + 1 ..];
    var gloss = sense;
    if (!consume(&gloss, "# ")) return &.{};
    if (genitive != null and gender == .f and manxLinkField(gloss, "[[", "]]") == null) return &.{};
    var alternatives = std.mem.splitSequence(u8, gloss, ", ");
    var gloss_count: usize = 0;
    while (alternatives.next()) |link| {
        gloss_count += 1;
        if (genitive != null and gender != .f and gloss_count > 2) return &.{};
        if (manxLinkField(link, "[[", "]]") == null) return &.{};
    }

    const page = prepared.bytes;
    var out = page;
    const root = "==Germaanish==";
    const part = "===Ennymockle===";
    if (!consume(&out, "__NOEDITSECTION__[[Ronney:Germaanish]]\n")) return &.{};
    const root_at = page.len - out.len;
    if (!consume(&out, root ++ "\n__NOEDITSECTION__\n")) return &.{};
    const noun_at = page.len - out.len;
    if (!consume(&out, part ++ "\n'''") or !consume(&out, title) or !consume(&out, "''' ") or
        !consume(&out, gender.renderedMarker()) or !consume(&out, " (")) return &.{};
    if (genitive) |value| {
        if (!consume(&out, genitive_prefix) or !consume(&out, value) or !consume(&out, genitive_end)) return &.{};
    }
    if (!consume(&out, "''ylrey'': '''") or
        !consume(&out, plural) or !consume(&out, "''')\n") or !std.mem.eql(u8, out, sense) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ root_at, noun_at })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .de, .parent = root_at, .start = root_at, .end = root_at + root.len, .part = null },
        .{ .language = .de, .parent = root_at, .start = noun_at, .end = noun_at + part.len, .part = .noun },
    });
}

// Only the lexical declaration supplies a language and a part. The leading
// see-also is copied verbatim and must survive in the same complete owner.
const GermanNounPreface = struct {
    prefix: []const u8,
    declaration: []const u8,
    gender: GermanNounGender,
    before_plural: []const u8,
    after_plural: ?[]const u8 = null,
    sense: []const u8,
};

pub fn prefacedGermanNoun(title: []const u8, raw: []const u8) ?GermanNounPreface {
    if (title.len == 0 or !std.ascii.isUpper(title[0]) or !std.mem.startsWith(u8, raw, ":''Jeeagh ")) return null;
    const newline = std.mem.indexOfScalar(u8, raw, '\n') orelse return null;
    const lead = raw[0..newline];
    const target = manxLinkField(lead, ":''Jeeagh er neesht:'' '''[[", "]]'''") orelse
        manxLinkField(lead, ":''Jeeagh neesht er:'' '''[[", "]]'''") orelse return null;
    if (target.len != title.len or target[0] != std.ascii.toLower(title[0]) or
        !std.mem.eql(u8, target[1..], title[1..])) return null;

    const declaration = raw[newline + 1 ..];
    var rest = declaration;
    if (!consume(&rest, german_plural_noun_calls)) return null;
    const gender: GermanNounGender = if (consume(&rest, "{{n}}")) .n else if (consume(&rest, "{{m}}")) .m else return null;
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    const forms = rest[0..end];
    const sense = rest[end + 1 ..];
    _ = manxLinkField(sense, "# [[", "]]") orelse return null;
    var noun: GermanNounPreface = .{
        .prefix = raw[0 .. newline + 1], .declaration = declaration, .gender = gender,
        .before_plural = forms, .sense = sense,
    };
    const genitive = " (''gienneydagh'': '''[[";
    if (gender == .m) {
        _ = manxLinkField(forms, genitive, "]]''')") orelse return null;
    } else if (forms.len != 0) {
        var alternatives = std.mem.splitSequence(u8, forms, "''' ''ny'' '''");
        const first = manxLinkField(alternatives.first(), genitive, "]]") orelse return null;
        const variant = alternatives.next() orelse return null;
        if (alternatives.next() != null) return null;
        var parts = std.mem.splitSequence(u8, variant, "{{p}}");
        const second = manxLinkField(parts.first(), "[[", "]]''', ") orelse return null;
        const after = parts.next() orelse return null;
        if (parts.next() != null or std.mem.eql(u8, first, second)) return null;
        _ = manxLinkField(after, ": '''[[", "]]''')") orelse return null;
        noun.before_plural = forms[0 .. forms.len - after.len - "{{p}}".len];
        noun.after_plural = after;
    }
    return noun;
}

pub fn observePrefacedGermanNoun(a: std.mem.Allocator, title: []const u8, noun: GermanNounPreface,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed)) return &.{};
    const page = prepared.bytes;
    var out = page;
    if (!consume(&out, noun.prefix) or !consume(&out, "__NOEDITSECTION__[[Ronney:Germaanish]]\n")) return &.{};
    const root = "==Germaanish==";
    const part = "===Ennymockle===";
    const root_at = page.len - out.len;
    if (!consume(&out, root ++ "\n__NOEDITSECTION__\n")) return &.{};
    const part_at = page.len - out.len;
    if (!consume(&out, part ++ "\n'''") or !consume(&out, title) or !consume(&out, "''' ") or
        !consume(&out, noun.gender.renderedMarker()) or !consume(&out, noun.before_plural)) return &.{};
    if (noun.after_plural) |after| {
        if (!consume(&out, "''ylrey''") or !consume(&out, after)) return &.{};
    }
    if (!consume(&out, "\n") or !std.mem.eql(u8, out, noun.sense) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ root_at, part_at })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .de, .parent = root_at, .start = root_at, .end = root_at + root.len, .part = null },
        .{ .language = .de, .parent = root_at, .start = part_at, .end = part_at + part.len, .part = .noun, .requires_whole_owner = true },
    });
}

pub const german_verb_calls = "{{=de=}}\n{{-verb-}}\n{{pn}}";

// Accept a single authored see-also line only for the case-distinct title link.
// Return the original slice so the observer can compare the entire preamble.
pub fn germanVerbDeclaration(title: []const u8, raw: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, raw, german_verb_calls)) return raw;
    const lead = ":''Jeeagh er neesht'': '''[[";
    if (title.len == 0 or !std.ascii.isLower(title[0]) or !std.mem.startsWith(u8, raw, lead)) return null;
    const newline = std.mem.indexOfScalar(u8, raw, '\n') orelse return null;
    const target = manxLinkField(raw[0..newline], lead, "]]'''") orelse return null;
    if (target.len != title.len or target[0] != std.ascii.toUpper(title[0]) or
        !std.mem.eql(u8, target[1..], title[1..])) return null;
    const declaration = raw[newline + 1 ..];
    return if (std.mem.startsWith(u8, declaration, german_verb_calls)) declaration else null;
}

pub fn observeGermanVerb(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed)) return &.{};
    const declaration = germanVerbDeclaration(title, raw) orelse return &.{};
    const prefix = raw[0 .. raw.len - declaration.len];
    const tail = declaration[german_verb_calls.len..];
    var lines = std.mem.splitScalar(u8, tail, '\n');
    const headword_tail = lines.next() orelse return &.{};
    if (prefix.len != 0 and headword_tail.len == 0) return &.{};
    if (headword_tail.len != 0) {
        var forms = std.mem.splitSequence(u8, headword_tail, ", ");
        if (manxLinkField(forms.next() orelse return &.{}, " (''emshir cheaut'': '''[[", "]]'''") == null or
            manxLinkField(forms.next() orelse return &.{}, "''adjeeaght vreearagh'': '''[[", "]]''')") == null or
            forms.next() != null) return &.{};
    }
    const first = manxLinkField(lines.next() orelse return &.{}, "# [[", "]]") orelse return &.{};
    if (prefix.len != 0) {
        const second = manxLinkField(lines.next() orelse return &.{}, "# [[", "]]") orelse return &.{};
        if (std.mem.eql(u8, first, second)) return &.{};
    }
    if (lines.next() != null) return &.{};

    const page = prepared.bytes;
    var out = page;
    const root = "==Germaanish==";
    const part = "===Breear===";
    if (!consume(&out, prefix) or !consume(&out, "__NOEDITSECTION__[[Ronney:Germaanish]]\n")) return &.{};
    const root_at = page.len - out.len;
    if (!consume(&out, root ++ "\n__NOEDITSECTION__\n")) return &.{};
    const part_at = page.len - out.len;
    if (!consume(&out, part ++ "\n'''") or !consume(&out, title) or !consume(&out, "'''") or
        !std.mem.eql(u8, out, tail) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{root_at, part_at})) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .de, .parent = root_at, .start = root_at, .end = root_at + root.len, .part = null },
        .{ .language = .de, .parent = root_at, .start = part_at, .end = part_at + part.len, .part = .verb,
            .requires_whole_owner = prefix.len != 0 },
    });
}

pub const esperanto_verb_calls = "{{=eo=}}\n{{-verb-}}\n{{pn}}";

pub fn observeEsperantoVerb(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or manxLinkField(title, "", "") == null) return &.{};
    var tail = raw;
    if (!consume(&tail, esperanto_verb_calls)) return &.{};
    const authored = tail;
    // The three labels and even the period before the future tense are literal article text.
    for ([_][]const u8{ " (''emshir laaragh'': '''", ", ''emshir cheaut'': '''", ". ''emshir ry heet'': '''" }) |label| {
        if (!consume(&tail, label)) return &.{};
        const end = std.mem.indexOf(u8, tail, "]]'''") orelse return &.{};
        _ = manxLinkField(tail[0 .. end + 2], "[[", "]]") orelse return &.{};
        tail = tail[end + 5 ..];
    }
    if (!consume(&tail, ")\n")) return &.{};
    _ = manxLinkField(tail, "# [[", "]]") orelse return &.{};

    const banner = "__NOEDITSECTION__[[Category:Esperanto]]\n";
    const parent = "==Esperanto==";
    const between = "\n__NOEDITSECTION__\n";
    const child = "===Breear===";
    const parent_at = banner.len;
    const child_at = parent_at + parent.len + between.len;
    var page = prepared.bytes;
    if (!consume(&page, banner ++ parent ++ between ++ child ++ "\n'''") or
        !consume(&page, title) or !consume(&page, "'''") or !std.mem.eql(u8, page, authored) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{parent_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ parent_at, child_at })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .eo, .parent = parent_at, .start = parent_at, .end = parent_at + parent.len, .part = null },
        .{ .language = .eo, .parent = parent_at, .start = child_at, .end = child_at + child.len, .part = .verb, .copy_through_body = true },
    });
}

pub const cornish_adjective_calls = "{{=kw=}}\n{{-adj-}}\n{{pn}}\n";

fn cornishAdjectiveField(value: []const u8) bool {
    if (manxLinkField(value, "", "") == null) return false;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

fn cornishAdjectiveLink(r: *VerbRegion) bool {
    if (!std.mem.startsWith(u8, r.raw, "[[")) return false;
    const end = std.mem.indexOf(u8, r.raw, "]]") orelse return false;
    if (!cornishAdjectiveField(r.raw[2..end])) return false;
    const link = r.raw[0 .. end + 2];
    return r.both(link, link);
}

// This complete-page proof uses the regional cursor without its permission to
// skip earlier owners. The caller authenticates the four physical providers.
pub fn observeCornishAdjective(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, scope: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, scope) or !cornishAdjectiveField(title) or
        !std.mem.startsWith(u8, raw, cornish_adjective_calls) or scope.page_wiki_openings.len != 1 or
        scope.page_wiki_all_openings.len != 2) return &.{};
    const root = scope.page_wiki_openings[0];
    const banner = "__NOEDITSECTION__[[Ronney:Cornish]]\n";
    const page = prepared.bytes;
    if (root != banner.len or root > page.len or scope.page_wiki_all_openings[0] != root or
        !std.mem.startsWith(u8, page, banner)) return &.{};
    var all = scope.page_wiki_all_openings;
    var r = openNounRegion(VerbRole.kw.bit() | VerbRole.pn.bit(), title, raw, returned, prepared, scope,
        .{ .heading = "kw", .source = raw }, .{ .heading = "Cornish", .source = page[root..] }, root, &all) orelse return &.{};
    const child = "===Marennym===";
    if (!r.authenticatedHeading("{{-adj-}}\n", child ++ "\n")) return &.{};
    const child_at = r.at() - child.len - 1;
    if (!r.pn() or !r.both("\n# ", "\n# ") or
        !cornishAdjectiveLink(&r) or !r.both(", ", ", ") or
        !cornishAdjectiveLink(&r) or !r.both("; ", "; ") or
        !cornishAdjectiveLink(&r) or r.raw.len != 0 or r.output.len != 0 or all.len != 0) return &.{};
    return try a.dupe(Located, &.{.{ .language = .kw, .parent = root, .start = child_at,
        .end = child_at + child.len, .part = .adjective, .required_copy_end = r.at() }});
}

pub const esperanto_adjective_calls = "{{=eo=}}\n{{-adj-}}\n";

fn manxLinkField(line: []const u8, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, suffix) or
        line.len <= prefix.len + suffix.len) return null;
    const field = line[prefix.len .. line.len - suffix.len];
    if (std.mem.indexOfAny(u8, field, "[]{}<>|:#'\r\n") != null or
        field[0] == ' ' or field[field.len - 1] == ' ') return null;
    return field;
}

pub const vietnamese_etymology_calls = "{{=vi=}}\n{{-etym-}}\n";

// One italic, unpiped word link followed by its quoted Manx gloss.
fn vietnameseEtymon(clause: []const u8) ?[]const u8 {
    const separator = "]]'' (\"";
    const at = std.mem.indexOf(u8, clause, separator) orelse return null;
    if (!std.mem.endsWith(u8, clause, "\")") or clause.len <= at + separator.len + 2) return null;
    const gloss = clause[at + separator.len .. clause.len - 2];
    if (std.mem.indexOfAny(u8, gloss, "[]{}<>|#'\"\r\n()") != null) return null;
    return manxLinkField(clause[0 .. at + 2], "''[[", "]]");
}

pub fn observeVietnameseEtymology(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or !std.mem.startsWith(u8, raw, vietnamese_etymology_calls)) return &.{};
    var lines = std.mem.splitScalar(u8, raw[vietnamese_etymology_calls.len..], '\n');
    const note = lines.next() orelse return &.{};
    if (!std.mem.startsWith(u8, note, "* ")) return &.{};
    var terms = std.mem.splitSequence(u8, note[2..], " as ");
    var words = std.mem.splitScalar(u8, title, ' ');
    for (0..2) |_| {
        const term = vietnameseEtymon(terms.next() orelse return &.{}) orelse return &.{};
        if (!std.mem.eql(u8, term, words.next() orelse return &.{})) return &.{};
    }
    if (terms.next() != null or words.next() != null or
        !std.mem.eql(u8, lines.next() orelse return &.{}, "{{-noun-}}") or
        !std.mem.eql(u8, lines.next() orelse return &.{}, "{{pn}}")) return &.{};
    const sense = lines.next() orelse return &.{};
    if (manxLinkField(sense, "# [[", "]]") == null or lines.next() != null) return &.{};

    const page = prepared.bytes;
    var out = page;
    const language = "==Vietnamish==";
    const origin = "===Bun-Ocklaght===";
    const noun = "===Ennymockle===";
    const control = "\n__NOEDITSECTION__\n";
    if (!consume(&out, "__NOEDITSECTION__[[Ronney:Vietnamish]]\n")) return &.{};
    const root_at = page.len - out.len;
    if (!consume(&out, language ++ control)) return &.{};
    const origin_at = page.len - out.len;
    if (!consume(&out, origin ++ "\n") or !consume(&out, note) or !consume(&out, control)) return &.{};
    const noun_at = page.len - out.len;
    if (!consume(&out, noun ++ "\n'''") or !consume(&out, title) or !consume(&out, "'''\n") or
        !std.mem.eql(u8, out, sense) or !std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ root_at, origin_at, noun_at })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .vi, .parent = root_at, .start = root_at, .end = root_at + language.len, .part = null },
        .{ .language = .vi, .parent = root_at, .start = noun_at, .end = noun_at + noun.len, .part = .noun, .etymology_start = origin_at },
    });
}

pub const welsh_adjective_calls = "{{=cy=}}\n{{-adj-}}\n{{pn}}\n";

// A primary two-link gloss followed by one synonym and one antonym. All three
// lines are numbered in the source, but only the first belongs to the H3.
pub fn welshAdjectivePart(title: []const u8, raw: []const u8, returned: anytype,
    prepared: anytype, observed: anytype) ?Located
{
    if (!observedPage(returned, prepared, observed) or manxLinkField(title, "", "") == null or
        !std.mem.startsWith(u8, raw, welsh_adjective_calls)) return null;
    var lines = std.mem.splitScalar(u8, raw[welsh_adjective_calls.len..], '\n');
    const gloss = lines.next() orelse return null;
    const split = std.mem.indexOf(u8, gloss, "]] [[") orelse return null;
    _ = manxLinkField(gloss[0..split+2], "# [[", "]]") orelse return null;
    const piped = gloss[split+3..];
    const bar = std.mem.indexOfScalar(u8, piped, '|') orelse return null;
    _ = manxLinkField(piped[0..bar], "[[", "") orelse return null;
    _ = manxLinkField(piped[bar+1..], "", "]]") orelse return null;

    const page = prepared.bytes;
    var out = page;
    const control = "\n__NOEDITSECTION__\n";
    if (!consume(&out, "__NOEDITSECTION__[[Category:Bretnish]]\n")) return null;
    const root = page.len - out.len;
    if (!consume(&out, "==Bretnish==" ++ control)) return null;
    const child = page.len - out.len;
    const heading = "===Marennym===";
    if (!consume(&out, heading ++ "\n'''") or !consume(&out, title) or
        !consume(&out, "'''\n") or !consume(&out, gloss)) return null;
    var openings = [_]usize{ root, child, 0, 0 };
    for ([_][2][]const u8{ .{ "{{-syn-}}", "====Co-Cheayllagh====\n" },
            .{ "{{-ant-}}", "====Noi-Cheeayl====\n" } }, 2..) |pair, i| {
        if (!std.mem.eql(u8, lines.next() orelse return null, pair[0])) return null;
        const line = lines.next() orelse return null;
        _ = manxLinkField(line, "# [[", "]]") orelse return null;
        if (!consume(&out, control)) return null;
        openings[i] = page.len - out.len;
        if (!consume(&out, pair[1]) or !consume(&out, line)) return null;
    }
    if (lines.next() != null or out.len != 0 or
        !std.mem.eql(usize, observed.page_wiki_openings, openings[0..1]) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &openings)) return null;
    return .{ .language = .cy, .parent = root, .start = child, .end = child + heading.len,
        .part = .adjective, .required_copy_end = page.len };
}

pub fn observeEsperantoAdjective(a: std.mem.Allocator, title: []const u8, original: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or !std.mem.startsWith(u8, original, esperanto_adjective_calls)) return &.{};
    var lines = std.mem.splitScalar(u8, original[esperanto_adjective_calls.len..], '\n');
    const plural = manxLinkField(lines.next() orelse return &.{}, "{{pn}} ({{p}}: '''[[", "]]''')") orelse return &.{};
    const sense = lines.next() orelse return &.{};
    if (manxLinkField(sense, "# [[", "]]") == null or !std.mem.eql(u8, lines.next() orelse return &.{}, "{{-ant-}}")) return &.{};
    const antonym = lines.next() orelse return &.{};
    if (manxLinkField(antonym, "* [[", "]]") == null or lines.next() != null) return &.{};

    const page = prepared.bytes;
    var out = page;
    const root = "==Esperanto==";
    const pos = "===Marennym===";
    const control = "\n__NOEDITSECTION__\n";
    if (!consume(&out, "__NOEDITSECTION__[[Category:Esperanto]]\n")) return &.{};
    const root_at = page.len - out.len;
    if (!consume(&out, root ++ control)) return &.{};
    const pos_at = page.len - out.len;
    if (!consume(&out, pos ++ "\n'''") or !consume(&out, title) or !consume(&out, "''' (''ylrey'': '''[[") or
        !consume(&out, plural) or !consume(&out, "]]''')\n") or !consume(&out, sense) or !consume(&out, control)) return &.{};
    const antonym_at = page.len - out.len;
    if (!consume(&out, "====Noi-Cheeayl====\n") or !std.mem.eql(u8, out, antonym) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{root_at, pos_at, antonym_at})) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .eo, .parent = root_at, .start = root_at, .end = root_at + root.len, .part = null },
        .{ .language = .eo, .parent = root_at, .start = pos_at, .end = pos_at + pos.len, .part = .adjective },
    });
}

pub const LinkedPluralBody = struct {
    plural: []const u8,
    sense: []const u8,
};

fn linkedPluralBody(rest: []const u8) ?LinkedPluralBody {
    const lf = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    const plural = manxLinkField(rest[0..lf], " ({{p}}: '''[[", "]]''')") orelse return null;
    const sense = rest[lf + 1 ..];
    _ = manxLinkField(sense, "# [[", "]]") orelse return null;
    return .{ .plural = plural, .sense = sense };
}

pub fn englishLinkedNoun(raw: []const u8) ?LinkedPluralBody {
    var rest = raw;
    if (!consume(&rest, "{{=en=}}\n{{-noun-}}\n{{pn}}")) return null;
    return linkedPluralBody(rest);
}

pub const LinkedNounOwner = enum {
    gd, es, pl, ca, gl, pt, it,

    pub fn language(self: LinkedNounOwner) Language {
        return switch (self) { inline else => |owner| @field(Language, @tagName(owner)) };
    }
};

pub const GenderedLinkedNoun = struct {
    owner: LinkedNounOwner,
    feminine: bool,
    body: LinkedPluralBody,
};

fn genderedPluralTail(rest_after_headword: []const u8) ?struct { feminine: bool, body: LinkedPluralBody } {
    var rest = rest_after_headword;
    const feminine = if (consume(&rest, "{{m}}")) false else if (consume(&rest, "{{f}}")) true else return null;
    const body = linkedPluralBody(rest) orelse return null;
    return .{ .feminine = feminine, .body = body };
}

pub fn genderedLinkedNoun(raw: []const u8) ?GenderedLinkedNoun {
    if (raw.len < 8 or !std.mem.startsWith(u8, raw, "{{=")) return null;
    const owner = std.meta.stringToEnum(LinkedNounOwner, raw[3..5]) orelse return null;
    var rest = raw[5..];
    if (!consume(&rest, "=}}\n{{-noun-}}\n{{pn}} ")) return null;
    const tail = genderedPluralTail(rest) orelse return null;
    return .{ .owner = owner, .feminine = tail.feminine, .body = tail.body };
}

pub fn observeGenderedLinkedNoun(a: std.mem.Allocator, title: []const u8, noun: GenderedLinkedNoun,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    return switch (noun.owner) {
        inline else => |owner| observeLinkedPluralBody(owner.language(), a, title, noun.body,
            if (noun.feminine) " ''bwo.''" else " ''fir.''", returned, prepared, observed),
    };
}

pub const WelshLinkedNoun = struct {
    feminine: bool,
    plural: []const u8,
    sense: []const u8,
};

pub fn welshLinkedNoun(raw: []const u8) ?WelshLinkedNoun {
    var rest = raw;
    if (!consume(&rest, "{{=cy=}}\n{{-noun-}}\n{{pn}} ")) return null;
    const tail = genderedPluralTail(rest) orelse return null;
    return .{ .feminine = tail.feminine, .plural = tail.body.plural, .sense = tail.body.sense };
}

pub fn observeWelshLinkedNoun(a: std.mem.Allocator, title: []const u8, noun: WelshLinkedNoun,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    return observeLinkedPluralBody(.cy, a, title, .{ .plural = noun.plural, .sense = noun.sense },
        if (noun.feminine) " ''bwo.''" else " ''fir.''", returned, prepared, observed);
}

// This neuter form has one definition with one link or two comma-separated alternatives.
pub fn polishNeuterLinkedNoun(raw: []const u8) ?LinkedPluralBody {
    var rest = raw;
    if (!consume(&rest, "{{=pl=}}\n{{-noun-}}\n{{pn}} {{n}}")) return null;
    const lf = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    const plural = manxLinkField(rest[0..lf], " ({{p}}: '''[[", "]]''')") orelse return null;
    const sense = rest[lf + 1 ..];
    const comma = std.mem.indexOf(u8, sense, ", ") orelse sense.len;
    const first = manxLinkField(sense[0..comma], "# [[", "]]") orelse return null;
    if (!cleanLiteralField(plural) or !cleanLiteralField(first)) return null;
    if (comma != sense.len) {
        const second = manxLinkField(sense[comma + 2 ..], "[[", "]]") orelse return null;
        if (!cleanLiteralField(second)) return null;
    }
    return .{ .plural = plural, .sense = sense };
}

pub fn observePolishNeuterLinkedNoun(a: std.mem.Allocator, title: []const u8, noun: LinkedPluralBody,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    return observeLinkedPluralBody(.pl, a, title, noun, " ''n''", returned, prepared, observed);
}

pub fn observeEnglishLinkedNoun(a: std.mem.Allocator, title: []const u8, noun: LinkedPluralBody,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    return observeLinkedPluralBody(.en, a, title, noun, "", returned, prepared, observed);
}

fn observeLinkedPluralBody(comptime lang: Language, a: std.mem.Allocator, title: []const u8, body: LinkedPluralBody,
    gender: []const u8, returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or manxLinkField(title, "", "") == null) return &.{};
    const page = prepared.bytes;
    var rest = page;
    const label = comptime lang.label();
    const category = comptime switch (lang) {
        .en, .cy, .pl, .it => "__NOEDITSECTION__[[Category:" ++ label ++ "]]\n",
        .gd, .es, .pt, .ca => "__NOEDITSECTION__[[Ronney:" ++ label ++ "]]\n",
        .gl => "__NOEDITSECTION__[[Ronney:Galeeshish|*]][[Ronney:Galeeshish]]\n",
        else => @compileError("missing linked noun provider"),
    };
    if (!consume(&rest, category)) return &.{};
    const root = "==" ++ label ++ "==";
    const parent = page.len - rest.len;
    if (!consume(&rest, root ++ "\n__NOEDITSECTION__\n")) return &.{};
    const part = "===Ennymockle===";
    const child = page.len - rest.len;
    if (!consume(&rest, part ++ "\n'''") or !consume(&rest, title) or !consume(&rest, "'''") or
        !consume(&rest, gender) or !consume(&rest, " (''ylrey'': '''[[") or !consume(&rest, body.plural) or
        !consume(&rest, "]]''')\n") or !std.mem.eql(u8, rest, body.sense) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{parent}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ parent, child })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = lang, .parent = parent, .start = parent, .end = parent + root.len, .part = null },
        .{ .language = lang, .parent = parent, .start = child, .end = child + part.len, .part = .noun, .copy_through_body = true },
    });
}

// The first declaration was authenticated by the one-hop loader. Both noun
// lines and the Cornish spelling section must survive in their original order.
pub fn observeWelshCornishNouns(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, scope: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null) return &.{};
    var input = std.mem.splitScalar(u8, raw, '\n');
    const page = prepared.bytes;
    var output = page;
    var roles: [2]Located = undefined;
    var roots: [2]usize = undefined;
    var opening_offsets: [5]usize = undefined;
    for ([_]Language{ .cy, .kw }, 0..) |lang, i| {
        if (i == 1 and ((input.next() orelse return &.{}).len != 0 or !consume(&output, "\n\n"))) return &.{};
        const declaration = if (i == 0) "{{-cy-}}" else "{{=kw=}}";
        const category = if (i == 0) "__NOEDITSECTION__[[Category:Bretnish]]\n" else "__NOEDITSECTION__[[Ronney:Cornish]]\n";
        if (!std.mem.eql(u8, input.next() orelse return &.{}, declaration) or
            !std.mem.eql(u8, input.next() orelse return &.{}, "{{-noun-}}") or !consume(&output, category)) return &.{};
        const plural = manxLinkField(input.next() orelse return &.{}, "{{pn}} {{f}} ({{p}}: '''[[", "]]''')") orelse return &.{};
        const sense = input.next() orelse return &.{};
        _ = manxLinkField(sense, "# [[", "]]") orelse return &.{};
        roots[i] = page.len - output.len;
        if (!consume(&output, "==") or !consume(&output, lang.label()) or !consume(&output, "==\n__NOEDITSECTION__\n")) return &.{};
        const child = page.len - output.len;
        const noun = "===Ennymockle===";
        if (!consume(&output, noun ++ "\n'''") or !consume(&output, title) or
            !consume(&output, "''' ''bwo.'' (''ylrey'': '''[[") or !consume(&output, plural) or
            !consume(&output, "]]''')\n") or !consume(&output, sense)) return &.{};
        opening_offsets[2 * i] = roots[i];
        opening_offsets[2 * i + 1] = child;
        roles[i] = .{ .language = lang, .parent = roots[i], .start = child, .end = child + noun.len,
            .part = .noun, .required_copy_end = page.len - output.len };
    }
    const alternate = input.next() orelse return &.{};
    const spelling = input.next() orelse return &.{};
    _ = manxLinkField(spelling, "# [[", "]]") orelse return &.{};
    if (input.next() != null or !std.mem.eql(u8, alternate, "=== Lettraghey elley ===") or !consume(&output, "\n")) return &.{};
    opening_offsets[4] = page.len - output.len;
    if (!consume(&output, alternate) or !consume(&output, "\n") or !std.mem.eql(u8, output, spelling) or
        !std.mem.eql(usize, scope.page_wiki_openings, &roots) or !std.mem.eql(usize, scope.page_wiki_all_openings, &opening_offsets)) return &.{};
    roles[1].required_copy_end = page.len;
    return a.dupe(Located, &roles);
}

// Accept literal prose and ordinary links, including a single authored display label.
fn literalLinkedSymbolGloss(gloss: []const u8) bool {
    var rest = gloss;
    var linked = false;
    while (std.mem.indexOfAny(u8, rest, "[]{}<>\r")) |at| {
        rest = rest[at..];
        if (!consume(&rest, "[[")) return false;
        const close = std.mem.indexOf(u8, rest, "]]") orelse return false;
        var fields = std.mem.splitScalar(u8, rest[0..close], '|');
        _ = manxLinkField(fields.next().?, "", "") orelse return false;
        if (fields.next()) |label| {
            _ = manxLinkField(label, "", "") orelse return false;
            if (fields.next() != null) return false;
        }
        linked = true;
        rest = rest[close + 2 ..];
    }
    return linked;
}

pub const symbol_opener = "{{=mul=}}\n[[File:";

// The lead Figure belongs to the language section. Only the following H3
// receives a role, after its complete direct definition run has been copied.
pub fn symbolPart(title: []const u8, raw: []const u8, returned: anytype, prepared: anytype, scope: anytype) ?Located {
    if (!observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null) return null;
    const page = prepared.bytes;
    const category = "__NOEDITSECTION__[[Ronney:Eddyrashoonagh]]\n";
    const root = "==Eddyrashoonagh==\n";
    const heading = "===Cowrey===";
    var lines = std.mem.splitScalar(u8, raw, '\n');
    if (!std.mem.eql(u8, lines.next() orelse return null, "{{=mul=}}")) return null;
    const file = manxLinkField(lines.next() orelse return null, "[[File:", "|80px|right|frameless|{{PAGENAME}}]]") orelse return null;
    if (!std.mem.eql(u8, lines.next() orelse return null, "{{-symbol-}}")) return null;
    var out = page;
    if (!consume(&out, category ++ root ++ "[[File:") or !consume(&out, file) or
        !consume(&out, "|80px|right|frameless|") or !consume(&out, title) or !consume(&out, "]]\n__NOEDITSECTION__\n")) return null;
    const child = page.len - out.len;
    const all = scope.page_wiki_all_openings;
    if (!std.mem.eql(usize, scope.page_wiki_openings, &.{category.len}) or all.len < 2 or
        all[0] != category.len or all[1] != child or !consume(&out, heading ++ "\n")) return null;
    var count: usize = 0;
    while (std.mem.startsWith(u8, lines.rest(), "#")) {
        const line = lines.next().?;
        if (line.len < 2 or (line[1] != ' ' and line[1] != '(') or
            !literalLinkedSymbolGloss(line[1..]) or
            !consume(&out, line) or !consume(&out, "\n")) return null;
        count += 1;
    }
    if (count == 0) return null;
    // Titles and bodies after the run are ordinary sibling/child sections.
    // At application, require exactly these numbered blocks in the actual H3.
    const end = page.len - out.len;
    return .{ .language = .mul, .parent = category.len, .start = child, .end = child + heading.len,
        .required_copy_end = end, .part = .symbol, .direct_definitions = count };
}

// A masculine Cornish noun and a sibling verb share one rendered language root.
// The noun is already classified. Only the verb needs a located POS proof.
pub const CornishNounVerb = struct {
    noun_sense: []const u8,
    verb_sense: []const u8,

    pub fn parse(raw: []const u8) ?CornishNounVerb {
        var rest = raw;
        if (!consume(&rest, "{{=kw=}}\n{{-noun-}}\n{{pn}} {{m}}\n")) return null;
        const lf = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
        const noun_sense = rest[0..lf];
        _ = manxLinkField(noun_sense, "# [[", "]]") orelse return null;
        rest = rest[lf..];
        if (!consume(&rest, "\n{{-verb-}}\n{{pn}}\n# ")) return null;
        var links = std.mem.splitScalar(u8, rest, ' ');
        for (0..3) |_| _ = manxLinkField(links.next() orelse return null, "[[", "]]") orelse return null;
        if (links.next() != null) return null;
        return .{ .noun_sense = noun_sense, .verb_sense = rest };
    }

    pub fn observe(self: CornishNounVerb, a: std.mem.Allocator, title: []const u8, returned: anytype,
        prepared: anytype, scope: anytype) ![]const Located
    {
        if (!observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null) return &.{};
        const category = "__NOEDITSECTION__[[Ronney:Cornish]]\n";
        const root = "==Cornish==\n__NOEDITSECTION__\n";
        const noun = "===Ennymockle===";
        const verb = "===Breear===";
        const page = prepared.bytes;
        var rest = page;
        if (!consume(&rest, category ++ root ++ noun ++ "\n'''") or !consume(&rest, title) or
            !consume(&rest, "''' ''fir.''\n") or !consume(&rest, self.noun_sense) or
            !consume(&rest, "\n__NOEDITSECTION__\n")) return &.{};
        const child = page.len - rest.len;
        if (!consume(&rest, verb ++ "\n'''") or !consume(&rest, title) or !consume(&rest, "'''\n# ") or
            !std.mem.eql(u8, rest, self.verb_sense) or
            !std.mem.eql(usize, scope.page_wiki_openings, &.{category.len}) or
            !std.mem.eql(usize, scope.page_wiki_all_openings, &.{ category.len, category.len + root.len, child })) return &.{};
        return a.dupe(Located, &.{.{
            .language = .kw, .part = .verb, .parent = category.len,
            .start = child, .end = child + verb.len, .required_copy_end = page.len,
        }});
    }
};

test "Cornish sibling verb requires a complete observed and copied owner" {
    const raw = "{{=kw=}}\n{{-noun-}}\n{{pn}} {{m}}\n# [[a]]\n{{-verb-}}\n{{pn}}\n# [[b]] [[a]] [[c]]";
    const page = "__NOEDITSECTION__[[Ronney:Cornish]]\n==Cornish==\n__NOEDITSECTION__\n===Ennymockle===\n'''t''' ''fir.''\n# [[a]]\n__NOEDITSECTION__\n===Breear===\n'''t'''\n# [[b]] [[a]] [[c]]";
    const Text = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "", generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8, page_wiki_scope_complete: bool = true,
        page_wiki_openings: []const usize, page_wiki_all_openings: []const usize,
    };
    const pair = CornishNounVerb.parse(raw).?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = std.mem.indexOf(u8, page, "==Cornish==").?;
    const noun = std.mem.indexOf(u8, page, "===Ennymockle===").?;
    const child = std.mem.indexOf(u8, page, "===Breear===").?;
    const text = Text{ .bytes = page };
    const scope = Scope{ .page_html_source = page, .page_wiki_openings = &.{root},
        .page_wiki_all_openings = &.{ root, noun, child } };
    const titles = try pair.observe(a, "t", text, text, scope);
    try std.testing.expectEqual(@as(usize, 1), titles.len);
    try std.testing.expectEqual(Part.verb, titles[0].part.?);
    try std.testing.expectEqual(root, titles[0].parent);
    try std.testing.expectEqual(child, titles[0].start);
    try std.testing.expectEqual(page.len, titles[0].required_copy_end.?);
    for ([_]Text{
        .{ .bytes = page, .unknown = true }, .{ .bytes = page, .lost_missing_range = true },
        .{ .bytes = page, .ranges = "x" }, .{ .bytes = page, .literal_curly_ranges = "x" },
        .{ .bytes = page, .generated_links = "x" }, .{ .bytes = page, .generated_source = page },
    }) |tainted| {
        try std.testing.expect((try pair.observe(a, "t", tainted, text, scope)).len == 0);
        try std.testing.expect((try pair.observe(a, "t", text, tainted, scope)).len == 0);
    }
    var changed = scope;
    changed.page_html_source = try a.dupe(u8, page);
    try std.testing.expect((try pair.observe(a, "t", text, text, changed)).len == 0);
    changed = scope;
    changed.page_wiki_scope_complete = false;
    try std.testing.expect((try pair.observe(a, "t", text, text, changed)).len == 0);
    changed = scope;
    changed.page_wiki_all_openings = &.{ root, child };
    try std.testing.expect((try pair.observe(a, "t", text, text, changed)).len == 0);
    changed = scope;
    changed.page_wiki_openings = &.{ root, child };
    try std.testing.expect((try pair.observe(a, "t", text, text, changed)).len == 0);

    const Copy = struct { page_start: usize, owner_start: usize, len: usize };
    const full = Copy{ .page_start = root, .owner_start = 0, .len = page.len - root };
    const local = Text{ .bytes = page[root..] };
    const owned = try project(a, titles, "kw", "Cornish", page, local, &[_]Copy{full});
    try std.testing.expectEqual(@as(usize, 1), owned.len);
    try std.testing.expectEqual(Part.verb, owned[0].part);
    try std.testing.expectEqual(child - root + 3, owned[0].child_title);
    const wrong: []u8 = try a.dupe(u8, page[root..]);
    wrong[wrong.len - 1] = '!';
    for ([_]Text{ .{ .bytes = wrong }, .{ .bytes = local.bytes, .ranges = "x" } }) |bad|
        try std.testing.expect((try project(a, titles, "kw", "Cornish", page, bad, &[_]Copy{full})).len == 0);
    try std.testing.expect((try project(a, titles, "cy", "Welsh", page, local, &[_]Copy{full})).len == 0);
    try std.testing.expect((try project(a, titles, "kw", "Cornish", page, local, &[_]Copy{ full, full })).len == 0);
    var short = full;
    short.len -= 1;
    try std.testing.expect((try project(a, titles, "kw", "Cornish", page, local, &[_]Copy{short})).len == 0);
}

/// Each banner bit represents both the indexed declaration and its dated name provider.
pub const VerbRole = enum {
    en, cy, nl, ca, fr, pt, es, noun, verb, phon, pn, p, m, en_regular, cy_regular, af, br, cs, ga, gd, gl, it, sk, f, syn, etym, de, kw, la, propn, fir, bwo, gv, gv_name, pronoun, pronoun_table, da, c, n, is_boundary, no_boundary,

    pub fn bit(self: VerbRole) u64 {
        return @as(u64, 1) << @intCast(@intFromEnum(self));
    }
    pub fn allows(self: VerbRole, mask: u64) bool {
        return mask & self.bit() != 0;
    }
    pub fn language(self: VerbRole) ?Language {
        return switch (self) {
            .en, .cy, .nl, .ca, .fr, .pt, .es, .af, .br, .cs, .ga, .gd, .gl, .it, .sk, .de, .kw, .la, .gv, .da => std.meta.stringToEnum(Language, @tagName(self)),
            else => null,
        };
    }
};

// Compare one exact raw/returned owner at a time. A peer's ending or an
// identically spelled heading in a different owner cannot complete this proof.
const VerbRegion = struct {
    raw: []const u8,
    output: []const u8,
    page: []const u8,
    all: *[]const usize,
    roles: u64,
    title: []const u8,

    fn both(self: *VerbRegion, raw: []const u8, rendered: []const u8) bool {
        return consume(&self.raw, raw) and consume(&self.output, rendered);
    }
    fn at(self: VerbRegion) usize {
        return @intFromPtr(self.output.ptr) - @intFromPtr(self.page.ptr);
    }
    fn opening(self: *VerbRegion) bool {
        if (self.all.*.len == 0 or self.all.*[0] != self.at()) return false;
        self.all.* = self.all.*[1..];
        return true;
    }
    fn heading(self: *VerbRegion, role: VerbRole, call: []const u8, label: []const u8) bool {
        return role.allows(self.roles) and self.authenticatedHeading(call, label);
    }
    // The caller supplies either an authenticated role bit or a separate dated
    // capability. Existing regional callers retain their exact role checks.
    fn authenticatedHeading(self: *VerbRegion, call: []const u8, label: []const u8) bool {
        return self.both(call, "__NOEDITSECTION__\n") and self.opening() and consume(&self.output, label);
    }
    fn pn(self: *VerbRegion) bool {
        return VerbRole.pn.allows(self.roles) and self.both("{{pn}}", "'''") and
            consume(&self.output, self.title) and consume(&self.output, "'''");
    }
    fn nounHead(self: *VerbRegion) bool {
        if (!self.pn() or !VerbRole.p.allows(self.roles)) return false;
        if (std.mem.startsWith(u8, self.raw, " {{m}}") and
            (!VerbRole.m.allows(self.roles) or !self.both(" {{m}}", " ''fir.''"))) return false;
        if (std.mem.startsWith(u8, self.raw, " {{-cyregpl-}}") or std.mem.startsWith(u8, self.raw, " {{-enregpl-}}"))
            return self.regularPlural();
        if (!self.both(" ({{p}}: '''[[", " (''ylrey'': '''[[")) return false;
        const end = std.mem.indexOf(u8, self.raw, "]]''')\n") orelse return false;
        const spelling = manxLinkField(self.raw[0..end], "", "") orelse return false;
        return self.both(spelling, spelling) and self.both("]]''')", "]]''')");
    }
    fn regularPlural(self: *VerbRegion) bool {
        const welsh = std.mem.startsWith(u8, self.raw, " {{-cyregpl-}}");
        const role: VerbRole = if (welsh) .cy_regular else .en_regular;
        return role.allows(self.roles) and self.both(if (welsh) " {{-cyregpl-}}" else " {{-enregpl-}}", " (''ylrey'': '''") and
            consume(&self.output, self.title) and consume(&self.output, if (welsh) "au''')" else "s''')");
    }
    fn verbHead(self: *VerbRegion) bool {
        if (std.mem.startsWith(u8, self.raw, "'''to ")) {
            return self.both("'''to ", "'''to ") and self.both(self.title, self.title) and self.both("'''", "'''");
        }
        if (std.mem.startsWith(u8, self.raw, "'''to''' ") and !self.both("'''to''' ", "'''to''' ")) return false;
        return self.pn();
    }
    fn senses(self: *VerbRegion, allow_qualifier: bool) bool {
        var count: usize = 0;
        while (std.mem.startsWith(u8, self.raw, "\n# ")) {
            const end = std.mem.indexOfScalarPos(u8, self.raw, 1, '\n') orelse self.raw.len;
            const literal = self.raw[0..end];
            var rest = literal[3..];
            if (allow_qualifier and consume(&rest, "(''")) {
                const close = std.mem.indexOf(u8, rest, "'') ") orelse return false;
                _ = manxLinkField(rest[0..close], "", "") orelse return false;
                rest = rest[close + 4 ..];
            }
            while (true) {
                if (!consume(&rest, "[[")) return false;
                const close = std.mem.indexOf(u8, rest, "]]") orelse return false;
                _ = manxLinkField(rest[0..close], "", "") orelse return false;
                rest = rest[close + 2 ..];
                if (rest.len == 0) break;
                if (!consume(&rest, ", ") and !consume(&rest, " ")) return false;
            }
            if (!self.both(literal, literal)) return false;
            count += 1;
        }
        return count != 0;
    }
};

pub fn observeTerminalVerbs(a: std.mem.Allocator, mask: u64, title: []const u8, original: []const u8,
    returned: anytype, prepared: anytype, scope: anytype, authored: anytype, rendered: anytype,
    include_english_regular_noun: bool) ![]const Located
{
    if (!observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null or
        authored.len != rendered.len or scope.page_wiki_openings.len != authored.len) return &.{};
    var originals = std.mem.splitSequence(u8, original, "\n\n");
    var regions = std.mem.splitSequence(u8, prepared.bytes, "\n\n");
    var all = scope.page_wiki_all_openings;
    var seen: std.EnumSet(VerbRole) = .empty;
    var found: std.ArrayList(Located) = .empty;
    defer found.deinit(a);
    for (authored, rendered, scope.page_wiki_openings) |src, dst, root| {
        const chunk = originals.next() orelse return &.{};
        const paragraph = regions.next() orelse return &.{};
        const banner = std.meta.stringToEnum(VerbRole, src.heading) orelse return &.{};
        switch (banner) { .en,.cy,.nl,.ca,.fr,.pt,.es => {}, else => return &.{} }
        const lang = banner.language() orelse return &.{};
        if (!banner.allows(mask) or seen.contains(banner) or chunk.ptr != src.source.ptr or
            !std.mem.eql(u8, dst.heading, lang.label())) return &.{};
        seen.insert(banner);
        var r = VerbRegion{ .page = prepared.bytes, .raw = chunk, .output = paragraph,
            .all = &all, .roles = mask, .title = title };
        const category = switch (lang) { .ca, .es, .pt => "[[Ronney:", else => "[[Category:" };
        if (!r.both("{{=", "__NOEDITSECTION__") or !consume(&r.output, category) or
            !r.both(@tagName(lang), lang.label()) or !r.both("=}}\n", "]]\n") or
            r.at() != root or dst.source.ptr != r.output.ptr or !r.opening() or !consume(&r.output, "==") or
            !consume(&r.output, lang.label()) or !consume(&r.output, "==\n")) return &.{};
        if (std.mem.startsWith(u8, r.raw, "{{-phon-}}\n")) {
            if (!r.heading(.phon, "{{-phon-}}\n", "===Coraaghey===\n")) return &.{};
            const lf = std.mem.indexOfScalar(u8, r.raw, '\n') orelse return &.{};
            const ipa = r.raw[0..lf];
            if (!std.mem.startsWith(u8, ipa, "* IPA: /") or !std.mem.endsWith(u8, ipa, "/") or
                std.mem.indexOfAny(u8, ipa, "{}[]<>\r") != null or !r.both(ipa, ipa) or !r.both("\n", "\n")) return &.{};
        }
        if (std.mem.startsWith(u8, r.raw, "{{-noun-}}\n")) {
            const noun_heading = "===Ennymockle===";
            if (!r.heading(.noun, "{{-noun-}}\n", noun_heading ++ "\n")) return &.{};
            const noun_start = r.at() - noun_heading.len - 1;
            const english_regular = include_english_regular_noun and lang == .en and
                std.mem.startsWith(u8, r.raw, "{{pn}} {{-enregpl-}}\n");
            if (!r.nounHead() or !r.senses(true)) return &.{};
            if (r.raw.len == 0 and r.output.len == 0) continue;
            // Keep this noun only as part of the complete terminal-verb proof.
            if (english_regular) try found.append(a, .{
                .language = lang,
                .parent = root,
                .start = noun_start,
                .end = noun_start + noun_heading.len,
                .part = .noun,
                .required_copy_end = r.at(),
            });
            if (!r.both("\n", "\n")) return &.{};
        }
        if (lang == .cy or lang == .nl or (lang != .en and !std.mem.startsWith(u8, r.raw, "{{-verb-}}\n{{pn}}\n"))) return &.{};
        const label = "===Breear===";
        if (!r.heading(.verb, "{{-verb-}}\n", label ++ "\n")) return &.{};
        const child = r.at() - label.len - 1;
        if (!r.verbHead() or !r.senses(false) or r.raw.len != 0 or r.output.len != 0) return &.{};
        if (r.at() - root > dst.source.len) return &.{};
        try found.append(a, .{ .language = lang, .parent = root, .start = child, .end = child + label.len,
            .part = .verb, .required_copy_end = r.at() });
    }
    if (originals.next() != null or regions.next() != null or all.len != 0) return &.{};
    return found.toOwnedSlice(a);
}

pub fn regionalNounPrefix(raw: []const u8, page: []const u8) bool {
    if (std.mem.startsWith(u8, raw, "{{=")) return std.mem.startsWith(u8, page, "__NOEDITSECTION__[[");
    const lf = std.mem.indexOfScalar(u8, raw, '\n') orelse return false;
    if (manxLinkField(raw[0..lf], ":''Jeeagh er neesht:'' '''[[", "]]'''") == null) return false;
    return std.mem.startsWith(u8, raw[lf+1..], "{{=") and std.mem.startsWith(u8, page, raw[0..lf+1]) and
        std.mem.startsWith(u8, page[lf+1..], "__NOEDITSECTION__[[");
}


fn regionalBanner(lang: Language) ?[]const u8 {
    return switch (lang) {
        .gl => "__NOEDITSECTION__[[Ronney:Galeeshish|*]][[Ronney:Galeeshish]]\n",
        inline .ca, .af, .pt, .es, .ga, .gd, .de, .kw, .la => |v| comptime "__NOEDITSECTION__[[Ronney:" ++ v.label() ++ "]]\n",
        inline .br, .cs, .sk, .cy, .en, .fr, .nl, .it, .da => |v| comptime "__NOEDITSECTION__[[Category:" ++ v.label() ++ "]]\n",
        else => return null,
    };
}

// The normal partitioner has already selected both owners. Certify the noun within
// that exact raw/returned region; no search for matching glosses in peer records.
fn openNounRegion(mask: u64, title: []const u8, whole_raw: []const u8, returned: anytype, prepared: anytype,
    scope: anytype, src: anytype, dst: anytype, root: usize, all: *[]const usize) ?VerbRegion
{
    if (!observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null) return null;
    const role = std.meta.stringToEnum(VerbRole, src.heading) orelse return null;
    const lang = role.language() orelse return null;
    if (!role.allows(mask) or !std.mem.eql(u8, dst.heading, lang.label())) return null;
    const page = prepared.bytes;
    if (!within(whole_raw, src.source) or !within(page, dst.source) or root > page.len or dst.source.ptr != page[root..].ptr) return null;
    const banner = regionalBanner(lang) orelse return null;
    if (!std.mem.endsWith(u8,page[0..root],banner)) return null;
    const banner_at = root - banner.len;
    if (banner_at != 0 and page[banner_at-1] != '\n') return null;
    while (all.*.len != 0 and all.*[0] < root) all.* = all.*[1..];
    var r = VerbRegion{ .raw=src.source, .output=dst.source, .page=page, .all=all, .roles=mask, .title=title };
    if (!r.opening() or !r.both("{{=", "==") or !r.both(@tagName(lang),lang.label()) or !r.both("=}}\n","==\n")) return null;
    return r;
}

// Match only the unparameterized proper-noun declaration under an authenticated
// banner. A pronunciation prelude, if present, must itself be copied verbatim.
pub fn regionProperNoun(mask: u64, title: []const u8, whole_raw: []const u8, returned: anytype, prepared: anytype,
    scope: anytype, src: anytype, dst: anytype, root: usize, next_heading: ?[]const u8) ?Located
{
    var all = scope.page_wiki_all_openings;
    var r = openNounRegion(mask, title, whole_raw, returned, prepared, scope, src, dst, root, &all) orelse return null;
    const lang = std.meta.stringToEnum(Language, src.heading) orelse return null;
    switch (lang) { .br, .cy, .de, .en, .ga, .gd, .kw, .la => {}, else => return null }
    if (std.mem.startsWith(u8, r.raw, "{{-phon-}}\n")) {
        if (!r.heading(.phon, "{{-phon-}}\n", "===Coraaghey===\n")) return null;
        var count: usize = 0;
        while (std.mem.startsWith(u8, r.raw, "* ")) {
            const lf = std.mem.indexOfScalar(u8, r.raw, '\n') orelse return null;
            const line = r.raw[0..lf];
            if (!std.mem.endsWith(u8, line, "/") or std.mem.indexOfAny(u8, line, "[]{}<>\r=") != null) return null;
            if (!std.mem.startsWith(u8, line, "* IPA: /")) {
                if (!std.mem.startsWith(u8, line, "* ''(") or std.mem.indexOf(u8, line, ")'' IPA: /") == null) return null;
            }
            if (!r.both(line, line) or !r.both("\n", "\n")) return null;
            count += 1;
        }
        if (count == 0) return null;
    }
    const heading = "===Ennym Cair===";
    if (!r.heading(.propn, "{{-propn-}}\n", heading ++ "\n")) return null;
    const child = r.at() - heading.len - 1;
    if (std.mem.startsWith(u8, r.raw, "{{pn}} ({{p}}:")) {
        if (!r.nounHead()) return null;
    } else {
        if (!r.pn()) return null;
        if (std.mem.startsWith(u8, r.raw, " {{")) {
            if (std.mem.startsWith(u8, r.raw, " {{f}}")) {
                if (!VerbRole.f.allows(mask) or !r.both(" {{f}}", " ''bwo.''")) return null;
            } else if (std.mem.startsWith(u8, r.raw, " {{fir}}")) {
                if (!VerbRole.fir.allows(mask) or !r.both(" {{fir}}", " <span title=\"firrynagh\">''fir.''</span>")) return null;
            } else if (!VerbRole.bwo.allows(mask) or !r.both(" {{bwo}}", " <span title=\"bwoirrinagh\">''bwo.''</span>")) return null;
        }
    }
    if (!r.senses(false)) return null;
    const end = r.at();
    // A following sibling terminates this role. Its spelling and observed
    // opening delimit the proof; its own classification comes from its own path.
    if (std.mem.startsWith(u8, r.raw, "\n{{-adj-}}\n") or std.mem.startsWith(u8, r.raw, "\n{{-noun-}}\n")) {
        const adjective = std.mem.startsWith(u8, r.raw, "\n{{-adj-}}\n");
        if (!consume(&r.output, "\n__NOEDITSECTION__\n") or !r.opening() or
            !consume(&r.output, if (adjective) "===Marennym===\n" else "===Ennymockle===\n")) return null;
    } else if ((r.raw.len != 0 and !std.mem.eql(u8, r.raw, "\n\n")) or !nounBoundary(&r, next_heading)) return null;
    return .{ .language = lang, .parent = root, .start = child, .end = child + heading.len,
        .required_copy_end = end, .part = .proper_noun };
}

// This end has been paired with the next independently resolved declaration
// by the ordinary partitioner. Its category belongs before the peer's H2.
pub const LiteralNounEnd = union(enum) {
    page,
    peer: struct { lang: Language, raw: []const u8, rendered: []const u8, root: usize },

    fn matches(self: LiteralNounEnd, r: *VerbRegion, whole_raw: []const u8) bool {
        switch (self) {
            .page => return r.raw.len == 0 and r.output.len == 0 and r.all.*.len == 0 and
                r.raw.ptr == whole_raw[whole_raw.len..].ptr and r.at() == r.page.len,
            .peer => |peer| {
                if (!std.mem.eql(u8, r.raw, "\n\n") or r.raw[2..].ptr != peer.raw.ptr or
                    !within(whole_raw, peer.raw) or !within(r.page, peer.rendered) or
                    peer.root > r.page.len or peer.rendered.ptr != r.page[peer.root..].ptr or
                    r.all.*.len == 0 or r.all.*[0] != peer.root) return false;
                const banner = regionalBanner(peer.lang) orelse return false;
                if (!consume(&r.output, "\n\n") or !consume(&r.output, banner) or
                    r.output.len != 0 or r.at() != peer.root) return false;
                var raw = peer.raw;
                var out = peer.rendered;
                return consume(&raw, "{{=") and consume(&raw, @tagName(peer.lang)) and consume(&raw, "=}}\n") and
                    consume(&out, "==") and consume(&out, peer.lang.label()) and consume(&out, "==\n");
            },
        }
    }
};

fn cleanLiteralField(field: []const u8) bool {
    for (field) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

// Boundary evidence for the actual Danish-first source family. A following
// Icelandic/Norwegian banner closes the copy; it grants no POS to that peer.
pub const DanishNounEnd = struct {
    code: []const u8,
    label: []const u8,
    raw: []const u8,
    rendered: []const u8,
    root: usize,

    fn matches(self: DanishNounEnd, r: *VerbRegion, whole_raw: []const u8) bool {
        const banner = if (std.mem.eql(u8, self.code, "is") and std.mem.eql(u8, self.label, "Eeslynnish"))
            "__NOEDITSECTION__[[Category:Eeslynnish]]\n"
        else if (std.mem.eql(u8, self.code, "no") and std.mem.eql(u8, self.label, "Norlynnish"))
            "__NOEDITSECTION__[[Category:Norlynnish]]\n"
        else return false;
        if (!std.mem.eql(u8, r.raw, "\n\n") or r.raw[2..].ptr != self.raw.ptr or
            !within(whole_raw, self.raw) or !within(r.page, self.rendered) or
            self.root > r.page.len or self.rendered.ptr != r.page[self.root..].ptr or
            r.all.*.len == 0 or r.all.*[0] != self.root) return false;
        if (!consume(&r.output, "\n\n") or !consume(&r.output, banner) or
            r.output.len != 0 or r.at() != self.root) return false;
        var raw = self.raw;
        var out = self.rendered;
        return consume(&raw, "{{=") and consume(&raw, self.code) and consume(&raw, "=}}\n") and
            consume(&out, "==") and consume(&out, self.label) and consume(&out, "==\n");
    }
};

fn danishSimpleLink(r: *VerbRegion) bool {
    if (!std.mem.startsWith(u8, r.raw, "[[")) return false;
    const close = std.mem.indexOf(u8, r.raw[2..], "]]") orelse return false;
    const length = close + 4;
    const target = manxLinkField(r.raw[0..length], "[[", "]]") orelse return false;
    return cleanLiteralField(target) and r.both(r.raw[0..length], r.raw[0..length]);
}

// Only the initial Bulgarian noun is a result. Match both independent heads
// and definitions before certifying the first owner's copy.
pub fn bulgarianRussianNoun(mask: u64, title: []const u8, raw: []const u8, returned: anytype,
    prepared: anytype, scope: anytype, authored: anytype, rendered: anytype) ?Located
{
    if ((mask & (VerbRole.f.bit() | VerbRole.m.bit() | VerbRole.n.bit())) == 0 or
        !observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null or !cleanLiteralField(title) or
        authored.len != 2 or rendered.len != 2 or scope.page_wiki_openings.len != 2) return null;
    const page = prepared.bytes;
    var all = scope.page_wiki_all_openings;
    var r = VerbRegion{ .page = page, .raw = raw, .output = page, .all = &all, .roles = mask, .title = title };
    var proof: ?Located = null;
    const forms = [_]struct { role: VerbRole, raw: []const u8, output: []const u8 }{
        .{ .role = .f, .raw = ") {{f}}\n# ", .output = ") ''bwo.''\n# " },
        .{ .role = .m, .raw = ") {{m}}\n# ", .output = ") ''fir.''\n# " },
        .{ .role = .n, .raw = ") {{n}}\n# ", .output = ") ''n''\n# " },
    };
    var form = forms[0];
    const heading = "===Ennymockle===";
    inline for (.{ .{ "bg", "Bulgeyrish" }, .{ "ru", "Rooshish" } }, 0..) |owner, i| {
        const src = authored[i];
        const dst = rendered[i];
        if (src.hyphen_marker or !std.mem.eql(u8, src.heading, owner[0]) or !std.mem.eql(u8, dst.heading, owner[1]) or
            !within(raw, src.source) or !within(page, dst.source) or src.source.ptr != r.raw.ptr or
            !consume(&r.output, "__NOEDITSECTION__[[Category:" ++ owner[1] ++ "]]\n")) return null;
        const root = r.at();
        if (dst.source.ptr != r.output.ptr or scope.page_wiki_openings[i] != root or !r.opening() or
            !r.both("{{=" ++ owner[0] ++ "=}}\n", "==" ++ owner[1] ++ "==\n") or
            !r.heading(.noun, "{{-noun-}}\n", heading ++ "\n")) return null;
        const child = r.at() - heading.len - 1;
        if (!r.pn() or !r.both(" (", " (")) return null;
        const end = std.mem.indexOfScalar(u8, r.raw, ')') orelse return null;
        const text = manxLinkField(r.raw[0..end], "", "") orelse return null;
        if (!cleanLiteralField(text) or std.mem.indexOfAny(u8, text, "(&") != null or
            !r.both(text, text)) return null;
        if (i == 0) {
            form = for (forms) |candidate| {
                if (std.mem.startsWith(u8, r.raw, candidate.raw)) break candidate;
            } else return null;
            if (!form.role.allows(mask)) return null;
        }
        if (!r.both(form.raw, form.output) or !danishSimpleLink(&r)) return null;
        if (i == 0) {
            proof = .{ .language = .bg, .parent = root, .start = child, .end = child + heading.len,
                .part = .noun, .required_copy_end = r.at() };
            if (!r.both("\n\n", "\n\n")) return null;
        }
        // Each authored slice ends at its own fence. The partitioner puts the
        // next banner's invisible category at the end of the first output slice.
        if (src.source.len != @intFromPtr(r.raw.ptr) - @intFromPtr(src.source.ptr)) return null;
        const trailing = if (i == 0) "__NOEDITSECTION__[[Category:Rooshish]]\n".len else 0;
        if (dst.source.len != r.at() - root + trailing) return null;
    }
    return if (r.raw.len == 0 and r.output.len == 0 and all.len == 0) proof else null;
}


pub fn regionDanishSimpleNoun(mask: u64, title: []const u8, whole_raw: []const u8,
    returned: anytype, prepared: anytype, scope: anytype, src: anytype, dst: anytype,
    root: usize, peer: DanishNounEnd) ?Located
{
    if (!std.mem.eql(u8, src.heading, "da")) return null;
    var all = scope.page_wiki_all_openings;
    var r = openNounRegion(mask, title, whole_raw, returned, prepared, scope, src, dst, root, &all) orelse return null;
    const heading = "===Ennymockle===";
    if (!r.heading(.noun, "{{-noun-}}\n", heading ++ "\n")) return null;
    const child = r.at() - heading.len - 1;
    if (!r.pn()) return null;
    if (std.mem.startsWith(u8, r.raw, " {{c}}")) {
        if (!VerbRole.c.allows(mask) or !r.both(" {{c}}", " ''c''")) return null;
    } else if (!VerbRole.n.allows(mask) or !r.both(" {{n}}", " ''n''")) return null;
    if (!r.both("\n# ", "\n# ") or !danishSimpleLink(&r)) return null;
    // Complete target first: punctuation within [[target]] is not a separator.
    if (std.mem.startsWith(u8, r.raw, ", ")) {
        if (!r.both(", ", ", ") or !danishSimpleLink(&r)) return null;
    }
    const end = r.at();
    if (!peer.matches(&r, whole_raw)) return null;
    return .{ .language = .da, .parent = root, .start = child, .end = child + heading.len,
        .part = .noun, .required_copy_end = end };
}

pub fn regionPluralNoun(mask: u64, title: []const u8, whole_raw: []const u8, returned: anytype, prepared: anytype,
    scope: anytype, src: anytype, dst: anytype, root: usize, next_heading: ?[]const u8) ?Located
{
    return regionPluralNounWithLiteral(mask, title, whole_raw, returned, prepared, scope, src, dst, root, next_heading, null);
}

pub fn regionPluralNounWithLiteral(mask: u64, title: []const u8, whole_raw: []const u8, returned: anytype, prepared: anytype,
    scope: anytype, src: anytype, dst: anytype, root: usize, next_heading: ?[]const u8, literal_end: ?LiteralNounEnd) ?Located
{
    return regionPluralNounAndIrishAdjective(mask, title, whole_raw, returned, prepared, scope, src, dst, root, next_heading, literal_end, null);
}

pub fn regionPluralNounAndIrishAdjective(mask: u64, title: []const u8, whole_raw: []const u8, returned: anytype, prepared: anytype,
    scope: anytype, src: anytype, dst: anytype, root: usize, next_heading: ?[]const u8, literal_end: ?LiteralNounEnd,
    adjective: ?*?Located) ?Located
{
    if (adjective) |out| out.* = null;
    var all = scope.page_wiki_all_openings;
    var r = openNounRegion(mask, title, whole_raw, returned, prepared, scope, src, dst, root, &all) orelse return null;
    const lang = std.meta.stringToEnum(Language, src.heading) orelse return null;
    switch (lang) { .de, .kw, .da, .bg => return null, else => {} }
    // The Latin plural form opens directly with a literal noun head.
    if (lang == .la and !std.mem.startsWith(u8, r.raw, "{{-noun-}}\n'''")) return null;
    const has_etymology = std.mem.startsWith(u8, r.raw, "{{-etym-}}\n");
    var literal_prelude = !has_etymology;
    if (has_etymology) {
        if (!r.heading(.etym,"{{-etym-}}\n","===Bun-Ocklaght===\n") or !copiedContextLine(&r,false)) return null;
    }
    if (std.mem.startsWith(u8,r.raw,"{{-phon-}}\n")) {
        if (!r.heading(.phon, "{{-phon-}}\n", "===Coraaghey===\n")) return null;
        if (literal_end != null) {
            const lf = std.mem.indexOfScalar(u8, r.raw, '\n') orelse return null;
            const line = r.raw[0..lf];
            literal_prelude = literal_prelude and line.len > "* IPA: //".len and
                std.mem.endsWith(u8, line, "/") and cleanLiteralField(line);
        }
        if (!copiedContextLine(&r, true)) return null;
    }
    const heading="===Ennymockle===";
    if (!r.heading(.noun,"{{-noun-}}\n",heading ++ "\n")) return null;
    const child=r.at()-heading.len-1;
    const literal = std.mem.startsWith(u8, r.raw, "'''");
    if (literal and (literal_end == null or !literal_prelude or (lang != .it and lang != .es and lang != .pt and lang != .la))) return null;
    if (!VerbRole.p.allows(mask)) return null;
    if (literal) {
        if (!cleanLiteralField(title) or !r.both("'''", "'''") or !r.both(title, title) or
            !r.both("'''", "'''") or
            (!std.mem.startsWith(u8, r.raw, " {{m}}") and !std.mem.startsWith(u8, r.raw, " {{f}}"))) return null;
    } else if (!r.pn()) return null;
    const masculine = std.mem.startsWith(u8, r.raw, " {{m}}");
    if (masculine) {
        if (!VerbRole.m.allows(mask) or !r.both(" {{m}}"," ''fir.''")) return null;
    } else if (std.mem.startsWith(u8,r.raw," {{f}}")) {
        if (!VerbRole.f.allows(mask) or !r.both(" {{f}}"," ''bwo.''")) return null;
    } else if (std.mem.startsWith(u8, r.raw, " {{fir}}")) {
        if (!VerbRole.fir.allows(mask) or
            !r.both(" {{fir}}", " <span title=\"firrynagh\">''fir.''</span>")) return null;
    }
    const eol=std.mem.indexOfScalar(u8,r.raw,'\n') orelse return null;
    const head = r.raw[0..eol];
    const plural = manxLinkField(head, " ({{p}}: '''[[", "]]''')") orelse {
        const calls = "{{=br=}}\n{{-phon-}}\n";
        if (lang != .br or literal or !masculine or next_heading != null or
            src.source.ptr != whole_raw.ptr or root != regionalBanner(.br).?.len or
            !std.mem.startsWith(u8, src.source, calls)) return null;
        const ipa = src.source[calls.len..];
        const ipa_end = std.mem.indexOfScalar(u8, ipa, '\n') orelse return null;
        if (ipa_end <= "* IPA: //".len or !std.mem.endsWith(u8, ipa[0..ipa_end], "/") or
            !cleanLiteralField(ipa[0..ipa_end])) return null;
        const separator = "]]''', '''[[";
        const split = std.mem.indexOf(u8, head, separator) orelse return null;
        const first = manxLinkField(head[0..split], " ({{p}}: '''[[", "") orelse return null;
        const second = manxLinkField(head[split + separator.len ..], "", "]]''')") orelse return null;
        if (!cleanLiteralField(first) or !cleanLiteralField(second) or
            !r.both(" ({{p}}: '''[[", " (''ylrey'': '''[[") or !r.both(first, first) or
            !r.both(separator, separator) or !r.both(second, second) or !r.both("]]''')", "]]''')")) return null;
        const sense = r.raw;
        const target = manxLinkField(sense, "\n# [[", "]]") orelse return null;
        const page_end: LiteralNounEnd = .page;
        if (!cleanLiteralField(target) or !r.both(sense, sense) or !page_end.matches(&r, whole_raw)) return null;
        return .{ .language = .br, .parent = root, .start = child, .end = child + heading.len,
            .required_copy_end = r.at(), .part = .noun };
    };
    if (!r.both(" ({{p}}: '''[["," (''ylrey'': '''[[") or !r.both(plural,plural) or
        !r.both("]]''')","]]''')")) return null;
    if (literal) {
        if (!cleanLiteralField(plural)) return null;
        if (!std.mem.startsWith(u8, r.raw, "\n# [[")) return null;
        const line_end = std.mem.indexOfScalarPos(u8, r.raw, 1, '\n') orelse r.raw.len;
        const line = r.raw[0..line_end];
        const target = manxLinkField(line, "\n# [[", "]]") orelse return null;
        if (!cleanLiteralField(target) or !r.both(line, line)) return null;
        const end = r.at();
        if (!literal_end.?.matches(&r, whole_raw)) return null;
        return .{ .parent = root, .language = lang, .start = child, .end = child + heading.len,
            .required_copy_end = end, .part = .noun };
    }
    if (!r.senses(false)) return null;
    if (std.mem.startsWith(u8,r.raw,"\n{{-syn-}}\n")) {
        if (!r.both("\n","\n") or !r.heading(.syn,"{{-syn-}}\n","====Co-Cheayllagh====\n")) return null;
        while (true) {
            const lf=std.mem.indexOfScalar(u8,r.raw,'\n') orelse r.raw.len;
            const line=r.raw[0..lf];
            var entry=line;
            if (!consume(&entry,"* ")) return null;
            if (consume(&entry,"''(")) {
                const close=std.mem.indexOf(u8,entry,")'' ") orelse return null;
                if (manxLinkField(entry[0..close],"","")==null) return null;
                entry=entry[close+4..];
            }
            if (manxLinkField(entry,"[[","]]")==null or !r.both(line,line)) return null;
            if (!std.mem.startsWith(u8,r.raw,"\n* ")) break;
            if (!r.both("\n","\n")) return null;
        }
    }
    const end=r.at();
    const raw_end = src.source.len - r.raw.len;
    if (!nounBoundary(&r,next_heading)) return null;
    if (adjective) |out| {
        const authored: []const u8 = src.source;
        if (lang == .ga and next_heading == null and authored.ptr == whole_raw.ptr and
            authored.len == whole_raw.len and dst.source.len == r.page.len - root)
            out.* = irishAdjectiveAfterNoun(&r, whole_raw, raw_end, root, scope.page_wiki_all_openings);
    }
    return .{ .parent=root,.language=lang,.start=child,.end=child+heading.len,.required_copy_end=end,.part=.noun };
}

// The noun cursor has consumed the observed adjective fence. Its own proof
// ends at the first sense. Continue that same cursor to prove the sibling.
fn irishAdjectiveAfterNoun(r: *VerbRegion, raw: []const u8, noun_raw_end: usize, root: usize, openings: []const usize) ?Located {
    const label = "===Marennym===";
    if (root != "__NOEDITSECTION__[[Ronney:Yernish]]\n".len or openings.len != 3 or
        !std.mem.startsWith(u8, raw, "{{=ga=}}\n{{-noun-}}\n{{pn}} {{fir}} ({{p}}: '''[[") or
        !std.mem.startsWith(u8, raw[noun_raw_end..], "\n{{-adj-}}\n")) return null;
    const first = std.mem.indexOf(u8, raw[0..noun_raw_end], "\n# ") orelse return null;
    _ = manxLinkField(raw[first..noun_raw_end], "\n# [[", "]]") orelse return null;
    const child = openings[2];
    if (r.at() != child + label.len + 1 or r.all.*.len != 0 or !r.pn() or
        !r.both("\n# ", "\n# ") or !danishSimpleLink(r) or r.raw.len != 0 or r.output.len != 0 or r.at() != r.page.len) return null;
    return .{ .parent = root, .language = .ga, .start = child, .end = child + label.len,
        .requires_whole_owner = true, .required_copy_end = r.at(), .part = .adjective };
}

// The following H4 belongs to the pronoun only when both sides describe the
// same two-column translation table. Its links remain outside the definition.
fn pronounTranslations(r: *VerbRegion) bool {
    if (!r.both("\n", "\n") or !r.heading(.pronoun_table, "{{-trans-}}\n", "====Çhyndaaghyn====\n") or
        !r.both("{{(}}\n", "{| border=\"0\" width=\"100%\" class=\"translations\"\n|-\n" ++
            "| bgcolor=\"#FFFFE0\" valign=\"top\" width=\"48%\" |\n\n")) return false;
    const languages = [_][2][]const u8{
        .{ "en", "Baarle" }, .{ "fr", "Frangish" }, .{ "gd", "Gaelg Albinagh" },
        .{ "ga", "Yernish" }, .{ "pl", "Polynnish" },
    };
    for (languages, 0..) |lang, i| {
        if (i == 2 and !r.both("{{-}}\n", "| width=1% |\n|bgcolor=\"#FFFFE0\" valign=top width=48%|\n\n")) return false;
        if (!r.both("* {{", "* ") or !r.both(lang[0], lang[1]) or !r.both("}}: ", ": ")) return false;
        const end = std.mem.indexOfScalar(u8, r.raw, '\n') orelse return false;
        const line = r.raw[0..end];
        var terms = std.mem.splitSequence(u8, line, ", ");
        while (terms.next()) |term| {
            if (manxLinkField(term, "[[", "]]") == null) return false;
        }
        if (!r.both(line, line) or !r.both("\n", "\n")) return false;
    }
    return r.both("{{)}}", "|}");
}

// The caller supplies aligned, unique raw and returned language regions.
// A literal heading or an expansion borrowed from a peer cannot supply the role.
pub fn regionPronoun(mask: u64, title: []const u8, whole_raw: []const u8, returned: anytype, prepared: anytype,
    scope: anytype, src: anytype, dst: anytype, root: usize, next_heading: ?[]const u8) ?Located
{
    if (!observedPage(returned, prepared, scope) or manxLinkField(title, "", "") == null) return null;
    const role = std.meta.stringToEnum(VerbRole, src.heading) orelse return null;
    const lang: Language = switch (role) { .en => .en, .gv => .gv, else => return null };
    if (!role.allows(mask) or !std.mem.eql(u8, dst.heading, lang.label())) return null;
    const page = prepared.bytes;
    if (!within(whole_raw, src.source) or !within(page, dst.source) or root > page.len or dst.source.ptr != page[root..].ptr) return null;
    const prefix = if (lang == .en) "__NOEDITSECTION__[[Category:Baarle]]\n" else "__NOEDITSECTION__[[Ronney:Gaelg]]\n";
    if (!std.mem.endsWith(u8, page[0..root], prefix)) return null;
    if (root > prefix.len and page[root - prefix.len - 1] != '\n') return null;
    var all = scope.page_wiki_all_openings;
    while (all.len != 0 and all[0] < root) all = all[1..];
    var r = VerbRegion{ .raw = src.source, .output = dst.source, .page = page, .all = &all, .roles = mask, .title = title };
    if (!r.opening() or !r.both("{{=", "==") or !r.both(@tagName(lang), lang.label()) or !r.both("=}}\n", "==\n")) return null;
    const label = "===Far-Ennym===";
    if (!r.heading(.pronoun, "{{-pron-}}\n", label ++ "\n")) return null;
    const child = r.at() - label.len - 1;
    if (!r.pn() or !r.both("\n# ", "\n# ")) return null;
    if (lang == .en) {
        if (!VerbRole.gv_name.allows(mask) or !r.both("[[", "[[") or !r.both(title, title) or
            !r.both("#{{gv}}|", "#Gaelg|") or !r.both(title, title) or !r.both("]], ", "]], ")) return null;
        const end = std.mem.indexOfScalar(u8, r.raw, '\n') orelse r.raw.len;
        const link = r.raw[0..end];
        if (manxLinkField(link, "[[", "]]") == null or !r.both(link, link)) return null;
    } else {
        if (!r.both("…", "…")) return null;
        if (std.mem.startsWith(u8, r.raw, "\n{{-trans-}}\n") and !pronounTranslations(&r)) return null;
    }
    const end = r.at();
    if (r.raw.len != 0 and !std.mem.eql(u8, r.raw, "\n\n")) return null;
    if (!nounBoundary(&r, next_heading)) return null;
    if (all.len != 0 and all[0] < root + dst.source.len) return null;
    return .{ .parent = root, .language = lang, .start = child, .end = child + label.len, .required_copy_end = end, .part = .pronoun };
}

fn within(page: []const u8, slice: []const u8) bool {
    if (@intFromPtr(slice.ptr) < @intFromPtr(page.ptr)) return false;
    const pos=@intFromPtr(slice.ptr)-@intFromPtr(page.ptr);
    return pos<=page.len and slice.len<=page.len-pos;
}

fn copiedContextLine(r: *VerbRegion, ipa: bool) bool {
    const lf=std.mem.indexOfScalar(u8,r.raw,'\n') orelse return false;
    const line=r.raw[0..lf];
    if (ipa) {
        if (!std.mem.startsWith(u8,line,"* IPA: /") or std.mem.indexOfAny(u8,line,"[]")!=null) return false;
    } else if (!std.mem.startsWith(u8,line,"* ") and !std.mem.startsWith(u8,line,"[[")) return false;
    if (std.mem.indexOfAny(u8,line,"{}<>\r=")!=null) return false;
    return r.both(line,line) and r.both("\n","\n");
}

fn nounBoundary(r: *VerbRegion,next_heading: ?[]const u8) bool {
    if (r.raw.len==0) return next_heading==null and r.output.len==0;
    if (std.mem.eql(u8,r.raw,"\n\n")) {
        const label=next_heading orelse return false;
        if (!consume(&r.output,"\n\n__NOEDITSECTION__[[")) return false;
        if (consume(&r.output,"Ronney:Galeeshish|*]][[Ronney:"))
            return std.mem.eql(u8,label,"Galeeshish") and std.mem.eql(u8,r.output,"Galeeshish]]\n");
        if (!consume(&r.output,"Category:") and !consume(&r.output,"Ronney:")) return false;
        return consume(&r.output,label) and std.mem.eql(u8,r.output,"]]\n");
    }
    if (!r.both("\n","\n")) return false;
    if (std.mem.startsWith(u8,r.raw,"{{-verb-}}\n"))
        return r.heading(.verb,"{{-verb-}}\n","===Breear===\n");
    // The following observed adjective opens a sibling of this noun. The
    // noun's required copy ends before the sibling, even for identical senses.
    if (std.mem.startsWith(u8, r.raw, "{{-adj-}}\n")) {
        return r.both("{{-adj-}}\n", "__NOEDITSECTION__\n") and
            r.opening() and consume(&r.output, "===Marennym===\n");
    }
    const lf=std.mem.indexOfScalar(u8,r.raw,'\n') orelse return false;
    const line=r.raw[0..lf];
    if (!std.mem.startsWith(u8,line,"=== ") or !std.mem.endsWith(u8,line," ===") or line.len<=8 or
        std.mem.indexOfAny(u8,line[4..line.len-4],"=[]{}<>|\r")!=null) return false;
    return r.opening() and r.both(line,line) and r.both("\n","\n");
}

pub fn addRegionalNouns(a: std.mem.Allocator, prior: []const Located, nouns: []const Located) ![]const Located {
    if (nouns.len==0) return prior;
    var entries: std.ArrayList(Located)=.empty;
    defer entries.deinit(a);
    try entries.appendSlice(a,prior);
    for (nouns) |noun| {
        for (prior) |existing| {
            if (existing.start==noun.start and existing.part!=null) break;
        } else try entries.append(a,noun);
    }
    std.mem.sort(Located,entries.items,{},struct {
        fn earlier(_:void,x:Located,y:Located) bool {return x.start<y.start;}
    }.earlier);
    return entries.toOwnedSlice(a);
}

pub const ZazaNounForm = enum { bare, masculine, masculine_plural, feminine_plural_phonetic };

pub const ZazaNoun = struct {
    form: ZazaNounForm,
    plural: ?[]const u8 = null,
    sense: []const u8,

    pub fn parse(raw: []const u8) ?ZazaNoun {
        var rest = raw;
        if (!consume(&rest, "{{=zza=}}\n")) return null;
        const phonetic = consume(&rest, "{{-phon-}}\n* IPA: /o/\n");
        if (!consume(&rest, "{{-noun-}}\n")) return null;
        const lf = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
        const head = rest[0..lf];
        rest = rest[lf + 1 ..];
        var plural: ?[]const u8 = null;
        const form: ZazaNounForm = if (phonetic) form: {
            plural = manxLinkField(head, "{{pn}} {{f}} ({{p}}: '''[[", "]]''')") orelse return null;
            break :form .feminine_plural_phonetic;
        } else if (std.mem.eql(u8, head, "{{pn}}")) .bare
        else if (std.mem.eql(u8, head, "{{pn}} {{m}}")) form: {
            if (!consume(&rest, "\n")) return null;
            break :form .masculine;
        } else form: {
            plural = manxLinkField(head, "{{pn}} {{m}} ({{p}}: '''[[", "]]''')") orelse return null;
            break :form .masculine_plural;
        };
        _ = manxLinkField(rest, "# [[", "]]") orelse return null;
        return .{ .form = form, .plural = plural, .sense = rest };
    }

    pub fn observe(self: ZazaNoun, a: std.mem.Allocator, title: []const u8, returned: anytype,
        prepared: anytype, observation: anytype) ![]const Located
    {
        if (!observedPage(returned, prepared, observation) or manxLinkField(title, "", "") == null) return &.{};
        const category = "__NOEDITSECTION__[[Category:Zazaki]]\n";
        const root = "==Zazaki==";
        const control = "\n__NOEDITSECTION__\n";
        const noun = "===Ennymockle===";
        const page = prepared.bytes;
        var rest = page;
        if (!consume(&rest, category ++ root ++ control)) return &.{};
        const first_child = page.len - rest.len;
        const phonetic = self.form == .feminine_plural_phonetic;
        if (phonetic and !consume(&rest, "===Coraaghey===\n* IPA: /o/" ++ control)) return &.{};
        const child = page.len - rest.len;
        if (!consume(&rest, noun ++ "\n'''") or !consume(&rest, title) or !consume(&rest, "'''")) return &.{};
        switch (self.form) {
            .bare => {},
            .masculine, .masculine_plural => if (!consume(&rest, " ''fir.''")) return &.{},
            .feminine_plural_phonetic => if (!consume(&rest, " ''bwo.''")) return &.{},
        }
        if (self.plural) |plural| {
            if (!consume(&rest, " (''ylrey'': '''[[") or !consume(&rest, plural) or !consume(&rest, "]]''')")) return &.{};
        }
        if (self.form == .masculine and !consume(&rest, "\n")) return &.{};
        const openings: []const usize = if (phonetic) &.{ category.len, first_child, child } else &.{ category.len, child };
        if (!consume(&rest, "\n") or !std.mem.eql(u8, rest, self.sense) or
            !std.mem.eql(usize, observation.page_wiki_openings, &.{category.len}) or
            !std.mem.eql(usize, observation.page_wiki_all_openings, openings)) return &.{};
        return a.dupe(Located, &.{.{
            .language = .zza, .part = .noun, .parent = category.len,
            .start = child, .end = child + noun.len, .required_copy_end = page.len,
        }});
    }
};

test "Manx Zaza dated declarations refuse detached observations and partial noun copies" {
    const raw = "{{=zza=}}\n{{-noun-}}\n{{pn}}\n# [[ooyl]]";
    const page = "__NOEDITSECTION__[[Category:Zazaki]]\n==Zazaki==\n__NOEDITSECTION__\n===Ennymockle===\n'''sa'''\n# [[ooyl]]";
    const noun = ZazaNoun.parse(raw).?;
    const Text = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "", generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8, page_wiki_scope_complete: bool = true,
        page_wiki_openings: []const usize, page_wiki_all_openings: []const usize,
    };
    const a = std.testing.allocator;
    const parent = std.mem.indexOf(u8, page, "==Zazaki==").?;
    const child = std.mem.indexOf(u8, page, "===Ennymockle===").?;
    const good = Text{ .bytes = page };
    const scope = Scope{ .page_html_source = page, .page_wiki_openings = &.{parent}, .page_wiki_all_openings = &.{ parent, child } };
    const proof = try noun.observe(a, "sa", good, good, scope);
    defer a.free(proof);
    try std.testing.expectEqual(@as(usize, 1), proof.len);
    for ([_]Text{
        .{ .bytes = page, .ranges = "x" }, .{ .bytes = page, .literal_curly_ranges = "x" },
        .{ .bytes = page, .generated_links = "x" }, .{ .bytes = page, .generated_source = page },
        .{ .bytes = page, .lost_missing_range = true }, .{ .bytes = page, .unknown = true },
    }) |tainted| {
        try std.testing.expect((try noun.observe(a, "sa", tainted, good, scope)).len == 0);
        try std.testing.expect((try noun.observe(a, "sa", good, tainted, scope)).len == 0);
    }
    const detached = try a.dupe(u8, page);
    defer a.free(detached);
    var foreign = scope;
    foreign.page_html_source = detached;
    try std.testing.expect((try noun.observe(a, "sa", good, good, foreign)).len == 0);
    var partial = scope;
    partial.page_wiki_all_openings = &.{child};
    try std.testing.expect((try noun.observe(a, "sa", good, good, partial)).len == 0);
    partial = scope;
    partial.page_wiki_scope_complete = false;
    try std.testing.expect((try noun.observe(a, "sa", good, good, partial)).len == 0);
    const Copy = struct { page_start: usize, owner_start: usize, len: usize };
    var copies = [_]Copy{.{ .page_start = parent, .owner_start = 0, .len = page.len - parent }};
    const local = Text{ .bytes = page[parent..] };
    const owned = try project(a, proof, "zza", "Zaza", page, local, &copies);
    defer a.free(owned);
    try std.testing.expectEqual(@as(usize, 1), owned.len);
    try std.testing.expect((try project(a, proof, "diq", "Dimli", page, local, &copies)).len == 0);
    copies[0].len -= 1;
    try std.testing.expect((try project(a, proof, "zza", "Zaza", page, local, &copies)).len == 0);
}

pub const tamil_noun_calls = "{{=ta=}}\n{{-noun-}}\n";

pub fn observeTamilNoun(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!std.mem.startsWith(u8, raw, tamil_noun_calls)) return &.{};
    return observeTamilNounBody(a, title, raw[tamil_noun_calls.len..], returned, prepared, observed);
}

// The declaration loader has authenticated the first physical call and its target.
// Keep the rest of the authored article in its original byte domain.
pub fn observeRedirectNoun(a: std.mem.Allocator, title: []const u8, declaration: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (manxLinkField(title, "", "") == null) return &.{};
    const lf = std.mem.indexOfScalar(u8, raw, '\n') orelse return &.{};
    var rest = raw[lf..];
    if (!consume(&rest, "\n{{-noun-}}\n")) return &.{};
    if (std.mem.eql(u8, declaration, "{{=ta=}}")) return observeTamilNounBody(a, title, rest, returned, prepared, observed);
    if (!std.mem.eql(u8, declaration, "{{=en=}}") or !consume(&rest, "{{pn}}\n") or
        manxLinkField(rest, "# [[", "]]") == null) return &.{};
    return observeLinkedNounGloss(.en, a, title, rest, returned, prepared, observed);
}

fn observeTamilNounBody(a: std.mem.Allocator, title: []const u8, body: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or manxLinkField(title, "", "") == null) return &.{};
    var lines = std.mem.splitScalar(u8, body, '\n');
    const plural = manxLinkField(lines.next() orelse return &.{}, "{{pn}} ({{p}}: '''[[", "]]''')") orelse return &.{};
    const sense = lines.next() orelse return &.{};
    if (manxLinkField(sense, "# [[", "]]") == null or lines.next() != null) return &.{};

    const page = prepared.bytes;
    var rest = page;
    if (!consume(&rest, "__NOEDITSECTION__[[Ronney:Tamilish]]\n")) return &.{};
    const parent = page.len - rest.len;
    const root = "==Tamilish==";
    if (!consume(&rest, root ++ "\n__NOEDITSECTION__\n")) return &.{};
    const child = page.len - rest.len;
    const noun = "===Ennymockle===";
    if (!consume(&rest, noun ++ "\n'''") or !consume(&rest, title) or
        !consume(&rest, "''' (''ylrey'': '''[[") or !consume(&rest, plural) or
        !consume(&rest, "]]''')\n") or !std.mem.eql(u8, rest, sense) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{parent}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ parent, child })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .ta, .parent = parent, .start = parent, .end = parent + root.len, .part = null },
        .{ .language = .ta, .parent = parent, .start = child, .end = child + noun.len, .part = .noun },
    });
}

pub fn iberianNounLanguage(raw: []const u8) ?Language {
    if (std.mem.startsWith(u8, raw, "{{=es=}}\n{{-noun-}}\n")) return .es;
    if (std.mem.startsWith(u8, raw, "{{=pt=}}\n{{-noun-}}\n")) return .pt;
    return null;
}

// A masculine noun with one linked plural, one two-link gloss and one linked synonym.
// All three headings and the complete inflection and link text must survive expansion.
pub fn observeIberianNoun(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    const lang = iberianNounLanguage(raw) orelse return &.{};
    if (!observedPage(returned, prepared, observed) or manxLinkField(title, "", "") == null) return &.{};
    var lines = std.mem.splitScalar(u8, raw, '\n');
    _ = lines.next(); // declaration and noun call matched by iberianNounLanguage
    _ = lines.next();
    const plural = manxLinkField(lines.next() orelse return &.{},
        "{{pn}} {{m}} ({{p}}: '''[[", "]]''')") orelse return &.{};
    const sense = lines.next() orelse return &.{};
    if (!std.mem.startsWith(u8, sense, "# ")) return &.{};
    var alternatives = std.mem.splitSequence(u8, sense[2..], ", ");
    if (manxLinkField(alternatives.first(), "[[", "]]") == null or
        manxLinkField(alternatives.next() orelse return &.{}, "[[", "]]") == null or
        alternatives.next() != null or !std.mem.eql(u8, lines.next() orelse return &.{}, "{{-syn-}}")) return &.{};
    const synonym = lines.next() orelse return &.{};
    if (manxLinkField(synonym, "* [[", "]]") == null or lines.next() != null) return &.{};

    const page = prepared.bytes;
    var out = page;
    if (!consume(&out, "__NOEDITSECTION__[[Ronney:") or !consume(&out, lang.label()) or !consume(&out, "]]\n")) return &.{};
    const root = page.len - out.len;
    if (!consume(&out, "==") or !consume(&out, lang.label()) or !consume(&out, "==\n__NOEDITSECTION__\n")) return &.{};
    const noun = page.len - out.len;
    const heading = "===Ennymockle===";
    if (!consume(&out, heading ++ "\n'''") or !consume(&out, title) or
        !consume(&out, "''' ''fir.'' (''ylrey'': '''[[") or !consume(&out, plural) or
        !consume(&out, "]]''')\n") or !consume(&out, sense) or !consume(&out, "\n__NOEDITSECTION__\n")) return &.{};
    const related = page.len - out.len;
    if (!consume(&out, "====Co-Cheayllagh====\n") or !std.mem.eql(u8, out, synonym) or
        !std.mem.eql(usize, observed.page_wiki_openings, &.{root}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ root, noun, related })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = lang, .parent = root, .start = root, .end = root + 4 + lang.label().len, .part = null },
        .{ .language = lang, .parent = root, .start = noun, .end = noun + heading.len, .part = .noun },
    });
}

pub const latin_preposition_calls = "{{=la=}}\n{{-prep-}}\n{{pn}}\n";

// The ordinary splitter must have found the authored banner as a separate, final
// language region. The renderer must have found the corresponding root and POS
// in the complete reply. Only the Latin owner receives the resulting offsets.
pub fn observeLatinPreposition(a: std.mem.Allocator, title: []const u8, original: []const u8,
    authored_sections: anytype, returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or authored_sections.len < 2) return &.{};
    const last = authored_sections[authored_sections.len - 1];
    if (!std.mem.eql(u8, last.heading, "la") or !std.mem.startsWith(u8, last.source, latin_preposition_calls) or
        last.source.len >= original.len or last.source.ptr != original[original.len - last.source.len ..].ptr or
        std.mem.count(u8, original, "{{=la=}}") != 1 or std.mem.count(u8, original, "{{-prep-}}") != 1 or
        !@import("language_source.zig").outsideNestedOrOpaque(original, original.len - last.source.len)) return &.{};

    const category = "__NOEDITSECTION__[[Ronney:Ladjyn]]\n";
    const root = "==Ladjyn==";
    const control = "\n__NOEDITSECTION__\n";
    const child = "===Roie-Ockle===";
    const opening = category ++ root ++ control ++ child ++ "\n";
    const page = prepared.bytes;
    const at = std.mem.indexOf(u8, page, opening) orelse return &.{};
    if (at == 0 or page[at - 1] != '\n' or std.mem.indexOf(u8, page[at + opening.len ..], opening) != null) return &.{};
    const parent = at + category.len;
    const pos = parent + root.len + control.len;
    const roots = observed.page_wiki_openings;
    const all = observed.page_wiki_all_openings;
    if (roots.len != authored_sections.len or roots[roots.len - 1] != parent or all.len < 2 or
        !std.mem.eql(usize, all[all.len - 2 ..], &.{ parent, pos })) return &.{};

    var body = page[at + opening.len ..];
    if (!consume(&body, "'''") or !consume(&body, title) or !consume(&body, "'''\n")) return &.{};
    const glosses = last.source[latin_preposition_calls.len..];
    if (!std.mem.eql(u8, glosses, body)) return &.{};
    var definitions = std.mem.splitScalar(u8, glosses, '\n');
    while (definitions.next()) |line| {
        if (line.len <= 2 or !std.mem.startsWith(u8, line, "# ") or
            std.mem.indexOfAny(u8, line, "{}<>\r") != null) return &.{};
    }
    return try a.dupe(Located, &.{
        .{ .language = .la, .parent = parent, .start = parent, .end = parent + root.len, .part = null },
        .{ .language = .la, .parent = parent, .start = pos, .end = pos + child.len, .part = .preposition },
    });
}

// pn, m, f and p are the only headword-line calls in this indexed provider set.
// Prove every intervening literal byte as well as the expanded page title.
fn matchesFrenchHeadword(title: []const u8, authored: []const u8, rendered: []const u8) bool {
    var raw = authored;
    var out = rendered;
    if (!consume(&raw, "{{pn}}") or !consume(&out, "'''") or
        !consume(&out, title) or !consume(&out, "'''")) return false;
    while (raw.len != 0) {
        const n = std.mem.indexOfAny(u8, raw, "{}<>") orelse raw.len;
        if (!consume(&out, raw[0..n])) return false;
        raw = raw[n..];
        if (raw.len == 0) break;
        const value = if (consume(&raw, "{{m}}")) "''fir.''" else if (consume(&raw, "{{f}}")) "''bwo.''"
            else if (consume(&raw, "{{p}}")) "''ylrey''" else return false;
        if (!consume(&out, value)) return false;
    }
    return out.len == 0;
}

// DEFAULTSORT emits no article text. Require a literal final key and both empty
// output lines before treating the preceding authenticated definitions as complete.
fn isLiteralDefaultSort(line: []const u8) bool {
    const prefix = "{{DEFAULTSORT:";
    if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, "}}") or
        line.len <= prefix.len + 2) return false;
    for (line[prefix.len .. line.len - 2]) |byte| {
        if (!std.ascii.isLower(byte)) return false;
    }
    return true;
}

pub const literal_french_pronunciation = "==Frangish==\n\n===Coraaghey===\n";

// These labels are written in the article. The caller supplies the dated French
// provider vocabulary; no template call or general language alias is inferred.
pub fn observeLiteralFrenchNoun(a: std.mem.Allocator, title: []const u8, original: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    const page = prepared.bytes;
    if (!observedPage(returned, prepared, observed) or !std.mem.eql(u8, original, page) or
        !std.mem.startsWith(u8, page, literal_french_pronunciation) or
        std.mem.indexOfAny(u8, page, "{}<>\r") != null) return &.{};
    var lines = std.mem.splitScalar(u8, page[literal_french_pronunciation.len..], '\n');
    const ipa = lines.next() orelse return &.{};
    if (!std.mem.startsWith(u8, ipa, "* IPA: /") or !std.mem.endsWith(u8, ipa, "/") or
        ipa.len <= "* IPA: //".len or (lines.next() orelse return &.{}).len != 0) return &.{};
    const noun = lines.next() orelse return &.{};
    if (!headingAt(noun, 3, Part.noun.label())) return &.{};
    var headword = lines.next() orelse return &.{};
    if (title.len == 0 or !consume(&headword, "'''") or !consume(&headword, title) or
        !consume(&headword, "''' ") or headword.len == 0) return &.{};
    var senses: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "# ") or std.mem.trim(u8, line[2..], " \t").len == 0) return &.{};
        senses += 1;
    }
    const pos = @intFromPtr(noun.ptr) - @intFromPtr(page.ptr);
    const root = "==Frangish==";
    if (senses == 0 or !std.mem.eql(usize, observed.page_wiki_openings, &.{0}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{ 0, root.len + 2, pos })) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .fr, .parent = 0, .start = 0, .end = root.len, .part = null },
        .{ .language = .fr, .parent = 0, .start = pos, .end = pos + noun.len, .part = .noun, .copy_through_body = true },
    });
}

pub fn observeFrenchPronunciationEntry(a: std.mem.Allocator, title: []const u8, original: []const u8, returned: anytype,
    prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed)) return &.{};
    const text = prepared.bytes;
    var raw = std.mem.splitScalar(u8, original, '\n');
    var expanded = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, raw.next() orelse return &.{}, "{{=fr=}}") or
        !std.mem.eql(u8, raw.next() orelse return &.{}, "{{-phon-}}") or
        !std.mem.eql(u8, expanded.next() orelse return &.{}, "__NOEDITSECTION__[[Category:Frangish]]")) return &.{};
    const parent = expanded.next() orelse return &.{};
    if (!headingAt(parent, 2, Language.fr.label()) or
        !std.mem.eql(u8, expanded.next() orelse return &.{}, "__NOEDITSECTION__")) return &.{};
    const pronunciation = expanded.next() orelse return &.{};
    if (!headingAt(pronunciation, 3, "Coraaghey")) return &.{};
    const ipa = raw.next() orelse return &.{};
    if (!std.mem.startsWith(u8, ipa, "* IPA: ") or std.mem.indexOfAny(u8, ipa, "{}<>") != null or
        !std.mem.eql(u8, ipa, expanded.next() orelse return &.{})) return &.{};
    const call = raw.next() orelse return &.{};
    const part: Part = if (std.mem.eql(u8, call, "{{-noun-}}")) .noun
        else if (std.mem.eql(u8, call, "{{-verb-}}")) .verb else return &.{};
    if (!std.mem.eql(u8, expanded.next() orelse return &.{}, "__NOEDITSECTION__")) return &.{};
    const lexical = expanded.next() orelse return &.{};
    if (!headingAt(lexical, 3, part.label()) or
        !matchesFrenchHeadword(title, raw.next() orelse return &.{}, expanded.next() orelse return &.{})) return &.{};
    var senses: usize = 0;
    while (raw.next()) |line| {
        if (line.len == 0) {
            if (part != .noun or senses == 0 or !isLiteralDefaultSort(raw.next() orelse return &.{}) or
                raw.next() != null or (expanded.next() orelse return &.{}).len != 0 or
                (expanded.next() orelse return &.{}).len != 0) return &.{};
            break;
        }
        if (line.len <= 2 or !std.mem.startsWith(u8, line, "# ") or std.mem.indexOfAny(u8, line, "{}<>") != null or
            !std.mem.eql(u8, line, expanded.next() orelse return &.{})) return &.{};
        senses += 1;
    }
    const base = @intFromPtr(text.ptr);
    const root_at = @intFromPtr(parent.ptr) - base;
    const phon_at = @intFromPtr(pronunciation.ptr) - base;
    const child_at = @intFromPtr(lexical.ptr) - base;
    if (senses == 0 or expanded.next() != null or !std.mem.eql(usize, observed.page_wiki_openings, &.{root_at}) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &.{root_at, phon_at, child_at})) return &.{};
    return try a.dupe(Located, &.{
        .{ .language = .fr, .parent = root_at, .start = root_at, .end = root_at + parent.len, .part = null },
        .{ .language = .fr, .parent = root_at, .start = child_at, .end = child_at + lexical.len, .part = part },
    });
}

// Bind both independent owners before returning any role. Identical translations in
// adjacent sections are common. Only the heading's original page position identifies it.
pub fn observePairedNouns(a: std.mem.Allocator, title: []const u8, original: []const u8, returned: anytype,
    prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed)) return &.{};
    const page = prepared.bytes;
    var raw = std.mem.splitScalar(u8, original, '\n');
    var expanded = std.mem.splitScalar(u8, page, '\n');
    var locations: [4]Located = undefined;
    var roots: [2]usize = undefined;
    var openings: [4]usize = undefined;
    for ([_]Language{ .id, .ms }, 0..) |lang, i| {
        if (i != 0 and ((raw.next() orelse return &.{}).len != 0 or
            (expanded.next() orelse return &.{}).len != 0)) return &.{};
        if (declared(raw.next() orelse return &.{}) != lang or
            !std.mem.eql(u8, raw.next() orelse return &.{}, "{{-noun-}}") or
            !std.mem.eql(u8, raw.next() orelse return &.{}, "{{pn}}")) return &.{};
        const prefix = if (lang == .id) "__NOEDITSECTION__[[Category:Indoneeshish]]" else "__NOEDITSECTION__[[Category:Malayish]]";
        if (!std.mem.eql(u8, expanded.next() orelse return &.{}, prefix)) return &.{};
        const parent = expanded.next() orelse return &.{};
        if (!headingAt(parent, 2, lang.label()) or
            !std.mem.eql(u8, expanded.next() orelse return &.{}, "__NOEDITSECTION__")) return &.{};
        const child = expanded.next() orelse return &.{};
        var word = expanded.next() orelse return &.{};
        if (!headingAt(child, 3, Part.noun.label()) or !consume(&word, "'''") or
            !consume(&word, title) or !std.mem.eql(u8, word, "'''")) return &.{};
        const definition = raw.next() orelse return &.{};
        if (definition.len <= 2 or !std.mem.startsWith(u8, definition, "# ") or
            std.mem.indexOfAny(u8, definition, "{}<>") != null or
            !std.mem.eql(u8, definition, expanded.next() orelse return &.{})) return &.{};
        const root = @intFromPtr(parent.ptr) - @intFromPtr(page.ptr);
        const noun = @intFromPtr(child.ptr) - @intFromPtr(page.ptr);
        roots[i] = root;
        openings[2*i] = root;
        openings[2*i+1] = noun;
        locations[2*i] = .{ .language=lang, .parent=root, .start=root, .end=root+parent.len, .part=null };
        locations[2*i+1] = .{ .language=lang, .parent=root, .start=noun, .end=noun+child.len, .part=.noun };
    }
    if (raw.next() != null or expanded.next() != null or
        !std.mem.eql(usize, observed.page_wiki_openings, &roots) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &openings)) return &.{};
    return try a.dupe(Located, &locations);
}

// Compare the original calls with the ordinary Worker's lines and the renderer's
// root opening offsets. Unrecognized templates, extra headings, and transformed
// literal lines leave the normal classification path in charge.
pub fn observe(a: std.mem.Allocator, raw: []const u8, returned: anytype, prepared: anytype, observed: anytype) ![]const Located {
    const text = prepared.bytes;
    if (!observedPage(returned, prepared, observed)) return &.{};
    var original = std.mem.splitScalar(u8, raw, '\n');
    var expanded = std.mem.splitScalar(u8, text, '\n');
    var seen: std.EnumSet(Language) = .empty;
    var children: std.ArrayList(Located) = .empty;
    defer children.deinit(a);
    var language: ?Language = null;
    var parent: usize = 0;
    var heading_count: usize = 0;
    while (original.next()) |line| {
        const first = expanded.next() orelse return &.{};
        const decl = declared(line);
        const role: ?Heading = for (headings) |h| {
            if (std.mem.eql(u8, line, h.call)) break h;
        } else null;
        if (decl != null or role != null) {
            const output = expanded.next() orelse return &.{};
            const at = @intFromPtr(output.ptr) - @intFromPtr(text.ptr);
            if (heading_count == observed.page_wiki_all_openings.len or observed.page_wiki_all_openings[heading_count] != at) return &.{};
            heading_count += 1;
            if (decl) |lang| {
                const prefix = switch (lang) {
                    .eu, .fr, .id, .ms, .vi, .la, .eo, .de, .es, .pt, .ta, .gd, .pl, .ca, .gl, .it, .nl, .kw, .zza, .af, .br, .cs, .ga, .sk, .mul, .gv, .da, .bg => return &.{}, // These declarations have separate indexed provider proofs.
                    .en => "__NOEDITSECTION__[[Category:Baarle]]",
                    .cy => "__NOEDITSECTION__[[Category:Bretnish]]",
                    .ku => "__NOEDITSECTION__[[Ronney:Kurdish]]",
                };
                if (seen.contains(lang) or !std.mem.eql(u8, first, prefix) or !headingAt(output, 2, lang.label())) return &.{};
                if (seen.count() >= observed.page_wiki_openings.len or observed.page_wiki_openings[seen.count()] != at) return &.{};
                seen.insert(lang);
                language = lang;
                parent = at;
                try children.append(a, .{ .language = lang, .parent = at, .start = at, .end = at + output.len, .part = null });
            } else {
                const lang = language orelse return &.{};
                if (!std.mem.eql(u8, first, "__NOEDITSECTION__") or !headingAt(output, role.?.level, role.?.title)) return &.{};
                if (role.?.part) |part| try children.append(a, .{ .language = lang, .parent = parent, .start = at, .end = at + output.len, .part = part });
            }
        } else {
            if (language == null) return &.{};
            // These indexed headword providers emit a single nonheading line.
            // Their rendered content passes through the normal Writer unchanged.
            if (std.mem.eql(u8, line, "{{pn}}") or std.mem.eql(u8, line, "{{pn}} {{f}} {{-cyregpl-}}")) {
                if (!std.mem.startsWith(u8, first, "'''") or std.mem.indexOfAny(u8, first, "{}<>") != null) return &.{};
            } else if (!std.mem.eql(u8, line, first) or std.mem.indexOfAny(u8, line, "{}<>") != null or
                !(line.len == 0 or std.mem.startsWith(u8, line, "# ") or std.mem.startsWith(u8, line, "* IPA: "))) return &.{};
        }
    }
    if (expanded.next() != null or heading_count != observed.page_wiki_all_openings.len or seen.count() != observed.page_wiki_openings.len) return &.{};
    return try children.toOwnedSlice(a);
}

// Prefaced German entries acquire lexical ownership only in the record that
// retained their introductory link. The ordinary caller copies the prefix and H2 separately.
fn entireOwnerCopy(page: []const u8, local: []const u8, ranges: anytype) bool {
    if (!std.mem.eql(u8, page, local)) return false;
    var at: usize = 0;
    for (ranges) |range| {
        if (range.page_start != at or range.owner_start != at or range.len == 0 or
            range.len > page.len - at) return false;
        at += range.len;
    }
    return at == page.len;
}

// Both heading offsets must come from one unchanged copy of the already
// selected owner. An identically spelled later H2 cannot supply this parent.
pub fn project(a: std.mem.Allocator, headings_found: []const Located, owner_code: []const u8, owner_name: []const u8,
    page: []const u8, local: anytype, ranges: anytype) ![]const Owned
{
    if (!ordinary(local)) return &.{};
    var result: std.ArrayList(Owned) = .empty;
    defer result.deinit(a);
    for (headings_found) |h| {
        const part = h.part orelse continue;
        if (h.requires_whole_owner and !entireOwnerCopy(page, local.bytes, ranges)) continue;
        if (!std.mem.eql(u8, @tagName(h.language), owner_code) or !std.mem.eql(u8, h.language.name(), owner_name)) continue;
        // The compound noun proof includes the etymology body and numbered sense.
        // Carry it only if that complete interval survives in one owner fragment.
        const copy_end = if (h.required_copy_end) |until| bound: {
            if (h.parent >= h.start or h.start >= h.end or h.end > until or until > page.len) return &.{};
            break :bound until;
        } else if (h.etymology_start) |origin| blk: {
            if (h.parent >= origin or origin >= h.start or h.start > h.end or h.end > page.len or
                !std.mem.startsWith(u8, page[origin..h.start], "===Bun-Ocklaght===\n")) return &.{};
            break :blk page.len;
        } else if (h.copy_through_body or (h.language == .de and (part == .verb or part == .noun)) or
            ((h.language == .es or h.language == .pt or h.language == .ta) and part == .noun)) page.len else h.end;
        var copy: ?Owned = null;
        for (ranges) |r| {
            if (r.page_start > h.parent or copy_end < r.page_start or copy_end - r.page_start > r.len) continue;
            const start = std.math.add(usize, r.owner_start, h.parent - r.page_start) catch return &.{};
            const len = copy_end - h.parent;
            if (copy != null or start > local.bytes.len or len > local.bytes.len - start or
                !std.mem.eql(u8, page[h.parent..copy_end], local.bytes[start..][0..len])) return &.{};
            copy = .{
                .language = h.language,
                .part = part,
                .direct_definitions = h.direct_definitions,
                .source = local.bytes,
                .parent_title = start + 2,
                .child_title = start + (h.start - h.parent) + 3,
                .etymology_title = if (h.etymology_start) |at| start + (at - h.parent) + 3 else null,
            };
        }
        if (copy) |item| try result.append(a, item);
    }
    return try result.toOwnedSlice(a);
}

pub fn apply(sections: anytype, source: []const u8, owner_code: []const u8, owner_name: []const u8, proofs: []const Owned) void {
    var next: usize = 0;
    var parent_offset: ?usize = null;
    var parent_title: []const u8 = "";
    for (sections, 0..) |*section, index| {
        if (section.level <= 2) {
            parent_offset = if (section.level == 2 and section.is_heading and section.title_depth == 0 and
                section.title_list_path.len == 0) section.heading_source_offset else null;
            parent_title = section.title;
            continue;
        }
        if (section.level != 3 or !section.is_heading or section.title_depth != 0 or section.title_list_path.len != 0) continue;
        const at = section.heading_source_offset orelse continue;
        // Both streams follow source order within this one transferred region.
        while (next < proofs.len and proofs[next].child_title < at) next += 1;
        if (next == proofs.len) break;
        const proof = proofs[next];
        if (proof.child_title != at) continue;
        next += 1;
        if (proof.source.ptr == source.ptr and proof.source.len == source.len and
            std.mem.eql(u8, owner_code, @tagName(proof.language)) and std.mem.eql(u8, owner_name, proof.language.name()) and
            parent_offset == proof.parent_title and std.mem.eql(u8, parent_title, proof.language.label()) and
            std.mem.eql(u8, section.title, proof.part.label())) {
            if (proof.etymology_title) |origin_at| {
                if (!@hasField(@TypeOf(section.*), "manx_preceding_etymology")) continue;
                if (index == 0 or proof.language != .vi or proof.part != .noun) continue;
                const origin = sections[index - 1];
                if (origin.level != 3 or !origin.is_heading or origin.title_depth != 0 or origin.title_list_path.len != 0 or
                    origin.heading_source_offset != origin_at or !std.mem.eql(u8, origin.title, "Bun-Ocklaght")) continue;
                section.manx_preceding_etymology = true;
            }
            if (proof.direct_definitions) |count| {
                if (!@hasField(@TypeOf(section.*), "blocks") or section.blocks.len != count) continue;
                for (section.blocks) |block| {
                    if (block.kind != .definition or !std.mem.eql(u8, block.list_path, "#")) break;
                } else section.manx_part = proof.part;
                continue;
            }
            section.manx_part = proof.part;
        }
    }
}

test "dated German plural alternatives distinguish authored links and the unlinked article title" {
    const Case = struct { title: []const u8, raw: []const u8, page: []const u8, id: u32, revision: u32 };
    const Input = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "", generated_links: []const u8 = "",
        generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8, page_wiki_scope_complete: bool = true,
        page_wiki_openings: []const usize, page_wiki_all_openings: []const usize,
    };
    const alloc = std.testing.allocator;
    const cases = try std.json.parseFromSlice([]Case, alloc, @embedFile("testdata/gv-german-plural-forms.json"), .{});
    defer cases.deinit();
    try std.testing.expectEqual(@as(usize, 4), cases.value.len);
    for (cases.value) |c| {
        const parent = std.mem.indexOf(u8, c.page, "==Germaanish==") orelse return error.TestUnexpectedResult;
        const part = std.mem.indexOf(u8, c.page, "===Ennymockle===") orelse return error.TestUnexpectedResult;
        const scope = Scope{ .page_html_source = c.page, .page_wiki_openings = &.{parent}, .page_wiki_all_openings = &.{parent,part} };
        const input = Input{.bytes = c.page};
        const roles = try observeGermanPluralNoun(alloc, c.title, c.raw, input, input, scope);
        defer alloc.free(roles);
        try std.testing.expect(roles.len == 2 and roles[0].language == .de and roles[0].part == null);
        try std.testing.expect(roles[1].language == .de and roles[1].part == .noun and roles[1].parent == parent);
        try std.testing.expectEqualStrings("===Ennymockle===", c.page[roles[1].start..roles[1].end]);
        var tainted = input; tainted.unknown = true;
        try std.testing.expect((try observeGermanPluralNoun(alloc, c.title, c.raw, tainted, input, scope)).len == 0);
        var incomplete = scope; incomplete.page_wiki_scope_complete = false;
        try std.testing.expect((try observeGermanPluralNoun(alloc, c.title, c.raw, input, input, incomplete)).len == 0);
        // Keep both the explicit link and the observed heading offsets valid, but change
        // one byte in the expanded plural. A shape-only comparison would accept it.
        const edited=try alloc.dupe(u8,c.page);
        defer alloc.free(edited);
        const at=std.mem.indexOf(u8,edited,"''ylrey'': '''") orelse return error.TestUnexpectedResult;
        var start=at+"''ylrey'': '''".len;
        if (std.mem.startsWith(u8,edited[start..],"[[")) start+=2;
        edited[start]='X';
        var wrong_scope=scope; wrong_scope.page_html_source=edited;
        const wrong=Input{.bytes=edited};
        try std.testing.expect((try observeGermanPluralNoun(alloc,c.title,c.raw,wrong,wrong,wrong_scope)).len==0);
    }
}
test "German plural heading proof refuses ambiguous alternatives and fabricated title text" {
    const candidates = [_]struct {gender: GermanNounGender, genitive: ?[]const u8, forms: []const u8}{
        .{.gender=.n,.genitive=null,.forms="{{p}}: '''Haus''')"},
        .{.gender=.f,.genitive="Haus",.forms="{{p}}: '''Haus''')"},
        .{.gender=.m,.genitive="[[Hauses]]",.forms="{{p}}: '''fremd''')"},
        .{.gender=.m,.genitive="[[Hauses]]",.forms="{{p}}: '''Haus''' ''ny'' '''[[Häuser]]''')"},
        .{.gender=.n,.genitive="[[Hauses]]",.forms="{{p}}: '''Haus''' ''ny'' '''[[Haus]]''')"},
        .{.gender=.n,.genitive="[[Hauses]]",.forms="{{p}}: '''Haus''' ''ny'' '''[[Häuser|shown]]''')"},
        .{.gender=.n,.genitive="[[Hauses]]",.forms="{{p}}: '''[[Häuser]]''' ''ny'' '''[[Hause]]''')"},
        .{.gender=.f,.genitive="Haus",.forms="{{p}}: '''[[A]]''' ''ny'' '''[[A]]''')"},
        .{.gender=.f,.genitive="Haus",.forms="{{p}}: '''[[A]]''' ''ny'' '''[[B]]''' ''ny'' '''[[C]]''')"},
        .{.gender=.n,.genitive="[[Hauses]]''' ''ny'' '''[[Hauss]]",.forms="{{p}}: '''Haus''')"},
    };
    for (candidates) |c| try std.testing.expect(germanPluralSpelling("Haus",c.gender,c.genitive,c.forms)==null);
}

pub fn pairedAdjectiveCandidate(raw: []const u8) bool {
    return std.mem.startsWith(u8, raw, "{{=de=}}\n{{-phon-}}\n") and
        std.mem.indexOf(u8, raw, "\n\n{{=nl=}}\n{{-phon-}}\n") != null;
}

fn matchesPronunciation(raw: []const u8, output: []const u8, prefix: []const u8) bool {
    const ipa = manxLinkField(raw, prefix, "/") orelse return false;
    return std.mem.indexOfAny(u8, ipa, "/=*_\t") == null and std.mem.eql(u8, raw, output);
}

// Both sections must match before either receives a part. The regional
// pronunciation lines are article text and remain in their own section.
pub fn observePairedAdjectives(a: std.mem.Allocator, title: []const u8, raw: []const u8,
    returned: anytype, prepared: anytype, observed: anytype) ![]const Located
{
    if (!observedPage(returned, prepared, observed) or title.len == 0 or
        std.mem.indexOfAny(u8, title, "[]{}<>|:#'\r\n") != null) return &.{};
    var input = std.mem.splitScalar(u8, raw, '\n');
    var output = std.mem.splitScalar(u8, prepared.bytes, '\n');
    const base = @intFromPtr(prepared.bytes.ptr);
    var roots: [2]usize = undefined;
    var openings: [6]usize = undefined;
    var roles: [2]Located = undefined;
    for ([_]Language{ .de, .nl }, 0..) |lang, i| {
        if (i != 0 and ((input.next() orelse return &.{}).len != 0 or
            (output.next() orelse return &.{}).len != 0)) return &.{};
        const banner = if (i == 0) "{{=de=}}" else "{{=nl=}}";
        const prefix = if (i == 0) "__NOEDITSECTION__[[Ronney:Germaanish]]" else "__NOEDITSECTION__[[Category:Ollanish]]";
        if (!std.mem.eql(u8, input.next() orelse return &.{}, banner) or
            !std.mem.eql(u8, output.next() orelse return &.{}, prefix)) return &.{};
        const root = output.next() orelse return &.{};
        if (!headingAt(root, 2, lang.label()) or !std.mem.eql(u8, input.next() orelse return &.{}, "{{-phon-}}") or
            !std.mem.eql(u8, output.next() orelse return &.{}, "__NOEDITSECTION__")) return &.{};
        const pronunciation = output.next() orelse return &.{};
        if (!headingAt(pronunciation, 3, "Coraaghey")) return &.{};
        const prefixes: []const []const u8 = if (i == 0) &.{"* IPA: /"} else
            &.{ "* (''Yn Çheer Injil'') IPA: /", "* (''Yn Velg'') IPA: /" };
        for (prefixes) |ipa_prefix| {
            if (!matchesPronunciation(input.next() orelse return &.{}, output.next() orelse return &.{}, ipa_prefix)) return &.{};
        }
        if (!std.mem.eql(u8, input.next() orelse return &.{}, "{{-adj-}}") or
            !std.mem.eql(u8, output.next() orelse return &.{}, "__NOEDITSECTION__")) return &.{};
        const adjective = output.next() orelse return &.{};
        if (!headingAt(adjective, 3, Part.adjective.label()) or !std.mem.eql(u8, input.next() orelse return &.{}, "{{pn}}")) return &.{};
        var word = output.next() orelse return &.{};
        if (!consume(&word, "'''") or !consume(&word, title) or !std.mem.eql(u8, word, "'''")) return &.{};
        const authored = input.next() orelse return &.{};
        const sense = output.next() orelse return &.{};
        const target = manxLinkField(authored, "# [[", "]]") orelse return &.{};
        if (std.mem.eql(u8, target, title) or !std.mem.eql(u8, authored, sense)) return &.{};
        roots[i] = @intFromPtr(root.ptr) - base;
        const child = @intFromPtr(adjective.ptr) - base;
        openings[i*3..][0..3].* = .{ roots[i], @intFromPtr(pronunciation.ptr) - base, child };
        roles[i] = .{ .language = lang, .parent = roots[i], .start = child, .end = child + adjective.len,
            .part = .adjective, .required_copy_end = @intFromPtr(sense.ptr) - base + sense.len };
    }
    if (input.next() != null or output.next() != null or
        !std.mem.eql(usize, observed.page_wiki_openings, &roots) or
        !std.mem.eql(usize, observed.page_wiki_all_openings, &openings)) return &.{};
    return try a.dupe(Located, &roles);
}


test "observed Manx plural noun carries the copied child and refuses partial or borrowed proof" {
    const Input=struct { bytes: []const u8, unknown: bool=false, lost_missing_range: bool=false,
        ranges: []const u8="", literal_curly_ranges: []const u8="", generated_links: []const u8="", generated_source: ?[]const u8=null };
    const Region=struct { heading: []const u8,source: []const u8 };
    const Range=struct { page_start: usize,owner_start: usize,len: usize };
    const raw="{{=cy=}}\n{{-noun-}}\n{{pn}} {{m}} ({{p}}: '''[[blodau]]''')\n# [[blaa]]\n{{-syn-}}\n* [[blodeuyn]]";
    const page="__NOEDITSECTION__[[Category:Bretnish]]\n==Bretnish==\n__NOEDITSECTION__\n===Ennymockle===\n'''blodyn''' ''fir.'' (''ylrey'': '''[[blodau]]''')\n# [[blaa]]\n__NOEDITSECTION__\n====Co-Cheayllagh====\n* [[blodeuyn]]";
    const parent=std.mem.indexOf(u8,page,"==Bretnish==").?;
    const noun=std.mem.indexOf(u8,page,"===Ennymockle===").?;
    const child=std.mem.indexOf(u8,page,"====Co-Cheayllagh====").?;
    const all=[_]usize{parent,noun,child};
    const scope=.{.page_html_source=@as(?[]const u8,page),.page_wiki_scope_complete=true,.page_wiki_all_openings=@as([]const usize,&all)};
    const src=Region{.heading="cy",.source=raw};
    const dst=Region{.heading="Bretnish",.source=page[parent..]};
    const input=Input{.bytes=page};
    const roles=VerbRole.cy.bit()|VerbRole.noun.bit()|VerbRole.pn.bit()|VerbRole.m.bit()|VerbRole.p.bit()|VerbRole.syn.bit();
    const proof=regionPluralNoun(roles,"blodyn",raw,input,input,scope,src,dst,parent,null) orelse return error.MissingRegionalPlural;
    try std.testing.expectEqual(page.len,proof.required_copy_end.?);
    const a=std.testing.allocator;
    const local=Input{.bytes=dst.source};
    for ([_]usize{dst.source.len,dst.source.len-1}) |length| {
        const ranges=[_]Range{.{.page_start=parent,.owner_start=0,.len=length}};
        const owners=try project(a,&.{proof},"cy","Welsh",page,local,&ranges);
        defer a.free(owners);
        try std.testing.expectEqual(@as(usize,@intFromBool(length==dst.source.len)),owners.len);
    }
    const borrowed=try a.dupe(u8,raw); defer a.free(borrowed);
    try std.testing.expect(regionPluralNoun(roles,"blodyn",borrowed,input,input,scope,src,dst,parent,null)==null);
    var lost=input; lost.unknown=true;
    try std.testing.expect(regionPluralNoun(roles,"blodyn",raw,lost,input,scope,src,dst,parent,null)==null);
    var clipped=scope; clipped.page_wiki_all_openings=all[0..2];
    try std.testing.expect(regionPluralNoun(roles,"blodyn",raw,input,input,clipped,src,dst,parent,null)==null);
}


test "Manx symbol role binds both H2 and H3 and the entire copied definition run" {
    const raw = "{{=mul=}}\n[[File:Sun symbol (fixed width).svg|80px|right|frameless|{{PAGENAME}}]]\n{{-symbol-}}\n#(rollageydys, planartys) y [[grian|ghrian]]\n#(far-chemmig) ny vunstoo [[airh]]\n";
    const page = "__NOEDITSECTION__[[Ronney:Eddyrashoonagh]]\n==Eddyrashoonagh==\n[[File:Sun symbol (fixed width).svg|80px|right|frameless|☉]]\n__NOEDITSECTION__\n===Cowrey===\n#(rollageydys, planartys) y [[grian|ghrian]]\n#(far-chemmig) ny vunstoo [[airh]]\n";
    const Text = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "", generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8, page_wiki_scope_complete: bool = true,
        page_wiki_openings: []const usize, page_wiki_all_openings: []const usize,
    };
    const a = std.testing.allocator;
    const parent = std.mem.indexOf(u8, page, "==Eddyrashoonagh==").?;
    const child = std.mem.indexOf(u8, page, "===Cowrey===").?;
    const observed = Scope{ .page_html_source = page, .page_wiki_openings = &.{parent}, .page_wiki_all_openings = &.{ parent, child } };
    const good = Text{ .bytes = page };
    const role = symbolPart("☉", raw, good, good, observed) orelse return error.MissingSymbolProof;
    try std.testing.expectEqual(@as(?usize, 2), role.direct_definitions);
    try std.testing.expectEqual(@as(?usize, page.len), role.required_copy_end);
    for ([_]Text{ .{ .bytes = page, .unknown = true }, .{ .bytes = page, .lost_missing_range = true },
        .{ .bytes = page, .ranges = "x" }, .{ .bytes = page, .literal_curly_ranges = "x" },
        .{ .bytes = page, .generated_links = "x" }, .{ .bytes = page, .generated_source = page } }) |bad| {
        try std.testing.expect(symbolPart("☉", raw, bad, good, observed) == null);
        try std.testing.expect(symbolPart("☉", raw, good, bad, observed) == null);
    }
    var scope = observed;
    scope.page_wiki_scope_complete = false;
    try std.testing.expect(symbolPart("☉", raw, good, good, scope) == null);
    scope = observed;
    const detached = try a.dupe(u8, page);
    defer a.free(detached);
    scope.page_html_source = detached;
    try std.testing.expect(symbolPart("☉", raw, good, good, scope) == null);
    scope = observed;
    scope.page_wiki_all_openings = &.{ parent, child + 1 };
    try std.testing.expect(symbolPart("☉", raw, good, good, scope) == null);
    const Copy = struct { page_start: usize, owner_start: usize = 0, len: usize };
    const full = Copy{ .page_start = parent, .len = page.len - parent };
    const local = Text{ .bytes = page[parent..] };
    const roles = [_]Located{role};
    const owned = try project(a, &roles, "mul", "Multiple languages", page, local, &[_]Copy{full});
    defer a.free(owned);
    try std.testing.expectEqual(@as(usize, 1), owned.len);
    try std.testing.expectEqual(role.direct_definitions, owned[0].direct_definitions);
    var short = full;
    short.len -= 1;
    try std.testing.expect((try project(a, &roles, "mul", "Multiple languages", page, local, &[_]Copy{short})).len == 0);
    try std.testing.expect((try project(a, &roles, "mul", "Translingual", page, local, &[_]Copy{full})).len == 0);
    try std.testing.expect((try project(a, &roles, "en", "English", page, local, &[_]Copy{full})).len == 0);
}

test "observed Irish proper noun requires the original provider and complete copied definition" {
    const Input=struct { bytes: []const u8, unknown: bool=false, lost_missing_range: bool=false,
        ranges: []const u8="", literal_curly_ranges: []const u8="", generated_links: []const u8="", generated_source: ?[]const u8=null };
    const Region=struct { heading: []const u8,source: []const u8 };
    const Range=struct { page_start: usize,owner_start: usize,len: usize };
    const raw="{{=ga=}}\n{{-propn-}}\n{{pn}} {{fir}}\n# [[Yn Doon]]";
    const page="__NOEDITSECTION__[[Ronney:Yernish]]\n==Yernish==\n__NOEDITSECTION__\n===Ennym Cair===\n'''An Dún''' <span title=\"firrynagh\">''fir.''</span>\n# [[Yn Doon]]";
    const parent=std.mem.indexOf(u8,page,"==Yernish==").?;
    const child=std.mem.indexOf(u8,page,"===Ennym Cair===").?;
    const all=[_]usize{parent,child};
    const scope=.{.page_html_source=@as(?[]const u8,page),.page_wiki_scope_complete=true,.page_wiki_all_openings=@as([]const usize,&all)};
    const src=Region{.heading="ga",.source=raw};
    const dst=Region{.heading="Yernish",.source=page[parent..]};
    const input=Input{.bytes=page};
    const roles=VerbRole.ga.bit() | VerbRole.propn.bit() | VerbRole.pn.bit() | VerbRole.fir.bit();
    const proof=regionProperNoun(roles,"An Dún",raw,input,input,scope,src,dst,parent,null) orelse return error.MissingIrishProperNoun;
    try std.testing.expectEqual(page.len,proof.required_copy_end.?);
    for ([_]VerbRole{.ga,.propn,.pn,.fir}) |required| {
        try std.testing.expect(regionProperNoun(roles & ~required.bit(), "An Dún", raw, input, input, scope, src, dst, parent, null) == null);
    }
    const a=std.testing.allocator;
    const local=Input{.bytes=dst.source};
    for ([_]usize{dst.source.len,dst.source.len-1}) |length| {
        const ranges=[_]Range{.{.page_start=parent,.owner_start=0,.len=length}};
        const owners=try project(a,&.{proof},"ga","Irish",page,local,&ranges);
        defer a.free(owners);
        try std.testing.expectEqual(@as(usize,@intFromBool(length==dst.source.len)),owners.len);
    }
    const borrowed=try a.dupe(u8,raw); defer a.free(borrowed);
    try std.testing.expect(regionProperNoun(roles,"An Dún",borrowed,input,input,scope,src,dst,parent,null)==null);
    var lost=input; lost.unknown=true;
    try std.testing.expect(regionProperNoun(roles,"An Dún",raw,lost,input,scope,src,dst,parent,null)==null);
    var clipped=scope; clipped.page_wiki_all_openings=all[0..1];
    try std.testing.expect(regionProperNoun(roles,"An Dún",raw,input,input,clipped,src,dst,parent,null)==null);
}


test "Welsh masculine noun marker binds its own provider and both copied definition links" {
    const Input = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "", generated_links: []const u8 = "", generated_source: ?[]const u8 = null,
    };
    const raw = "{{=cy=}}\n{{-noun-}}\n{{pn}} {{fir}} ({{p}}: '''[[adar]]''')\n# [[ushag]], [[eean]]";
    const page = "__NOEDITSECTION__[[Category:Bretnish]]\n==Bretnish==\n__NOEDITSECTION__\n===Ennymockle===\n'''aderyn''' <span title=\"firrynagh\">''fir.''</span> (''ylrey'': '''[[adar]]''')\n# [[ushag]], [[eean]]";
    const parent = std.mem.indexOf(u8, page, "==Bretnish==").?;
    const noun = std.mem.indexOf(u8, page, "===Ennymockle===").?;
    const scope = .{ .page_html_source = @as(?[]const u8, page), .page_wiki_scope_complete = true,
        .page_wiki_all_openings = @as([]const usize, &.{parent, noun}) };
    const src = .{ .heading = @as([]const u8, "cy"), .source = @as([]const u8, raw) };
    const dst = .{ .heading = @as([]const u8, "Bretnish"), .source = @as([]const u8, page[parent..]) };
    const input = Input{ .bytes = page };
    const roles = VerbRole.cy.bit() | VerbRole.noun.bit() | VerbRole.pn.bit() | VerbRole.p.bit() | VerbRole.fir.bit();
    const proof = regionPluralNoun(roles, "aderyn", raw, input, input, scope, src, dst, parent, null) orelse return error.MissingWelshNoun;
    try std.testing.expectEqual(page.len, proof.required_copy_end.?);
    try std.testing.expectEqual(noun, proof.start);
    const without = roles & ~VerbRole.fir.bit();
    try std.testing.expect(regionPluralNoun(without | VerbRole.m.bit(), "aderyn", raw, input, input, scope, src, dst, parent, null) == null);
    const altered = try std.testing.allocator.dupe(u8, page);
    defer std.testing.allocator.free(altered);
    const last_link = std.mem.indexOf(u8, altered, "[[eean]]").?;
    altered[last_link+2]='a';
    const changed = Input{ .bytes = altered };
    const other_scope = .{ .page_html_source = @as(?[]const u8, altered), .page_wiki_scope_complete = true,
        .page_wiki_all_openings = scope.page_wiki_all_openings };
    const other_dst = .{ .heading = dst.heading, .source = @as([]const u8, altered[parent..]) };
    try std.testing.expect(regionPluralNoun(roles, "aderyn", raw, changed, changed, other_scope, src, other_dst, parent, null) == null);
}

test "Manx literal casa noun projections keep all four owner copies distinct" {
    const Input = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "", generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8, page_wiki_scope_complete: bool,
        page_wiki_openings: []const usize, page_wiki_all_openings: []const usize,
    };
    const Section = struct { heading: []const u8, source: []const u8 };
    const Copy = struct { page_start: usize, owner_start: usize, len: usize };
    const raw: []const u8 =
        \\{{=it=}}
        \\{{-phon-}}
        \\* IPA: /'kaza/
        \\{{-noun-}}
        \\'''casa''' {{f}} ({{p}}: '''[[case]]''')
        \\# [[thie]]
        \\
        \\{{=la=}}
        \\{{-noun-}}
        \\'''casa''' {{f}} ({{p}}: '''[[casae]]''')
        \\# [[bwaane]]
        \\
        \\{{=pt=}}
        \\{{-phon-}}
        \\* IPA: /ˈkazə/
        \\{{-noun-}}
        \\'''casa''' {{f}} ({{p}}: '''[[casas]]''')
        \\# [[thie]]
        \\
        \\{{=es=}}
        \\{{-phon-}}
        \\* IPA: /'kasa/
        \\{{-noun-}}
        \\'''casa''' {{f}} ({{p}}: '''[[casas]]''')
        \\# [[thie]]
    ;
    const page: []const u8 =
        \\__NOEDITSECTION__[[Category:Iddaalish]]
        \\==Iddaalish==
        \\__NOEDITSECTION__
        \\===Coraaghey===
        \\* IPA: /'kaza/
        \\__NOEDITSECTION__
        \\===Ennymockle===
        \\'''casa''' ''bwo.'' (''ylrey'': '''[[case]]''')
        \\# [[thie]]
        \\
        \\__NOEDITSECTION__[[Ronney:Ladjyn]]
        \\==Ladjyn==
        \\__NOEDITSECTION__
        \\===Ennymockle===
        \\'''casa''' ''bwo.'' (''ylrey'': '''[[casae]]''')
        \\# [[bwaane]]
        \\
        \\__NOEDITSECTION__[[Ronney:Portiugish]]
        \\==Portiugish==
        \\__NOEDITSECTION__
        \\===Coraaghey===
        \\* IPA: /ˈkazə/
        \\__NOEDITSECTION__
        \\===Ennymockle===
        \\'''casa''' ''bwo.'' (''ylrey'': '''[[casas]]''')
        \\# [[thie]]
        \\
        \\__NOEDITSECTION__[[Ronney:Spaainish]]
        \\==Spaainish==
        \\__NOEDITSECTION__
        \\===Coraaghey===
        \\* IPA: /'kasa/
        \\__NOEDITSECTION__
        \\===Ennymockle===
        \\'''casa''' ''bwo.'' (''ylrey'': '''[[casas]]''')
        \\# [[thie]]
    ;
    const roots = [_]usize{ 40, 233, 381, 581 };
    const openings = [_]usize{ 40, 72, 121, 233, 262, 381, 414, 465, 581, 613, 662 };
    const raw_starts = [_]usize{ 0, 99, 175, 277 };
    const scope = Scope{ .page_html_source = page, .page_wiki_scope_complete = true,
        .page_wiki_openings = &roots, .page_wiki_all_openings = &openings };
    const input = Input{ .bytes = page };
    const mask = VerbRole.it.bit() | VerbRole.la.bit() | VerbRole.pt.bit() | VerbRole.es.bit() |
        VerbRole.noun.bit() | VerbRole.phon.bit() | VerbRole.f.bit() | VerbRole.p.bit();
    const a = std.testing.allocator;
    const langs = [_]Language{ .it, .la, .pt, .es };
    const noun_starts = [_]usize{ 121, 262, 465, 662 };
    const ends = [_]usize{ 196, 340, 541, page.len };
    for (langs, 0..) |lang, i| {
        const next_index = i + 1;
        const has_peer = next_index < langs.len;
        const raw_end = if (has_peer) raw_starts[next_index] else raw.len;
        const rendered_end = if (has_peer) roots[next_index] else page.len;
        const src = Section{ .heading = @tagName(lang), .source = raw[raw_starts[i]..raw_end] };
        const dst = Section{ .heading = lang.label(), .source = page[roots[i]..rendered_end] };
        const next: LiteralNounEnd = if (has_peer) .{ .peer = .{
            .lang = langs[next_index], .raw = raw[raw_end..], .rendered = page[rendered_end..], .root = rendered_end,
        } } else .page;
        const next_heading = if (has_peer) langs[next_index].label() else null;
        if (has_peer) {
            // Keep both byte streams and every other heading offset intact.
            var no_peer = scope;
            var surviving: [openings.len - 1]usize = undefined;
            var count: usize = 0;
            for (openings) |offset| {
                if (offset == roots[next_index]) continue;
                surviving[count] = offset;
                count += 1;
            }
            try std.testing.expectEqual(surviving.len, count);
            no_peer.page_wiki_all_openings = &surviving;
            try std.testing.expect(regionPluralNounWithLiteral(mask, "casa", raw, input, input, no_peer,
                src, dst, roots[i], next_heading, next) == null);
        }
        const proof = regionPluralNounWithLiteral(mask, "casa", raw, input, input, scope, src, dst, roots[i],
            next_heading, next) orelse return error.MissingLiteralNoun;
        try std.testing.expectEqual(Part.noun, proof.part.?);
        try std.testing.expectEqual(lang, proof.language);
        try std.testing.expectEqual(noun_starts[i], proof.start);
        try std.testing.expectEqual(ends[i], proof.required_copy_end.?);
        const local = Input{ .bytes = page[roots[i]..ends[i]] };
        const full = Copy{ .page_start = roots[i], .owner_start = 0, .len = local.bytes.len };
        const ok = try project(a, &.{proof}, @tagName(lang), lang.name(), page, local, &[_]Copy{full});
        defer a.free(ok);
        try std.testing.expectEqual(@as(usize, 1), ok.len);
        const other = if (has_peer) next_index else i - 1;
        const swapped = Copy{ .page_start = roots[other], .owner_start = 0, .len = ends[other] - roots[other] };
        var short = full;
        short.len -= 1;
        for ([_][]const Copy{ &.{swapped}, &.{short}, &.{ full, full } }) |copies| {
            const denied = try project(a, &.{proof}, @tagName(lang), lang.name(), page, local, copies);
            defer a.free(denied);
            try std.testing.expectEqual(@as(usize, 0), denied.len);
        }
    }
}

test "Irish masculine noun marker ends its copied definition before the sibling adjective" {
    const Input = struct {
        bytes: []const u8,
        unknown: bool = false,
        lost_missing_range: bool = false,
        ranges: []const u8 = "",
        literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "",
        generated_source: ?[]const u8 = null,
    };
    const raw = "{{=ga=}}\n{{-noun-}}\n{{pn}} {{fir}} ({{p}}: '''[[Manannaigh]]''')\n# [[Manninagh]]\n{{-adj-}}\n{{pn}}\n# [[Manninagh]]";
    const page = "__NOEDITSECTION__[[Ronney:Yernish]]\n==Yernish==\n__NOEDITSECTION__\n===Ennymockle===\n'''Manannach''' <span title=\"firrynagh\">''fir.''</span> (''ylrey'': '''[[Manannaigh]]''')\n# [[Manninagh]]\n__NOEDITSECTION__\n===Marennym===\n'''Manannach'''\n# [[Manninagh]]";
    const root = std.mem.indexOf(u8, page, "==Yernish==").?;
    const noun = std.mem.indexOf(u8, page, "===Ennymockle===").?;
    const adj = std.mem.indexOf(u8, page, "===Marennym===").?;
    const expected_end = std.mem.indexOf(u8, page, "# [[Manninagh]]").? + "# [[Manninagh]]".len;
    const positions = [_]usize{ root, noun, adj };
    const scope = .{ .page_html_source = @as(?[]const u8, page), .page_wiki_scope_complete = true,
        .page_wiki_all_openings = @as([]const usize, &positions) };
    const src = .{ .heading = @as([]const u8, "ga"), .source = @as([]const u8, raw) };
    const dst = .{ .heading = @as([]const u8, "Yernish"), .source = @as([]const u8, page[root..]) };
    const input = Input{ .bytes = page };
    const roles = VerbRole.ga.bit() | VerbRole.noun.bit() | VerbRole.pn.bit() | VerbRole.fir.bit() | VerbRole.p.bit();
    const found = regionPluralNoun(roles, "Manannach", raw, input, input, scope, src, dst, root, null)
        orelse return error.ExpectedIrishNoun;
    try std.testing.expectEqual(noun, found.start);
    try std.testing.expectEqual(expected_end, found.required_copy_end.?);
    try std.testing.expectEqual(.noun, found.part.?);
    var unobserved = scope;
    unobserved.page_wiki_all_openings = positions[0..2];
    try std.testing.expect(regionPluralNoun(roles, "Manannach", raw, input, input, unobserved, src, dst, root, null) == null);
    const changed = try std.testing.allocator.dupe(u8, page);
    defer std.testing.allocator.free(changed);
    // Leave both definition strings intact, changing only the observed heading.
    changed[adj + 3] = 'X';
    const wrong = Input{ .bytes = changed };
    const wrong_scope = .{ .page_html_source = @as(?[]const u8, changed),
        .page_wiki_scope_complete = true, .page_wiki_all_openings = @as([]const usize, &positions) };
    const wrong_dst = .{ .heading = dst.heading, .source = @as([]const u8, changed[root..]) };
    try std.testing.expect(regionPluralNoun(roles, "Manannach", raw, wrong, wrong, wrong_scope, src, wrong_dst, root, null) == null);
}

test "dated Cornish adjective cursor rejects foreign observations and incomplete owner copies" {
    const Text = struct {
        bytes: []const u8, unknown: bool = false, lost_missing_range: bool = false,
        ranges: []const u8 = "", literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "", generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8, page_wiki_scope_complete: bool = true,
        page_wiki_openings: []const usize, page_wiki_all_openings: []const usize,
    };
    const Copy = struct { page_start: usize, owner_start: usize, len: usize };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const raw = "{{=kw=}}\n{{-adj-}}\n{{pn}}\n# [[alpha, beta]], [[gamma; delta]]; [[epsilon]]";
    const page = "__NOEDITSECTION__[[Ronney:Cornish]]\n==Cornish==\n__NOEDITSECTION__\n===Marennym===\n'''longer-title'''\n# [[alpha, beta]], [[gamma; delta]]; [[epsilon]]";
    const root = std.mem.indexOf(u8, page, "==Cornish==").?;
    const child = std.mem.indexOf(u8, page, "===Marennym===").?;
    const good = Text{ .bytes = page };
    const scope = Scope{ .page_html_source = page, .page_wiki_openings = &.{root}, .page_wiki_all_openings = &.{ root, child } };
    const found = try observeCornishAdjective(a, "longer-title", raw, good, good, scope);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(Part.adjective, found[0].part.?);
    try std.testing.expectEqual(page.len, found[0].required_copy_end.?);
    for ([_]Text{
        .{ .bytes = page, .ranges = "x" }, .{ .bytes = page, .literal_curly_ranges = "x" },
        .{ .bytes = page, .generated_links = "x" }, .{ .bytes = page, .generated_source = page },
        .{ .bytes = page, .unknown = true }, .{ .bytes = page, .lost_missing_range = true },
    }) |tainted| {
        try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, tainted, good, scope)).len == 0);
        try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, tainted, scope)).len == 0);
    }
    var bad = scope; bad.page_html_source = try a.dupe(u8, page);
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, good, bad)).len == 0);
    bad = scope; bad.page_wiki_scope_complete = false;
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, good, bad)).len == 0);
    bad = scope; bad.page_wiki_openings = &.{ root, child };
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, good, bad)).len == 0);
    bad = scope; bad.page_wiki_all_openings = &.{ root, child, page.len };
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, good, bad)).len == 0);
    bad = scope; bad.page_wiki_all_openings = &.{root};
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, good, bad)).len == 0);
    bad = scope; bad.page_wiki_all_openings = &.{ root, child + 1 };
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, good, good, bad)).len == 0);
    const altered = try std.mem.replaceOwned(u8, a, page, "[[epsilon]]", "[[other]]");
    try std.testing.expect((try observeCornishAdjective(a, "longer-title", raw, .{ .bytes = altered, .unknown = false, .lost_missing_range = false, .ranges = "", .literal_curly_ranges = "", .generated_links = "", .generated_source = @as(?[]const u8, null) }, good, scope)).len == 0);
    const full = Copy{ .page_start = root, .owner_start = 0, .len = page.len - root };
    const local = Text{ .bytes = page[root..] };
    const owned = try project(a, found, "kw", "Cornish", page, local, &[_]Copy{full});
    try std.testing.expectEqual(@as(usize, 1), owned.len);
    try std.testing.expectEqual(child - root + 3, owned[0].child_title);
    try std.testing.expect((try project(a, found, "cy", "Welsh", page, local, &[_]Copy{full})).len == 0);
    try std.testing.expect((try project(a, found, "kw", "Welsh", page, local, &[_]Copy{full})).len == 0);
    try std.testing.expect((try project(a, found, "kw", "Cornish", page, local, &[_]Copy{ full, full })).len == 0);
    var shortened = full; shortened.len -= 1;
    try std.testing.expect((try project(a, found, "kw", "Cornish", page, local, &[_]Copy{shortened})).len == 0);
    shortened.len = child + "===Marennym===".len - root;
    try std.testing.expect((try project(a, found, "kw", "Cornish", page, local, &[_]Copy{shortened})).len == 0);
    const changed = try a.dupe(u8, local.bytes); changed[changed.len - 1] = '!';
    try std.testing.expect((try project(a, found, "kw", "Cornish", page, Text{ .bytes = changed }, &[_]Copy{full})).len == 0);
    try std.testing.expect((try project(a, found, "kw", "Cornish", page, Text{ .bytes = local.bytes, .unknown = true }, &[_]Copy{full})).len == 0);
    for ([_][2][]const u8{
        .{ "; [[epsilon]]", ", [[epsilon]]" }, .{ "]], [[gamma", "]] [[gamma" },
        .{ "[[epsilon]]", "[[epsilon|display]]" }, .{ "[[epsilon]]", "[[]]" },
        .{ "[[epsilon]]", "[[ epsilon]]" }, .{ "[[epsilon]]", "[[x\ty]]" },
        .{ "[[epsilon]]", "[[x\x01y]]" }, .{ "[[epsilon]]", "[[x\x7fy]]" },
    }) |edit| {
        const source = try std.mem.replaceOwned(u8, a, raw, edit[0], edit[1]);
        const returned = try std.mem.replaceOwned(u8, a, page, edit[0], edit[1]);
        var seen = scope; seen.page_html_source = returned;
        const input = Text{ .bytes = returned };
        try std.testing.expect((try observeCornishAdjective(a, "longer-title", source, input, input, seen)).len == 0);
    }
    for ([_][]const u8{ "", " longer-title", "longer-title ", "x\ty", "x\x01y", "x\x7fy" }) |title|
        try std.testing.expect((try observeCornishAdjective(a, title, raw, good, good, scope)).len == 0);
}


test "Manx Breton menez proves two bold plural links through the true page ends" {
    const Fixture = struct {
        const raw =
            \\{{=br=}}
            \\{{-phon-}}
            \\* IPA: /ˈme.ne(s)/
            \\{{-noun-}}
            \\{{pn}} {{m}} ({{p}}: '''[[menezioù]]''', '''[[menezeier]]''')
            \\# [[slieau]]
        ;
        // Reconstructed from the seven authenticated dated providers.
        const page =
            \\__NOEDITSECTION__[[Category:Britaanish]]
            \\==Britaanish==
            \\__NOEDITSECTION__
            \\===Coraaghey===
            \\* IPA: /ˈme.ne(s)/
            \\__NOEDITSECTION__
            \\===Ennymockle===
            \\'''menez''' ''fir.'' (''ylrey'': '''[[menezioù]]''', '''[[menezeier]]''')
            \\# [[slieau]]
        ;
        const openings = [_]usize{ 41, 74, 128 };
        const roles = VerbRole.br.bit() | VerbRole.phon.bit() | VerbRole.noun.bit() |
            VerbRole.pn.bit() | VerbRole.m.bit() | VerbRole.p.bit();
        const Input = struct {
            bytes: []const u8,
            unknown: bool = false,
            lost_missing_range: bool = false,
            ranges: []const u8 = "",
            literal_curly_ranges: []const u8 = "",
            generated_links: []const u8 = "",
            generated_source: ?[]const u8 = null,
        };
        const Copy = struct { page_start: usize, owner_start: usize, len: usize };

        fn prove(source: []const u8, returned: []const u8, source_end: usize, returned_end: usize,
            observed: []const usize, mask: u64) ?Located
        {
            const root = openings[0];
            const input = Input{ .bytes = returned };
            // Supply synthetic observations and independently sized owner slices.
            const scope = .{ .page_html_source = @as(?[]const u8, returned),
                .page_wiki_scope_complete = true, .page_wiki_all_openings = observed };
            const authored = .{ .source = source[0..source_end], .heading = @as([]const u8, "br") };
            const expanded = .{ .source = returned[root..returned_end], .heading = @as([]const u8, "Britaanish") };
            return regionPluralNounWithLiteral(mask, "menez", source, input, input, scope,
                authored, expanded, root, null, null);
        }
    };
    const raw = Fixture.raw;
    const page = Fixture.page;
    const proof = Fixture.prove(raw, page, raw.len, page.len, &Fixture.openings, Fixture.roles)
        orelse return error.MissingBretonMenezNoun;
    try std.testing.expectEqual(Language.br, proof.language);
    try std.testing.expectEqual(Part.noun, proof.part.?);
    try std.testing.expectEqual(@as(usize, 41), proof.parent);
    try std.testing.expectEqual(@as(usize, 128), proof.start);
    try std.testing.expectEqual(@as(usize, 232), proof.required_copy_end.?);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const local = Fixture.Input{ .bytes = page[41..] };
    var copy: Fixture.Copy = .{ .page_start = 41, .owner_start = 0, .len = local.bytes.len };
    const projected = try project(a, &.{proof}, "br", "Breton", page, local, &[_]Fixture.Copy{copy});
    try std.testing.expectEqual(@as(usize, 1), projected.len);
    try std.testing.expectEqual(Part.noun, projected[0].part);
    try std.testing.expectEqual(@as(usize, 90), projected[0].child_title);
    copy.len -= 1;
    const clipped = try project(a, &.{proof}, "br", "Breton", page, local, &[_]Fixture.Copy{copy});
    try std.testing.expectEqual(@as(usize, 0), clipped.len);

    // Each clipped region still ends at the same sense, but one full input continues.
    const tail = "\n=== Sibling ===\nbody";
    try std.testing.expect(Fixture.prove(raw ++ tail, page, raw.len, page.len, &Fixture.openings, Fixture.roles) == null);
    try std.testing.expect(Fixture.prove(raw, page ++ tail, raw.len, page.len, &Fixture.openings, Fixture.roles) == null);
    try std.testing.expect(Fixture.prove(raw, page, raw.len, page.len, Fixture.openings[0..2], Fixture.roles) == null);
    try std.testing.expect(Fixture.prove(raw, page, raw.len, page.len, &.{ 41, 74, 128, 232 }, Fixture.roles) == null);
    try std.testing.expect(Fixture.prove(raw, page, raw.len, page.len, &Fixture.openings, Fixture.roles & ~VerbRole.p.bit()) == null);

    const adjective_control = "\n__NOEDITSECTION__\n";
    const source_with_adjective = raw ++ "\n{{-adj-}}\n'''menez'''\n# [[slieau]]";
    const page_with_adjective = page ++ adjective_control ++ "===Marennym===\n'''menez'''\n# [[slieau]]";
    const adjective_openings = Fixture.openings ++ [_]usize{page.len + adjective_control.len};
    try std.testing.expect(Fixture.prove(source_with_adjective, page_with_adjective,
        source_with_adjective.len, page_with_adjective.len, &adjective_openings, Fixture.roles) == null);

    const second = ", '''[[menezeier]]'''";
    const one_raw = try std.mem.replaceOwned(u8, a, raw, second, "");
    const one_page = try std.mem.replaceOwned(u8, a, page, second, "");
    const old_form = Fixture.prove(one_raw, one_page, one_raw.len, one_page.len, &Fixture.openings, Fixture.roles)
        orelse return error.MissingBretonSinglePluralNoun;
    try std.testing.expectEqual(Part.noun, old_form.part.?);
}
test "Irish scope 17 component projects separate noun and adjective copies through their own senses" {
    const Text = struct {
        bytes: []const u8,
        unknown: bool = false,
        lost_missing_range: bool = false,
        ranges: []const u8 = "",
        literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "",
        generated_source: ?[]const u8 = null,
    };
    const Probe = struct {
        fn observe(raw: []const u8, text: Text, positions: []const usize, sibling: *?Located) ?Located {
            // A synthetic unit observation in the supplied page's byte domain.
            const scope = .{ .page_html_source = @as(?[]const u8, text.bytes), .page_wiki_scope_complete = true,
                .page_wiki_all_openings = positions };
            const root = positions[0];
            const src = .{ .heading = @as([]const u8, "ga"), .source = raw };
            const dst = .{ .heading = @as([]const u8, "Yernish"), .source = text.bytes[root..] };
            const roles = VerbRole.ga.bit() | VerbRole.noun.bit() | VerbRole.pn.bit() | VerbRole.fir.bit() | VerbRole.p.bit();
            return regionPluralNounAndIrishAdjective(roles, "Manannach", raw, text, text, scope, src, dst, root, null, null, sibling);
        }
    };
    const raw_prefix = "{{=ga=}}\n{{-noun-}}\n{{pn}} {{fir}} ({{p}}: '''[[Manannaigh]]''')\n# [[Manninagh]]\n{{-adj-}}\n{{pn}}\n# [[";
    const page_prefix = "__NOEDITSECTION__[[Ronney:Yernish]]\n==Yernish==\n__NOEDITSECTION__\n===Ennymockle===\n" ++
        "'''Manannach''' <span title=\"firrynagh\">''fir.''</span> (''ylrey'': '''[[Manannaigh]]''')\n# [[Manninagh]]\n" ++
        "__NOEDITSECTION__\n===Marennym===\n'''Manannach'''\n# [[";
    const raw = raw_prefix ++ "Manninagh]]";
    const page = page_prefix ++ "Manninagh]]";
    const changed_raw = raw_prefix ++ "Manannach]]";
    const changed_page = page_prefix ++ "Manannach]]";
    const root = std.mem.indexOf(u8, page, "==Yernish==").?;
    const noun_at = std.mem.indexOf(u8, page, "===Ennymockle===").?;
    const adjective_at = std.mem.indexOf(u8, page, "===Marennym===").?;
    const positions = [_]usize{ root, noun_at, adjective_at };
    const noun_end = std.mem.indexOf(u8, page, "# [[Manninagh]]").? + "# [[Manninagh]]".len;
    const input = Text{ .bytes = page };
    const changed = Text{ .bytes = changed_page };
    var sibling: ?Located = null;
    const noun = Probe.observe(raw, input, &positions, &sibling) orelse return error.MissingNoun;
    const adjective = sibling orelse return error.MissingAdjective;
    try std.testing.expectEqual(.noun, noun.part.?);
    try std.testing.expectEqual(.adjective, adjective.part.?);
    try std.testing.expectEqual(root, noun.parent);
    try std.testing.expectEqual(root, adjective.parent);
    try std.testing.expectEqual(noun_at, noun.start);
    try std.testing.expectEqual(adjective_at, adjective.start);
    try std.testing.expectEqual(noun_end, noun.required_copy_end.?);
    try std.testing.expectEqual(page.len, adjective.required_copy_end.?);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Copy = struct { page_start: usize, owner_start: usize, len: usize };
    const copies = [_]Copy{
        .{ .page_start = 0, .owner_start = 0, .len = root },
        .{ .page_start = root, .owner_start = root, .len = page.len - root },
    };
    const proofs = [_]Located{ noun, adjective };
    const whole = try project(a, &proofs, "ga", "Irish", page, input, &copies);
    try std.testing.expectEqual(@as(usize, 2), whole.len);
    try std.testing.expectEqual(noun_at + 3, whole[0].child_title);
    try std.testing.expectEqual(adjective_at + 3, whole[1].child_title);
    try std.testing.expect((try project(a, &proofs, "gd", "Scottish Gaelic", page, input, &copies)).len == 0);
    var short = copies;
    short[1].len -= 1;
    const clipped = try project(a, &proofs, "ga", "Irish", page, Text{ .bytes = page[0 .. page.len - 1] }, &short);
    try std.testing.expectEqual(@as(usize, 1), clipped.len);
    try std.testing.expectEqual(.noun, clipped[0].part);
    const tainted = Text{ .bytes = page, .lost_missing_range = true };
    try std.testing.expect((try project(a, &proofs, "ga", "Irish", page, tainted, &copies)).len == 0);
    try std.testing.expect(Probe.observe(raw, tainted, &positions, &sibling) == null and sibling == null);
    try std.testing.expect(Probe.observe(raw, input, positions[0..2], &sibling) == null and sibling == null);

    // Only the terminal target changes. Equal lengths keep every heading and copy offset fixed.
    try std.testing.expectEqual(page.len, changed_page.len);
    const mismatched_noun = Probe.observe(raw, changed, &positions, &sibling) orelse return error.LostNoun;
    try std.testing.expectEqualDeep(noun, mismatched_noun);
    try std.testing.expect(sibling == null);
    const changed_noun = Probe.observe(changed_raw, changed, &positions, &sibling) orelse return error.LostNoun;
    const changed_adjective = sibling orelse return error.MissingChangedAdjective;
    try std.testing.expectEqualDeep(noun, changed_noun);
    try std.testing.expectEqual(.adjective, changed_adjective.part.?);
    try std.testing.expectEqual(adjective_at, changed_adjective.start);
    try std.testing.expectEqual(changed_page.len, changed_adjective.required_copy_end.?);
    const changed_proofs = [_]Located{ changed_noun, changed_adjective };
    const matched = try project(a, &changed_proofs, "ga", "Irish", changed_page, changed, &copies);
    try std.testing.expectEqual(@as(usize, 2), matched.len);
    try std.testing.expectEqual(.adjective, matched[1].part);
    const borrowed = try project(a, &changed_proofs, "ga", "Irish", changed_page, input, &copies);
    try std.testing.expectEqual(@as(usize, 1), borrowed.len);
    try std.testing.expectEqual(.noun, borrowed[0].part);
    try std.testing.expectEqual(noun_at + 3, borrowed[0].child_title);
}
test "Manx Polish drzewo parser accepts one or two neuter gloss links" {
    const start = "{{=pl=}}\n{{-noun-}}\n{{pn}} ";
    const neuter = "{{n}}";
    const plural = " ({{p}}: '''[[drzewa]]''')\n";
    const gloss = "# [[billey]]";
    const positive = [_]struct { article: []const u8, plural: []const u8, sense: []const u8 }{
        .{ .article = start ++ neuter ++ plural ++ gloss, .plural = "drzewa", .sense = gloss },
        .{
            .article = start ++ neuter ++ " ({{p}}: '''[[miasta]]''')\n# [[balley]], [[ard-valley]]",
            .plural = "miasta",
            .sense = "# [[balley]], [[ard-valley]]",
        },
    };
    for (positive) |example| {
        const noun = polishNeuterLinkedNoun(example.article) orelse return error.MissingPolishNeuterNoun;
        try std.testing.expectEqualStrings(example.plural, noun.plural);
        try std.testing.expectEqualStrings(example.sense, noun.sense);
    }

    const head = start ++ neuter ++ plural;
    inline for (.{
        "# [[north, south]]", // A comma-space inside one target stays outside the recipe.
        "# [[billey|tree]]",
        "# [[billey#section]]",
        "# [[billey]], ",
        "# [[billey]], [[balley]], [[other]]",
        "# [[billey]]\n# [[other]]",
        "# [[billey]]\n",
        "# [[billey\t]]",
        "# [[]]",
    }) |sense| {
        try std.testing.expect(polishNeuterLinkedNoun(head ++ sense) == null);
    }
    for ([_][]const u8{
        start ++ plural ++ gloss,
        start ++ "{{m}}" ++ plural ++ gloss,
        start ++ "{{f}}" ++ plural ++ gloss,
        start ++ "{{n|}}" ++ plural ++ gloss,
        start ++ "''n''" ++ plural ++ gloss,
        start ++ neuter ++ " ({{p}}: '''[[drzewa|drzewa]]''')\n" ++ gloss,
        start ++ neuter ++ " (''ylrey'': '''[[drzewa]]''')\n" ++ gloss,
    }) |article| {
        try std.testing.expect(polishNeuterLinkedNoun(article) == null);
    }
}
// Source-only distinct observer/project control. No provider/caller/Worker qualification.
test "Manx Polish neuter observer and project require synthetic headings and complete owner copies" {
    const providers = [_]struct { name: []const u8, body: []const u8, sha256: []const u8 }{
        .{ .name = "=pl=", .body = "__NOEDITSECTION__<includeonly>[[Category:{{pl}}]]</includeonly>\n=={{pl}}==", .sha256 = "6408c097e7e46db903a52bcb8cded732f29404478bb23c90068db59e7ad42744" },
        .{ .name = "pl", .body = "Polynnish", .sha256 = "18056dae41ddd7db62b41311666191224973ad840d407c20fb57de724eba95a9" },
        .{ .name = "n", .body = "''n''", .sha256 = "50c03d7d3db3e180b47993bab30e3adf2ed063e24e8fb4c6130642b17405f03c" },
        .{ .name = "-noun-", .body = "__NOEDITSECTION__\n===Ennymockle===<noinclude>\n\n[[Ronney:Clowanyn|noun]]\n</noinclude>", .sha256 = "6b7ae8be7eb32124ff49a1a5a4b41c53169bca01d62a803407cdc6d85e932323" },
        .{ .name = "pn", .body = "'''{{PAGENAME}}'''", .sha256 = "0c0f79764f886cd5c204a1d30e16ff3ef61ccfc5f156a20eedd99136702b4183" },
        .{ .name = "p", .body = "''ylrey''", .sha256 = "5d1ddd1a94187d548123a785d42c72ad0ab509fc7462b94b82361df11188bcc0" },
    };
    const fixtures = [_]struct { title: []const u8, raw: []const u8, page: []const u8 }{
        .{ .title = "drzewo", .raw = "{{=pl=}}\n{{-noun-}}\n{{pn}} {{n}} ({{p}}: '''[[drzewa]]''')\n# [[billey]]", .page = "__NOEDITSECTION__[[Category:Polynnish]]\n==Polynnish==\n__NOEDITSECTION__\n===Ennymockle===\n'''drzewo''' ''n'' (''ylrey'': '''[[drzewa]]''')\n# [[billey]]" },
        .{ .title = "miasto", .raw = "{{=pl=}}\n{{-noun-}}\n{{pn}} {{n}} ({{p}}: '''[[miasta]]''')\n# [[balley]], [[ard-valley]]", .page = "__NOEDITSECTION__[[Category:Polynnish]]\n==Polynnish==\n__NOEDITSECTION__\n===Ennymockle===\n'''miasto''' ''n'' (''ylrey'': '''[[miasta]]''')\n# [[balley]], [[ard-valley]]" },
    };

    const Text = struct {
        bytes: []const u8,
        unknown: bool = false,
        lost_missing_range: bool = false,
        ranges: []const u8 = "",
        literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "",
        generated_source: ?[]const u8 = null,
    };
    const Scope = struct {
        page_html_source: ?[]const u8,
        page_wiki_scope_complete: bool = true,
        page_wiki_openings: []const usize,
        page_wiki_all_openings: []const usize,
    };
    const Copy = struct { page_start: usize, owner_start: usize, len: usize };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // These dated strings are fixture provenance, not provider minting or loader coverage.
    for (providers) |provider| {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(provider.body, &hash, .{});
        try std.testing.expectEqualStrings(provider.sha256, &std.fmt.bytesToHex(hash, .lower));
    }
    for (fixtures) |fixture| {
        const page = fixture.page;
        const input = Text{ .bytes = page };
        const body = polishNeuterLinkedNoun(fixture.raw) orelse return error.InvalidAuthenticPolishFixture;
        const root = std.mem.indexOf(u8, page, "==Polynnish==").?;
        const child = std.mem.indexOf(u8, page, "===Ennymockle===").?;
        const roots = [_]usize{root};
        const all = [_]usize{ root, child };
        // SYNTHETIC heading observations, bound to this exact returned/prepared page.
        const scope = Scope{ .page_html_source = page, .page_wiki_openings = &roots, .page_wiki_all_openings = &all };
        const found = try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, scope);
        try std.testing.expectEqual(@as(usize, 2), found.len);
        try std.testing.expectEqual(Language.pl, found[0].language);
        try std.testing.expectEqual(root, found[0].parent);
        try std.testing.expectEqual(root, found[0].start);
        try std.testing.expectEqual(root + "==Polynnish==".len, found[0].end);
        try std.testing.expect(found[0].part == null);
        try std.testing.expectEqual(Language.pl, found[1].language);
        try std.testing.expectEqual(root, found[1].parent);
        try std.testing.expectEqual(child, found[1].start);
        try std.testing.expectEqual(child + "===Ennymockle===".len, found[1].end);
        try std.testing.expectEqual(Part.noun, found[1].part.?);
        try std.testing.expect(found[1].copy_through_body);

        const local = Text{ .bytes = page[root..] };
        const complete = Copy{ .page_start = root, .owner_start = 0, .len = local.bytes.len };
        const owned = try project(a, found, "pl", "Polish", page, local, &[_]Copy{complete});
        try std.testing.expectEqual(@as(usize, 1), owned.len);
        try std.testing.expectEqual(Language.pl, owned[0].language);
        try std.testing.expectEqual(Part.noun, owned[0].part);
        try std.testing.expectEqual(@as(usize, 2), owned[0].parent_title);
        try std.testing.expectEqual(child - root + 3, owned[0].child_title);
        try std.testing.expect(owned[0].source.ptr == local.bytes.ptr and owned[0].source.len == local.bytes.len);
        try std.testing.expectEqualSlices(u8, local.bytes, owned[0].source);
        // A split before H2 is harmless. The complete owner still occupies one range.
        const prefix = Copy{ .page_start = 0, .owner_start = 0, .len = root };
        const owner = Copy{ .page_start = root, .owner_start = root, .len = page.len - root };
        const prefix_split = try project(a, found, "pl", "Polish", page, input, &[_]Copy{ prefix, owner });
        try std.testing.expectEqual(@as(usize, 1), prefix_split.len);
        try std.testing.expectEqual(child + 3, prefix_split[0].child_title);
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "gd", "Scottish Gaelic", page, local, &[_]Copy{complete})).len);
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polynnish", page, local, &[_]Copy{complete})).len);

        var clipped = complete;
        clipped.len -= 1;
        const clipped_local = Text{ .bytes = local.bytes[0 .. local.bytes.len - 1] };
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, clipped_local, &[_]Copy{clipped})).len);
        const inner_split = [_]Copy{
            .{ .page_start = root, .owner_start = 0, .len = child - root },
            .{ .page_start = child, .owner_start = child - root, .len = page.len - child },
        };
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, local, &inner_split)).len);
        const no_parent = Copy{ .page_start = root + 1, .owner_start = 1, .len = local.bytes.len - 1 };
        const outside_local = Copy{ .page_start = root, .owner_start = std.math.maxInt(usize), .len = local.bytes.len };
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, local, &[_]Copy{no_parent})).len);
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, local, &[_]Copy{outside_local})).len);
        try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, local, &[_]Copy{ complete, complete })).len);

        // Isolate each authored field. A missing plural check or missing gloss check must fail independently.
        const plural = if (std.mem.eql(u8, fixture.title, "drzewo")) "miasta" else "drzewa";
        const gloss = if (std.mem.eql(u8, fixture.title, "drzewo")) "balley" else "billey";
        const first = if (std.mem.eql(u8, fixture.title, "drzewo")) "billey" else "balley";
        for ([_]bool{ true, false }) |plural_only| {
            const old_field = if (plural_only) body.plural else first;
            const new_field = if (plural_only) plural else gloss;
            const changed_raw = try std.mem.replaceOwned(u8, a, fixture.raw, old_field, new_field);
            const changed_page = try std.mem.replaceOwned(u8, a, page, old_field, new_field);
            const changed_body = polishNeuterLinkedNoun(changed_raw) orelse return error.InvalidChangedPolishFixture;
            const changed = Text{ .bytes = changed_page };
            const changed_root = std.mem.indexOf(u8, changed_page, "==Polynnish==").?;
            const changed_child = std.mem.indexOf(u8, changed_page, "===Ennymockle===").?;
            const changed_roots = [_]usize{changed_root};
            const changed_all = [_]usize{ changed_root, changed_child };
            const changed_scope = Scope{ .page_html_source = changed_page, .page_wiki_openings = &changed_roots,
                .page_wiki_all_openings = &changed_all };
            // Each body/output mismatch preserves a mutually consistent returned/prepared/scope triple.
            try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, changed_body, input, input, scope)).len);
            try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, changed, changed, changed_scope)).len);
            const changed_found = try observePolishNeuterLinkedNoun(a, fixture.title, changed_body, changed, changed, changed_scope);
            try std.testing.expectEqual(@as(usize, 2), changed_found.len);
            const changed_local = Text{ .bytes = changed_page[changed_root..] };
            const changed_copy = Copy{ .page_start = changed_root, .owner_start = 0, .len = changed_local.bytes.len };
            const changed_owned = try project(a, changed_found, "pl", "Polish", changed_page, changed_local, &[_]Copy{changed_copy});
            try std.testing.expectEqual(@as(usize, 1), changed_owned.len);
            try std.testing.expectEqual(changed_child - changed_root + 3, changed_owned[0].child_title);
            try std.testing.expectEqualSlices(u8, changed_local.bytes, changed_owned[0].source);
            try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, changed_local, &[_]Copy{complete})).len);
            try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, changed, input, scope)).len);
        }

        for ([_]Text{
            .{ .bytes = page, .unknown = true }, .{ .bytes = page, .lost_missing_range = true },
            .{ .bytes = page, .ranges = "synthetic" }, .{ .bytes = page, .literal_curly_ranges = "synthetic" },
            .{ .bytes = page, .generated_links = "synthetic" }, .{ .bytes = page, .generated_source = page },
        }) |tainted| {
            // All flags/ranges are explicitly SYNTHETIC ordinary() refusal observations.
            try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, tainted, input, scope)).len);
            try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, tainted, scope)).len);
            var bad_local = tainted;
            bad_local.bytes = local.bytes;
            try std.testing.expectEqual(@as(usize, 0), (try project(a, found, "pl", "Polish", page, bad_local, &[_]Copy{complete})).len);
        }
        var bad = scope;
        bad.page_html_source = try a.dupe(u8, page);
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        bad = scope; bad.page_html_source = page[0 .. page.len - 1];
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        bad = scope; bad.page_wiki_scope_complete = false;
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        bad = scope; bad.page_wiki_openings = &all;
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        bad = scope; bad.page_wiki_all_openings = &roots;
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        bad = scope; bad.page_wiki_all_openings = &.{ root, child + 1 };
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        bad = scope; bad.page_wiki_all_openings = &.{ root, child, page.len };
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, input, input, bad)).len);
        const short_page = Text{ .bytes = page[0 .. page.len - 1] };
        bad = scope; bad.page_html_source = short_page.bytes;
        try std.testing.expectEqual(@as(usize, 0), (try observePolishNeuterLinkedNoun(a, fixture.title, body, short_page, short_page, bad)).len);
    }
}

test "Bulgarian pair component binds the first noun copy to independently matched Russian heads and senses" {
    const Section = @import("language_source.zig").Section;
    const Text = struct {
        bytes: []const u8,
        unknown: bool = false,
        lost_missing_range: bool = false,
        ranges: []const u8 = "",
        literal_curly_ranges: []const u8 = "",
        generated_links: []const u8 = "",
        generated_source: ?[]const u8 = null,
    };
    const Pair = struct {
        src: [2]Section,
        dst: [2]Section,
        roots: [2]usize,
        openings: [4]usize,

        fn init(raw: []const u8, page: []const u8) @This() {
            const split = std.mem.indexOf(u8, raw, "{{=ru=}}").?;
            const bg = std.mem.indexOf(u8, page, "==Bulgeyrish==").?;
            const ru = std.mem.indexOf(u8, page, "==Rooshish==").?;
            const noun = "===Ennymockle===";
            return .{
                .src = .{ .{ .heading = "bg", .source = raw[0..split] }, .{ .heading = "ru", .source = raw[split..] } },
                .dst = .{ .{ .heading = "Bulgeyrish", .source = page[bg..ru] }, .{ .heading = "Rooshish", .source = page[ru..] } },
                .roots = .{ bg, ru },
                .openings = .{ bg, std.mem.indexOfPos(u8, page, bg, noun).?, ru, std.mem.indexOfPos(u8, page, ru, noun).? },
            };
        }
        fn observe(self: *const @This(), roles: u64, title: []const u8, raw: []const u8, returned: Text, prepared: Text) ?Located {
            // Synthetic scope in the supplied page's byte domain.
            const scope = .{ .page_html_source = @as(?[]const u8, prepared.bytes), .page_wiki_scope_complete = true,
                .page_wiki_openings = @as([]const usize, self.roots[0..]), .page_wiki_all_openings = @as([]const usize, self.openings[0..]) };
            return bulgarianRussianNoun(roles, title, raw, returned, prepared, scope, &self.src, &self.dst);
        }
    };
    const roles = VerbRole.noun.bit() | VerbRole.pn.bit() | VerbRole.f.bit();
    try std.testing.expect(declared("{{=bg=}}") == null and regionalBanner(.bg) == null);
    try std.testing.expect(std.meta.stringToEnum(VerbRole, "bg") == null and std.meta.stringToEnum(VerbRole, "ru") == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ .{ "гора", "gorá", "keyll", "gorá", "slieau" }, .{ "птица", "ptíca", "ushag", "ptítsa", "ushag" } }) |c| {
        const head = "\n{{-noun-}}\n{{pn}} (";
        const sense = ") {{f}}\n# [[";
        const bg_raw = "{{=bg=}}" ++ head ++ c[1] ++ sense ++ c[2] ++ "]]\n\n";
        const raw_to_ru_head = bg_raw ++ "{{=ru=}}" ++ head;
        const raw = raw_to_ru_head ++ c[3] ++ sense ++ c[4] ++ "]]";
        const line = "\n__NOEDITSECTION__\n===Ennymockle===\n'''" ++ c[0] ++ "''' (";
        const def = ") ''bwo.''\n# [[";
        const bg_page = "__NOEDITSECTION__[[Category:Bulgeyrish]]\n==Bulgeyrish==" ++ line ++ c[1] ++ def ++ c[2] ++ "]]";
        const page_to_ru_head = bg_page ++ "\n\n__NOEDITSECTION__[[Category:Rooshish]]\n==Rooshish==" ++ line;
        const page = page_to_ru_head ++ c[3] ++ def ++ c[4] ++ "]]";
        const input = Text{ .bytes = page };
        const pair = Pair.init(raw, page);
        const proof = pair.observe(roles, c[0], raw, input, input) orelse return error.MissingBulgarianNoun;
        try std.testing.expectEqual(.bg, proof.language);
        try std.testing.expectEqual(.noun, proof.part.?);
        try std.testing.expectEqual(pair.roots[0], proof.parent);
        try std.testing.expectEqual(pair.openings[1], proof.start);
        try std.testing.expectEqual(bg_page.len, proof.required_copy_end.?);
        for ([_]VerbRole{ .noun, .pn, .f }) |role|
            try std.testing.expect(pair.observe(roles & ~role.bit(), c[0], raw, input, input) == null);
        const tainted = Text{ .bytes = page, .lost_missing_range = true };
        try std.testing.expect(pair.observe(roles, c[0], raw, tainted, input) == null);
        try std.testing.expect(pair.observe(roles, c[0], raw, input, tainted) == null);
        const Copy = struct { page_start: usize, owner_start: usize, len: usize };
        const bg = pair.roots[0];
        const local = Text{ .bytes = page[bg..bg_page.len] };
        const full = Copy{ .page_start = bg, .owner_start = 0, .len = local.bytes.len };
        const found = try project(a, &.{proof}, "bg", "Bulgarian", page, local, &[_]Copy{full});
        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expectEqual(proof.start - bg + 3, found[0].child_title);
        try std.testing.expect((try project(a, &.{proof}, "ru", "Russian", page, local, &[_]Copy{full})).len == 0);
        var cut = full;
        cut.len -= 1;
        try std.testing.expect((try project(a, &.{proof}, "bg", "Bulgarian", page, local, &[_]Copy{cut})).len == 0);

        // Change only the Russian gloss for гора and only the Russian transliteration for птица.
        const changed_raw = raw_to_ru_head ++ c[1] ++ sense ++ c[2] ++ "]]";
        const changed_page = page_to_ru_head ++ c[1] ++ def ++ c[2] ++ "]]";
        const changed = Text{ .bytes = changed_page };
        try std.testing.expect(!std.mem.eql(u8, raw, changed_raw));
        try std.testing.expect(Pair.init(changed_raw, page).observe(roles, c[0], changed_raw, input, input) == null);
        try std.testing.expect(Pair.init(raw, changed_page).observe(roles, c[0], raw, changed, changed) == null);
        const matched = Pair.init(changed_raw, changed_page).observe(roles, c[0], changed_raw, changed, changed) orelse return error.LostBulgarianNoun;
        try std.testing.expectEqualDeep(proof, matched);
    }
}
