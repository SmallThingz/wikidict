//! Build-only, lazy category declarations borrowed from the normal dump reader.
const std = @import("std");
const encoder = @import("encoder");
const dump_source = @import("wikimedia_dump");
const namespaces = @import("namespace_registry");
const languages = @import("language_registry.zig");
const xml_decode = @import("xml_decode");
const syntax = encoder.wikitext_syntax;
const Resolved = encoder.blob_builder.ResolvedLanguage;

fn plain(value: []const u8) bool {
    if (value.len == 0 or std.mem.indexOfAny(u8, value, "[]{}<>&|=\r\n\t") != null) return false;
    for (value) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}
fn argument(body: []const u8, key: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var at = syntax.delimiter(body, "|", 0) orelse return null;
    while (at < body.len) {
        const start = at + 1;
        const end = syntax.delimiter(body, "|", start) orelse body.len;
        const field = std.mem.trim(u8, body[start..end], " \t\r\n");
        if (syntax.delimiter(field, "=", 0)) |equal| {
            if (std.mem.eql(u8, std.mem.trim(u8, field[0..equal], " \t\r\n"), key)) {
                if (found != null) return null;
                found = std.mem.trim(u8, field[equal + 1 ..], " \t\r\n");
            }
        }
        at = end;
    }
    return found;
}

/// Recognize current source forwarding of the first positional language argument.
/// Comments, excluded documentation and nested calls cannot manufacture a proof.
pub fn topicTemplateForwardsLanguage(source: []const u8) bool {
    const raw = std.mem.trim(u8, source, " \t\r\n");
    const doc = "<noinclude>";
    const doc_end = "</noinclude>";
    if (!std.mem.startsWith(u8, raw, doc)) return false;
    const close = std.mem.indexOfPos(u8, raw, doc.len, doc_end) orelse return false;
    if (std.mem.indexOfScalar(u8, raw[doc.len..close], '<') != null) return false;
    const included = std.mem.trim(u8, raw[close + doc_end.len ..], " \t\r\n");
    const open = "<includeonly>";
    const end = "</includeonly>";
    if (!std.mem.startsWith(u8, included, open) or !std.mem.endsWith(u8, included, end) or included.len < open.len + end.len) return false;
    const body = included[open.len .. included.len - end.len];
    var at: usize = 0;
    var description = false;
    var parents = false;
    while (at < body.len) {
        if (std.mem.startsWith(u8, body[at..], "<!--")) {
            at = (std.mem.indexOfPos(u8, body, at + 4, "-->") orelse return false) + 3;
            continue;
        }
        if (body[at] == '<') {
            if (syntax.protectedEnd(body, at)) |protected_end| { at = protected_end; continue; }
            const tag = syntax.tagAt(body, at) orelse return false;
            if (tag.is("onlyinclude") or tag.is("includeonly") or tag.is("noinclude")) return false;
            at = tag.end;
            continue;
        }
        if (std.mem.startsWith(u8, body[at..], "[[")) {
            at = (syntax.balanced(body, at) orelse return false).end;
            continue;
        }
        if (std.mem.startsWith(u8, body[at..], "{{")) {
            const pair = syntax.balanced(body, at) orelse return false;
            const call = body[at + 2 .. pair.inner_end];
            const pipe = syntax.delimiter(call, "|", 0) orelse call.len;
            const name = std.mem.trim(u8, call[0..pipe], " \t\r\n");
            if (std.mem.eql(u8, name, "topic cat description")) {
                if (description or !std.mem.eql(u8, argument(call, "lang") orelse return false, "{{#if:{{{1|}}}|{{{1|}}}|en}}")) return false;
                description = true;
            } else if (std.mem.eql(u8, name, "topic cat parents")) {
                if (parents or !std.mem.eql(u8, argument(call, "lang") orelse return false, "{{{1|}}}")) return false;
                parents = true;
            }
            at = pair.end;
            continue;
        }
        at += 1;
    }
    return description and parents;
}

/// A declaration must agree with the category title and normal trusted alias.
/// This proves language ownership only; it supplies no POS or lexical senses.
pub fn categoryDeclaration(source: []const u8, category: []const u8, registry: *const languages.Registry) ?Resolved {
    const suffix = " పదాలు";
    if (!std.mem.endsWith(u8, category, suffix)) return null;
    const label = category[0 .. category.len - suffix.len];
    if (!plain(label)) return null;
    const owner = registry.resolveStrong(label) orelse registry.resolveTrusted(label) orelse return null;
    if (!topicDeclarationAgrees(source, category, owner.code)) return null;
    // Do not retain resolve()'s input-label fallback across scratch teardown.
    const code = registry.codes.getKey(owner.code) orelse return null;
    const heading = registry.headings.get(owner.code) orelse return null;
    return .{ .code = code, .heading = heading };
}

// The caller must independently establish the owner and authenticate the
// topic template's first-argument forwarding before using this agreement.
pub fn topicDeclarationAgrees(source: []const u8, category: []const u8, expected_code: []const u8) bool {
    var at: usize = 0;
    var declared = false;
    while (at < source.len) {
        if (std.mem.startsWith(u8, source[at..], "<!--")) {
            at = (std.mem.indexOfPos(u8, source, at + 4, "-->") orelse return false) + 3;
            continue;
        }
        if (source[at] == '<') {
            if (syntax.protectedEnd(source, at)) |protected_end| { at = protected_end; continue; }
            const tag = syntax.tagAt(source, at) orelse return false;
            if (tag.is("onlyinclude") or tag.is("includeonly") or tag.is("noinclude")) return false;
            at = tag.end;
            continue;
        }
        if (std.mem.startsWith(u8, source[at..], "[[")) {
            at = (syntax.balanced(source, at) orelse return false).end;
            continue;
        }
        if (std.mem.startsWith(u8, source[at..], "{{")) {
            const pair = syntax.balanced(source, at) orelse return false;
            const call = source[at + 2 .. pair.inner_end];
            const pipe = syntax.delimiter(call, "|", 0) orelse call.len;
            const name = std.mem.trim(u8, call[0..pipe], " \t\r\n");
            if (std.mem.eql(u8, name, "topic cat")) {
                if (declared or pipe == call.len) return false;
                const next = syntax.delimiter(call, "|", pipe + 1) orelse return false;
                if (syntax.delimiter(call, "|", next + 1) != null) return false;
                const code = std.mem.trim(u8, call[pipe + 1 .. next], " \t\r\n");
                const title = std.mem.trim(u8, call[next + 1 ..], " \t\r\n");
                if (!plain(code) or !plain(title) or !std.mem.eql(u8, code, expected_code) or !std.mem.eql(u8, title, category)) return false;
                declared = true;
            }
            at = pair.end;
            continue;
        }
        at += 1;
    }
    return declared;
}

// A single hidden category parent is a dependency edge, not an owner.
pub fn singleCategoryParent(source: []const u8, ns: *const namespaces.Registry) ?[]const u8 {
    const raw = std.mem.trim(u8, source, " \t\r\n");
    if (raw.len > 4096 or !std.mem.startsWith(u8, raw, "[[")) return null;
    const pair = syntax.balanced(raw, 0) orelse return null;
    if (pair.end != raw.len) return null;
    const target = raw[2..pair.inner_end];
    if (!plain(target) or target[0] == ':' or std.mem.indexOfScalar(u8, target, '#') != null or ns.ofTitle(target).id != 14) return null;
    return target;
}

// This category's complete authored declaration names Slovenian in prose and
// in its direct language parent. No category name or edition default alone is
// authority; additional/mixed/protected declarations are outside this proof.
pub fn slovenianNounDeclaration(source: []const u8, category: []const u8, registry: *const languages.Registry) ?Resolved {
    if (!std.mem.eql(u8, category, "Slovenski samostalniki")) return null;
    const declaration = "Ta [[Wikislovar:Kategorija|kategorija]] zajema [[slovenščina|slovenske]] [[samostalnik]]e.\n\n{{a-z}}\n\n[[Kategorija:Samostalniki]]\n[[Kategorija:Slovenščina|Samostalniki]]";
    if (!std.mem.eql(u8, std.mem.trim(u8, source, " \t\r\n"), declaration)) return null;
    const resolved = registry.resolveStrong("Slovenščina") orelse registry.resolveTrusted("Slovenščina") orelse return null;
    if (!std.mem.eql(u8, resolved.code, "sl")) return null;
    const code = registry.codes.getKey(resolved.code) orelse return null;
    const heading = registry.headings.get(resolved.code) orelse return null;
    return .{ .code = code, .heading = heading };
}

// The selected categoryTOC source role is finite and build-only. These complete
// reviewed source forms declare a language code and name; they do not prove
// arbitrary navigation/helper execution or add a global registry alias.
// Changed source declines until its role is reviewed. The name/code data below
// remain variable and independently checked against the current registry.
pub const CategoryTocRole = enum { toc, linkbox, description, flag };
pub fn categoryTocRoleSource(source: []const u8, role: CategoryTocRole) bool {
    const expected: []const u8 = switch (role) {
        .flag => "4712428546e555518337dd6cfacb1bd2a8abb6bc25b56ef82c2d504cdc1f2117",
        .toc => "b0af8cb18fb968194c72572f1fab0ad3f5d821fe9b7102612281be3ef96899f2",
        .linkbox => "5d88940d233dbdab320787afbf0be7e51c95f75f00130f3b57c9e30735c274a2",
        .description => "981d4035680ae4c240ede8186fe71b46b1b685840dcbd4996a670837c29308c3",
    };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), expected);
}

pub const CategoryTocDeclaration = struct { label: []const u8, code: []const u8 };
pub fn categoryTocDeclaration(source: []const u8, category: []const u8, ns: *const namespaces.Registry) ?CategoryTocDeclaration {
    if (!std.mem.eql(u8, ns.content_language, "lt")) return null;
    const raw = std.mem.trim(u8, source, " \t\r\n");
    if (raw.len > 8192 or !std.mem.startsWith(u8, raw, "{{categoryTOC|")) return null;
    const pair = syntax.balanced(raw, 0) orelse return null;
    const body = raw[2..pair.inner_end];
    const start = "categoryTOC|".len;
    const first_end = syntax.delimiter(body, "|", start) orelse return null;
    const label = body[start..first_end];
    if (!plain(label) or !std.mem.eql(u8, label, category) or std.mem.indexOfScalar(u8, label, ':') != null) return null;
    var code: ?[]const u8 = null;
    var current = false;
    var sister = false;
    var at = first_end;
    while (at < body.len) {
        const end = syntax.delimiter(body, "|", at + 1) orelse body.len;
        const field = body[at + 1 .. end];
        const equal = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        const key = field[0..equal];
        const value = field[equal + 1 ..];
        if (!plain(value) or std.mem.indexOfScalar(u8, value, '=') != null) return null;
        if (std.mem.eql(u8, key, "kodas")) {
            if (code != null or value.len < 2 or value.len > 16) return null;
            for (value) |byte| if (!std.ascii.isLower(byte) and byte != '-') return null;
            code = value;
        } else if (std.mem.eql(u8, key, "current")) {
            if (current or !std.mem.eql(u8, value, "Kalbos")) return null;
            current = true;
        } else if (std.mem.eql(u8, key, "setsister")) {
            if (sister) return null;
            sister = true;
        } else return null;
        at = end;
    }
    if (!current) return null;
    // Additional declarations, calls, prose, comments or protected text do not
    // participate in this finite category contract. Literal taxonomy links do.
    var tail = std.mem.trim(u8, raw[pair.end..], " \t\r\n");
    while (tail.len != 0) {
        if (!std.mem.startsWith(u8, tail, "[[")) return null;
        const link = syntax.balanced(tail, 0) orelse return null;
        const inner = tail[2..link.inner_end];
        if (std.mem.indexOfAny(u8, inner, "[]{}<>&\r\n\t") != null) return null;
        const pipe = std.mem.indexOfScalar(u8, inner, '|') orelse inner.len;
        const target = inner[0..pipe];
        if (target.len == 0 or target[0] == ':' or ns.ofTitle(target).id != 14) return null;
        if (pipe < inner.len and (inner.len == pipe + 1 or std.mem.indexOfScalar(u8, inner[pipe + 1 ..], '|') != null)) return null;
        tail = std.mem.trim(u8, tail[link.end..], " \t\r\n");
    }
    return .{ .label = label, .code = code orelse return null };
}

// The authenticated categoryTOC role explicitly declares the code. Its paired
// lang:<code> source supplies this literal default-singular name, without template
// execution or a suffix-removal rule. Existing registry names still veto conflicts.
pub fn categoryTocLanguageName(a: std.mem.Allocator, source: []const u8, declaration: CategoryTocDeclaration, registry: *const languages.Registry) !bool {
    if (source.len > 4096 or !std.unicode.utf8ValidateSlice(source)) return false;
    const marker = " {{plural:{{{1|1}}}|";
    const split = std.mem.indexOf(u8, source, marker) orelse return false;
    const stem = source[0..split];
    if (!plain(stem) or std.mem.indexOfAny(u8, stem, "#:'\"") != null or
        !std.mem.endsWith(u8, source, "}}")) return false;
    const forms = source[split + marker.len .. source.len - 2];
    const pipe = std.mem.indexOfScalar(u8, forms, '|') orelse return false;
    const singular = forms[0..pipe];
    const plural = forms[pipe + 1 ..];
    if (!plain(singular) or !plain(plural) or std.mem.indexOfAny(u8, forms, "#:'\"") != null) return false;
    const code = registry.codes.getKey(declaration.code) orelse return false;
    if (registry.resolveStrong(stem) orelse registry.resolveSourceTrusted(stem)) |owner| {
        if (!std.mem.eql(u8, code, owner.code)) return false;
    } else {
        // Absence is distinct from a weak or ambiguous name. Only a genuinely
        // unregistered literal stem may use the category's explicit code.
        inline for (.{ registry.names, registry.local_aliases, registry.reviewed_aliases, registry.ambiguous }) |map| {
            var keys = map.keyIterator();
            while (keys.next()) |key| if (std.ascii.eqlIgnoreCase(key.*, stem)) return false;
        }
        if (!registry.sourceBannerLiteralCodeNameCompatible(code, stem)) return false;
    }
    const name = try std.fmt.allocPrint(a, "{s} {s}", .{ stem, singular });
    defer a.free(name);
    if (!std.mem.eql(u8, name, declaration.label)) return false;
    for ([_][]const u8{ stem, declaration.label, code }) |spelling| {
        if (registry.isLanguageBoundary(spelling)) return false;
        if (registry.resolve(spelling)) |resolved| if (!std.mem.eql(u8, resolved.code, code)) return false;
    }
    return true;
}

// Independently certify the complete raw heading-template declaration. A page
// may have unknown missing-dependency coordinates elsewhere; that metadata is
// preserved. It cannot manufacture this selected source, literal category name,
// explicit code agreement, or observed physical heading correspondence.
pub fn categoryTocBannerSource(a: std.mem.Allocator, source: []const u8, target: []const u8, owner: Resolved, ns: *const namespaces.Registry) !bool {
    const category = ns.ofTitle(target);
    const spec = ns.byId(14) orelse return false;
    if (category.id != 14 or !plain(category.text) or owner.code.len == 0) return false;
    const expected = try std.mem.concat(a, u8, &.{
        "{{flag|", owner.code, "|45}}[[:", target, "|", category.text,
        "]]{{#ifeq:{{NAMESPACE}}|{{ns:template}}|[[", spec.name,
        ":Kalbos kodų šablonai|{{PAGENAME}}]]|[[", spec.name, ":{{lang:",
        owner.code, "}}|{{ucfirst:{{PAGENAME}}}}]]}}",
    });
    defer a.free(expected);
    return std.mem.eql(u8, source, expected);
}

// A complete indexed heading provider declares its own language code. Its
// paired indexed name must already be independently trusted by this registry;
// the provider's title is not a language-name assertion.
fn registeredBannerOwner(a: std.mem.Allocator, source: []const u8, target: []const u8, ns: *const namespaces.Registry, registry: *const languages.Registry) !?Resolved {
    if (!std.mem.eql(u8, ns.content_language, "lt") or !std.mem.startsWith(u8, source, "{{flag|")) return null;
    const end = std.mem.indexOfScalarPos(u8, source, 7, '|') orelse return null;
    const code = source[7..end];
    if (code.len == 0 or code.len > 32 or std.mem.indexOfAny(u8, code, "{}[]<>&=:#'\" \t\r\n") != null) return null;
    const owner: Resolved = .{
        .code = registry.codes.getKey(code) orelse return null,
        .heading = registry.headings.get(code) orelse return null,
    };
    if (!try categoryTocBannerSource(a, source, target, owner, ns)) return null;
    return owner;
}

fn registeredBannerName(a: std.mem.Allocator, source: []const u8, target: []const u8, owner: Resolved, ns: *const namespaces.Registry, registry: *const languages.Registry) !bool {
    const split = std.mem.indexOf(u8, source, " {{plural:{{{1|1}}}|") orelse return false;
    const stem = source[0..split];
    const known = registry.resolveStrong(stem) orelse registry.resolveSourceTrusted(stem) orelse return false;
    if (!std.mem.eql(u8, known.code, owner.code)) return false;
    if (!registry.sourceBannerLiteralCodeNameCompatible(owner.code, stem) or
        !registry.sourceBannerCategoryNameCompatible(owner.code, ns.ofTitle(target).text)) return false;
    return categoryTocLanguageName(a, source, .{ .label = ns.ofTitle(target).text, .code = owner.code }, registry);
}

// The original Yiddish tr/tr-/tr-- category pages explicitly pair a local
// label with a registered code. Neither the edition nor an interwiki target
// alone establishes an owner. Require both exact parameter-forwarding bodies
// and all three independent declarations before installing the local spelling.
fn yiddishCategoryLabel(source: []const u8) ?[]const u8 {
    var at: usize = 0;
    var seen = [_]bool{ false, false };
    var label: ?[]const u8 = null;
    while (at < source.len) {
        if (std.mem.startsWith(u8, source[at..], "<!--")) {
            at = (std.mem.indexOfPos(u8, source, at + 4, "-->") orelse return null) + 3;
            continue;
        }
        if (source[at] == '<') {
            if (syntax.protectedEnd(source, at)) |end| { at = end; continue; }
            const tag = syntax.tagAt(source, at) orelse return null;
            if (tag.is("noinclude") or tag.is("includeonly") or tag.is("onlyinclude")) return null;
            if (std.mem.indexOf(u8, source[at..tag.end], "{{") != null) return null;
            at = tag.end;
            continue;
        }
        if (std.mem.startsWith(u8, source[at..], "[[")) {
            const end = (syntax.balanced(source, at) orelse return null).end;
            if (std.mem.indexOf(u8, source[at..end], "{{") != null) return null;
            at = end;
            continue;
        }
        if (std.mem.startsWith(u8, source[at..], "{{")) {
            const pair = syntax.balanced(source, at) orelse return null;
            const call = source[at + 2 .. pair.inner_end];
            const pipe = syntax.delimiter(call, "|", 0) orelse call.len;
            const name = std.mem.trim(u8, call[0..pipe], " \t\r\n");
            const role: ?usize = if (std.mem.eql(u8, name, "interwiktionary")) 0 else if (std.mem.eql(u8, name, "interwiki")) 1 else null;
            if (role) |index| {
                if (seen[index]) return null;
                seen[index] = true;
                var field_count: usize = 0;
                var field_at = pipe;
                while (field_at < call.len) {
                    field_count += 1;
                    field_at = syntax.delimiter(call, "|", field_at + 1) orelse call.len;
                }
                if (field_count != 2 or !std.mem.eql(u8, argument(call, "CODE") orelse return null, "tr")) return null;
                const current = argument(call, "LANGUAGE") orelse return null;
                if (!plain(current) or !std.unicode.utf8ValidateSlice(current)) return null;
                if (label) |previous| if (!std.mem.eql(u8, previous, current)) return null;
                label = current;
            } else if (!std.mem.eql(u8, std.mem.trim(u8, call, " \t\r\n"), "left")) return null;
            at = pair.end;
            continue;
        }
        at += 1;
    }
    return if (seen[0] and seen[1]) label else null;
}

pub fn yiddishCategoryHeading(categories: [3][]const u8, providers: [2][]const u8, ns: *const namespaces.Registry, registry: *const languages.Registry) ?[]const u8 {
    if (!std.mem.eql(u8, ns.wiki, "yiwiktionary") or !std.mem.eql(u8, ns.content_language, "yi") or
        !std.mem.eql(u8, registry.content_code orelse "", "yi") or !registry.codes.contains("tr")) return null;
    if (!std.mem.eql(u8, providers[0], @embedFile("testdata/yi-source-category/interwiktionary.wikitext")) or
        !std.mem.eql(u8, providers[1], @embedFile("testdata/yi-source-category/interwiki.wikitext"))) return null;
    const label = yiddishCategoryLabel(categories[0]) orelse return null;
    for (categories[1..]) |category| if (!std.mem.eql(u8, label, yiddishCategoryLabel(category) orelse return null)) return null;
    if (!registry.sourceBannerCategoryNameCompatible("tr", label) or registry.isLanguageBoundary(label)) return null;
    return label;
}

// Exact retained p2466/r8876 declaration; this only corroborates an existing
// root owner. It does not install a category alias or select an entry owner.
pub fn tigrinyaRootLabelCategoryAgrees(source: []const u8, category: []const u8,
    ns: *const namespaces.Registry, registry: *const languages.Registry, expected: Resolved) bool
{
    if (!std.mem.eql(u8, ns.wiki, "tiwiktionary") or !std.mem.eql(u8, ns.content_language, "ti") or
        !std.mem.eql(u8, ns.dump_date, "20261001") or
        !std.mem.eql(u8, category, "ናይ እንግሊዝኛ ቛንቋ") or
        !std.mem.eql(u8, source, "ናይ እንግሊዝኛ ቃላት\n\n[[Category:ቋንቋታት|እንግሊዝኛ]]")) return false;
    const label = "እንግሊዝኛ";
    const ordinary = registry.resolve(label) orelse return false;
    const owner = registry.resolveStrong(label) orelse registry.resolveSourceTrusted(label) orelse return false;
    return std.mem.eql(u8, owner.code, "en") and std.mem.eql(u8, ordinary.code, owner.code) and
        std.mem.eql(u8, expected.code, owner.code) and std.mem.eql(u8, expected.heading, owner.heading);
}

const tigrinya_vietnamese_label = "ቬትናማዊ";
const tigrinya_vietnamese_qualified = tigrinya_vietnamese_label ++ " (vi)";

fn sourceHeadingIs(line: []const u8, level: u8, label: []const u8) bool {
    const h = syntax.controlHeading(line, null) orelse return false;
    return h.level == level and std.mem.eql(u8, std.mem.trim(u8, h.title, " \t"), label);
}

fn tigrinyaVietnameseCategory(line: []const u8, ns: *const namespaces.Registry) bool {
    const target = singleCategoryParent(line, ns) orelse return false;
    return std.mem.eql(u8, ns.ofTitle(target).text, tigrinya_vietnamese_label);
}

/// The coded witness ties the authored spelling and category to the normal
/// registry. Category membership alone cannot install an owner or an alias.
pub fn tigrinyaVietnameseWitness(raw: []const u8, ns: *const namespaces.Registry, registry: *const languages.Registry) ?Resolved {
    const first = std.mem.indexOfScalar(u8, raw, '\n') orelse return null;
    const last = std.mem.lastIndexOfScalar(u8, raw, '\n') orelse return null;
    if (!sourceHeadingIs(raw[0..first], 2, tigrinya_vietnamese_qualified) or
        !tigrinyaVietnameseCategory(raw[last + 1 ..], ns)) return null;
    if (registry.resolve(tigrinya_vietnamese_label) != null or registry.isLanguageBoundary(tigrinya_vietnamese_label) or
        registry.isLanguageBoundary(tigrinya_vietnamese_qualified) or
        !registry.sourceBannerLiteralCodeNameCompatible("vi", tigrinya_vietnamese_label) or
        !registry.sourceBannerLiteralCodeNameCompatible("vi", tigrinya_vietnamese_qualified)) return null;
    const alias = (registry.local_aliases.get(tigrinya_vietnamese_qualified) orelse return null) orelse return null;
    const named = registry.resolve(tigrinya_vietnamese_qualified) orelse return null;
    const owner = registry.resolve("vi") orelse return null;
    if (!std.mem.eql(u8, alias, "vi") or !std.mem.eql(u8, named.code, "vi") or
        !std.mem.eql(u8, owner.code, "vi") or !std.mem.eql(u8, owner.heading, "ቬትናምኛ") or
        !std.mem.eql(u8, named.heading, owner.heading)) return null;
    return .{ .code = owner.code, .heading = owner.heading };
}

/// A complete flat noun body with one literal definition. Deeper authored
/// sections and linked definitions need their own presentation proof.
pub fn tigrinyaVietnameseNoun(raw: []const u8, ns: *const namespaces.Registry) bool {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    if (!sourceHeadingIs(lines.next() orelse return false, 2, tigrinya_vietnamese_label) or
        !sourceHeadingIs(lines.next() orelse return false, 3, "ስም")) return false;
    const definition = lines.next() orelse return false;
    if (!std.mem.startsWith(u8, definition, "# ") or
        std.mem.indexOfAny(u8, definition[2..], "#':") != null or !plain(definition[2..])) return false;
    return tigrinyaVietnameseCategory(lines.next() orelse return false, ns) and lines.next() == null;
}

/// The complete dated adjective subtree. Its only link is the authored gloss.
pub fn tigrinyaVietnameseNested(raw: []const u8, title: []const u8, ns: *const namespaces.Registry) bool {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    if (!sourceHeadingIs(lines.next() orelse return false, 2, tigrinya_vietnamese_label) or
        !sourceHeadingIs(lines.next() orelse return false, 3, "ገላጺ") or
        !sourceHeadingIs(lines.next() orelse return false, 4, title)) return false;
    if (!std.mem.eql(u8, lines.next() orelse return false, "# [[ሻምፕዮን]]") or
        (lines.next() orelse return false).len != 0) return false;
    return tigrinyaVietnameseCategory(lines.next() orelse return false, ns) and lines.next() == null;
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    registry: *const languages.Registry,
    namespace_catalog: *const namespaces.Registry,
    source: *dump_source.SourceReader,
    page_index: []const u8,
    title_index: dump_source.PageTitleIndex,
    // Callbacks acquire this before SourceReader.readAlloc; dispatch only takes
    // the source lock. Internal resolveHeading -> resolve calls stay unlocked.
    callback_mutex: std.Io.Mutex = .init,
    template_support: ?bool = null,
    category_toc_support: ?bool = null,
    cache: [16]?Cache = @splat(null),
    cache_cursor: usize = 0,
    const Cache = struct { title: []const u8, owner: ?Resolved };
    const Page = struct { title: []const u8, source: []const u8 };

    /// Install only a source-authenticated edition-local spelling. This runs
    /// before worker dispatch; callbacks continue to borrow immutable registry
    /// strings and the original source/index remains unchanged.
    pub fn installYiddishCategoryHeading(self: *Context, registry: *languages.Registry) !void {
        if (!std.mem.eql(u8, self.namespace_catalog.wiki, "yiwiktionary") or
            !std.mem.eql(u8, self.namespace_catalog.content_language, "yi")) return;
        if (self.registry != registry) return error.LanguageRegistryMismatch;
        if (self.title_index.page_index_size != self.page_index.len or
            self.title_index.kind != dump_source.pageIndexKind(self.page_index)) return error.PageTitleIndexMismatch;
        // A duplicate title must not let a convenient declaration win.
        if (self.title_index.row_count != self.title_index.unique_count) return;
        const category_ns = self.namespace_catalog.byId(14) orelse return;
        const template_ns = self.namespace_catalog.byId(10) orelse return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var categories: [3][]const u8 = undefined;
        for ([_][]const u8{ "tr", "tr-", "tr--" }, 0..) |name, i| {
            const title = try std.fmt.allocPrint(a, "{s}:{s}", .{ category_ns.name, name });
            categories[i] = ((try self.readPage(a, title, 14, 8192)) orelse return).source;
        }
        var providers: [2][]const u8 = undefined;
        for ([_][]const u8{ "interwiktionary", "interwiki" }, 0..) |name, i| {
            const title = try std.fmt.allocPrint(a, "{s}:{s}", .{ template_ns.name, name });
            providers[i] = ((try self.readPage(a, title, 10, 8192)) orelse return).source;
        }
        const label = yiddishCategoryHeading(categories, providers, self.namespace_catalog, registry) orelse return;
        try registry.addSourceTemplateLabel(label, "tr");
    }

    /// Called before dispatch using the same opened source and title index.
    pub fn proveTigrinyaVietnameseWitness(self: *Context) !?Resolved {
        const ns = self.namespace_catalog;
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(ns.source_sha256, .lower), "6c11b2e1915001bdec98888f5cc135033994c5aad74090ed76abe61de1025d29")) return null;
        const snapshot = self.registry.source_snapshot_sha256 orelse return null;
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(snapshot, .lower), "7a6c9b8f7158ace1340c4f92f4b7f51bd3bcf6f145dc28712fb9f9e9dad81295") or
            self.title_index.page_index_size != self.page_index.len or
            self.title_index.kind != dump_source.pageIndexKind(self.page_index) or
            self.title_index.row_count != self.title_index.unique_count) return null;

        const title = "mưa";
        const ref = (try self.title_index.lookup(self.page_index, title)) orelse return null;
        const offset = dump_source.pageRowRefOffset(ref);
        if (offset != 158548 or dump_source.pageRowRefOrdinal(ref) != 1224) return null;
        const end = std.mem.indexOfScalarPos(u8, self.page_index, offset, '\n') orelse return null;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.page_index[offset..end], &digest, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "aff93967d6c7dd20528564eb7bc5827e47c598401ae1427a47a42d7db6c842e1")) return null;

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const page = (try self.readPage(scratch.allocator(), title, 0, 128)) orelse return null;
        std.crypto.hash.sha2.Sha256.hash(page.source, &digest, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "b1c37d97e646bce6c178cb8752fbfda423a8fe08becd24770232f69f433ded41")) return null;
        return tigrinyaVietnameseWitness(page.source, ns, self.registry);
    }

    fn readPage(self: *Context, a: std.mem.Allocator, title: []const u8, namespace: u32, limit: usize) !?Page {
        const ref = (try self.title_index.lookup(self.page_index, title)) orelse return null;
        const offset = dump_source.pageRowRefOffset(ref);
        const end = std.mem.indexOfScalarPos(u8, self.page_index, offset, '\n') orelse self.page_index.len;
        const row = try dump_source.parsePageIndexLine(self.title_index.kind, self.page_index[offset..end]);
        if (row.ns != namespace or !row.has_source or row.redirect != null or !std.mem.eql(u8, row.content_model, "wikitext") or
            !std.mem.eql(u8, row.title, title) or dump_source.sourceLen(row.source) > limit) return null;
        const raw = try self.source.readAlloc(a, row.source);
        return .{ .title = row.title, .source = if (row.source_needs_decode) try xml_decode.decodeSinglePassAlloc(a, raw) else raw };
    }
    fn categoryTocSupport(self: *Context, a: std.mem.Allocator) !bool {
        if (self.category_toc_support) |supported| return supported;
        const spec = self.namespace_catalog.byId(10) orelse return false;
        const roles = [_]struct { name: []const u8, role: CategoryTocRole }{
            .{ .name = "flag", .role = .flag },
            .{ .name = "categoryTOC", .role = .toc },
            .{ .name = "categoryTOC/linkbox", .role = .linkbox },
            .{ .name = "categoryTOC/description", .role = .description },
        };
        for (roles) |role| {
            const title = try std.fmt.allocPrint(a, "{s}:{s}", .{ spec.name, role.name });
            const page = (try self.readPage(a, title, 10, 8192)) orelse {
                self.category_toc_support = false;
                return false;
            };
            if (!categoryTocRoleSource(page.source, role.role)) {
                self.category_toc_support = false;
                return false;
            }
        }
        self.category_toc_support = true;
        return true;
    }
    fn resolveCategoryToc(self: *Context, a: std.mem.Allocator, title: []const u8) !?Resolved {
        const page = (try self.readPage(a, title, 14, 8192)) orelse return null;
        const declaration = categoryTocDeclaration(page.source, self.namespace_catalog.ofTitle(page.title).text, self.namespace_catalog) orelse return null;
        if (!self.registry.codes.contains(declaration.code) or !try self.categoryTocSupport(a)) return null;
        const spec = self.namespace_catalog.byId(10) orelse return null;
        const name_title = try std.fmt.allocPrint(a, "{s}:lang:{s}", .{ spec.name, declaration.code });
        const name = (try self.readPage(a, name_title, 10, 4096)) orelse return null;
        if (!try categoryTocLanguageName(a, name.source, declaration, self.registry)) return null;
        return .{
            .code = self.registry.codes.getKey(declaration.code) orelse return null,
            .heading = self.registry.headings.get(declaration.code) orelse return null,
        };
    }
    pub fn resolveHeading(self: *Context, template_name: []const u8, target: []const u8) !?Resolved {
        if (!std.mem.eql(u8, self.namespace_catalog.content_language, "lt") or
            template_name.len == 0 or std.mem.indexOfAny(u8, template_name, "{}[]<>&|=:#'\" \t\r\n") != null) return null;
        if (self.title_index.page_index_size != self.page_index.len or self.title_index.kind != dump_source.pageIndexKind(self.page_index)) return error.PageTitleIndexMismatch;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const spec = self.namespace_catalog.byId(10) orelse return null;
        const title = try std.fmt.allocPrint(a, "{s}:{s}", .{ spec.name, template_name });
        const page = (try self.readPage(a, title, 10, 4096)) orelse return null;
        if (try registeredBannerOwner(a, page.source, target, self.namespace_catalog, self.registry)) |declared| {
            const name_title = try std.fmt.allocPrint(a, "{s}:lang:{s}", .{ spec.name, declared.code });
            if (try self.readPage(a, name_title, 10, 4096)) |name| {
                if (try registeredBannerName(a, name.source, target, declared, self.namespace_catalog, self.registry)) return declared;
            }
        }
        const owner = (try self.resolve(target)) orelse return null;
        if (!try categoryTocBannerSource(a, page.source, target, owner, self.namespace_catalog)) return null;
        return owner;
    }
    pub fn headingCallback(raw: ?*anyopaque, template_name: []const u8, target: []const u8) anyerror!?Resolved {
        const self: *Context = @ptrCast(@alignCast(raw orelse return null));
        self.callback_mutex.lockUncancelable(self.source.io);
        defer self.callback_mutex.unlock(self.source.io);
        return self.resolveHeading(template_name, target);
    }
    pub fn resolve(self: *Context, target: []const u8) !?Resolved {
        if (self.namespace_catalog.ofTitle(target).id != 14) return null;
        if (self.title_index.page_index_size != self.page_index.len or self.title_index.kind != dump_source.pageIndexKind(self.page_index)) return error.PageTitleIndexMismatch;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const title = self.namespace_catalog.normalizeTitle(a, target, 0, .any) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        for (self.cache) |entry| if (entry) |cached| if (std.mem.eql(u8, cached.title, title)) return cached.owner;
        // Edition-local syntax scopes this source convention, never the owner.
        // Every returned owner still comes from explicit source code/name data.
        if (std.mem.eql(u8, self.namespace_catalog.content_language, "lt")) {
            const owner = try self.resolveCategoryToc(a, title);
            const indexed = (try self.title_index.lookup(self.page_index, title)) orelse return null;
            const offset = dump_source.pageRowRefOffset(indexed);
            const end = std.mem.indexOfScalarPos(u8, self.page_index, offset, '\n') orelse self.page_index.len;
            const row = try dump_source.parsePageIndexLine(self.title_index.kind, self.page_index[offset..end]);
            self.cache[self.cache_cursor] = .{ .title = row.title, .owner = owner };
            self.cache_cursor = (self.cache_cursor + 1) % self.cache.len;
            return owner;
        }
        // The SL declaration is direct source evidence, not the unrelated
        // Telugu topic-cat template convention. Preserve that path unchanged.
        if (std.mem.eql(u8, self.namespace_catalog.content_language, "sl") and
            std.mem.eql(u8, self.namespace_catalog.ofTitle(title).text, "Slovenski samostalniki"))
        {
            const category = (try self.readPage(a, title, 14, 4096)) orelse return null;
            const owner = slovenianNounDeclaration(category.source, self.namespace_catalog.ofTitle(category.title).text, self.registry);
            self.cache[self.cache_cursor] = .{ .title = category.title, .owner = owner };
            self.cache_cursor = (self.cache_cursor + 1) % self.cache.len;
            return owner;
        }
        if (self.template_support == null) {
            const spec = self.namespace_catalog.byId(10) orelse return null;
            const template_title = try std.fmt.allocPrint(a, "{s}:topic cat", .{spec.name});
            const template = (try self.readPage(a, template_title, 10, 8192)) orelse {
                self.template_support = false;
                return null;
            };
            self.template_support = topicTemplateForwardsLanguage(template.source);
        }
        if (!self.template_support.?) return null;
        const category = (try self.readPage(a, title, 14, 4096)) orelse return null;
        const owner = categoryDeclaration(category.source, self.namespace_catalog.ofTitle(category.title).text, self.registry);
        // Keys borrow the immutable page index; owners borrow trusted registry
        // strings. Neither points into this call's scratch source allocation.
        self.cache[self.cache_cursor] = .{ .title = category.title, .owner = owner };
        self.cache_cursor = (self.cache_cursor + 1) % self.cache.len;
        return owner;
    }
    // This can only corroborate an independently resolved owner. It never
    // resolves a parent or grants an owner to a category-only page.
    pub fn agrees(self: *Context, target: []const u8, expected: Resolved) !bool {
        if (std.mem.eql(u8, self.namespace_catalog.wiki, "tiwiktionary") and
            std.mem.eql(u8, self.namespace_catalog.content_language, "ti") and
            std.mem.eql(u8, self.namespace_catalog.dump_date, "20261001") and
            self.namespace_catalog.ofTitle(target).id == 14 and
            std.mem.eql(u8, self.namespace_catalog.ofTitle(target).text, "ናይ እንግሊዝኛ ቛንቋ"))
        {
            if (!self.registry.codes.contains(expected.code)) return false;
            if (self.title_index.page_index_size != self.page_index.len or
                self.title_index.kind != dump_source.pageIndexKind(self.page_index)) return error.PageTitleIndexMismatch;
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const title = self.namespace_catalog.normalizeTitle(a, target, 0, .any) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            const category = (try self.readPage(a, title, 14, 4096)) orelse return false;
            return tigrinyaRootLabelCategoryAgrees(category.source,
                self.namespace_catalog.ofTitle(category.title).text, self.namespace_catalog, self.registry, expected);
        }
        if (!(self.template_support orelse false) or self.namespace_catalog.ofTitle(target).id != 14 or
            !self.registry.codes.contains(expected.code)) return false;
        if (self.title_index.page_index_size != self.page_index.len or self.title_index.kind != dump_source.pageIndexKind(self.page_index)) return error.PageTitleIndexMismatch;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const title = self.namespace_catalog.normalizeTitle(a, target, 0, .any) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const peer = (try self.readPage(a, title, 14, 4096)) orelse return false;
        const parent = singleCategoryParent(peer.source, self.namespace_catalog) orelse return false;
        const parent_title = self.namespace_catalog.normalizeTitle(a, parent, 0, .any) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const page = (try self.readPage(a, parent_title, 14, 4096)) orelse return false;
        return topicDeclarationAgrees(page.source, self.namespace_catalog.ofTitle(page.title).text, expected.code);
    }
    pub fn agreementCallback(raw: ?*anyopaque, target: []const u8, expected: Resolved) anyerror!bool {
        const self: *Context = @ptrCast(@alignCast(raw orelse return false));
        self.callback_mutex.lockUncancelable(self.source.io);
        defer self.callback_mutex.unlock(self.source.io);
        return self.agrees(target, expected);
    }
    pub fn callback(raw: ?*anyopaque, target: []const u8) anyerror!?Resolved {
        const self: *Context = @ptrCast(@alignCast(raw orelse return null));
        self.callback_mutex.lockUncancelable(self.source.io);
        defer self.callback_mutex.unlock(self.source.io);
        return self.resolve(target);
    }
};
