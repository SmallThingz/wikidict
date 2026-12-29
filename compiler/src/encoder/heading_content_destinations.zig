const std=@import("std");
const syntax=@import("blob_encoder").wikitext_syntax;
const Text=@import("missing_dependency").Text;
const A=std.mem.Allocator;
pub const Candidate=struct { id:[]const u8, opening:usize, end:usize };
fn safeId(id:[]const u8) bool {
    if(id.len==0 or id.len>255)return false;
    for(id)|c| if(!std.ascii.isAlphanumeric(c) and c!='_' and c!='-' and c!='.' and c!=':')return false;
    return true;
}
fn compoundHeadingId(id: []const u8) bool {
    if (id.len > 255 or std.mem.indexOfScalar(u8, id, '+') == null) return false;
    var parts = std.mem.splitAny(u8, id, "+.");
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isUpper(c)) return false;
    }
    return true;
}
const Registry = @import("namespace_registry").Registry;
pub fn candidate(source:[]const u8, offset:usize, catalog: ?*const Registry) !?Candidate {
    if(offset>=source.len)return error.InvalidHeadingProjection;
    const line_end=std.mem.indexOfScalarPos(u8,source,offset,'\n') orelse source.len;
    const line=source[offset..line_end];
    const tag=syntax.tagAt(line,0) orelse return null;
    if(!tag.is("div") or tag.closing or tag.self_closing or tag.attr("id")==null)return null;
    // This initial arm has one full-content ordinary DIV. Class paint remains
    // on the existing retained runs; no hidden, positioned or partial owner is admitted.
    const id=tag.attr("id").?;
    if(!safeId(id))return error.UncompiledPresentation;
    const class=tag.attr("class") orelse "";
    if(class.len!=0 and !std.mem.eql(u8,class,"toccolours"))return error.UncompiledPresentation;
    // Closed attribute grammar, accepting insignificant whitespace and quote style.
    // Duplicate IDs or arbitrary CSS cannot pass a first-attribute accessor.
    var at:usize=0;var ids:usize=0;var classes:usize=0;
    while(at<tag.attrs.len){
        while(at<tag.attrs.len and std.ascii.isWhitespace(tag.attrs[at])):(at+=1){}
        if(at==tag.attrs.len)break;
        const start=at;
        while(at<tag.attrs.len and std.ascii.isAlphabetic(tag.attrs[at])):(at+=1){}
        const name=tag.attrs[start..at];
        if(std.ascii.eqlIgnoreCase(name,"id")){ids+=1;}else if(std.ascii.eqlIgnoreCase(name,"class")){classes+=1;}else return error.UncompiledPresentation;
        while(at<tag.attrs.len and std.ascii.isWhitespace(tag.attrs[at])):(at+=1){}
        if(at==tag.attrs.len or tag.attrs[at]!='=')return error.UncompiledPresentation;
        at+=1;while(at<tag.attrs.len and std.ascii.isWhitespace(tag.attrs[at])):(at+=1){}
        if(at==tag.attrs.len or (tag.attrs[at]!='"' and tag.attrs[at]!='\''))return error.UncompiledPresentation;
        const quote=tag.attrs[at];at+=1;
        while(at<tag.attrs.len and tag.attrs[at]!=quote):(at+=1){}
        if(at==tag.attrs.len)return error.UncompiledPresentation;
        at+=1;
    }
    if(ids!=1 or classes>1)return error.UncompiledPresentation;
    const pair=syntax.matchingTag(line,tag) orelse return error.UncompiledPresentation;
    if(pair.inner_end==tag.end)return error.UncompiledPresentation;
    // The page parser has already recognized this heading. Only invisible
    // controls may follow the closing run. A visible TOC is not a control here.
    // Unescaped, unsorted category membership is invisible. Bind the
    // entire suffix to the owner's provenance and projection checks.
    var owner_end = pair.end;
    var trailing = std.mem.trimStart(u8, line[owner_end..], " \t\r");
    while (std.mem.startsWith(u8, trailing, "[[")) {
        const ns = catalog orelse return error.UncompiledPresentation;
        const link = syntax.balanced(trailing, 0) orelse return error.UncompiledPresentation;
        const target = std.mem.trim(u8, trailing[2..link.inner_end], " \t");
        if (target.len == 0 or target[0] == ':' or
            std.mem.indexOfAny(u8, target, "[]{}<>&#|\r\n") != null) return error.UncompiledPresentation;
        const resolved = ns.ofTitle(target);
        if (resolved.id != 14 or std.mem.trim(u8, resolved.text, " \t").len == 0)
            return error.UncompiledPresentation;
        owner_end = line.len - trailing.len + link.end;
        trailing = std.mem.trimStart(u8, trailing[link.end..], " \t");
    }
    trailing = std.mem.trimEnd(u8, trailing, " \t\r");
    var close: usize = 0;
    while (close < trailing.len and trailing[close] == '=') close += 1;
    const suffix = trailing[0..close];
    var rest = std.mem.trimStart(u8, trailing[suffix.len..], " \t");
    while (rest.len != 0) {
        const end = syntax.behaviorSwitchEnd(rest, 0) orelse return error.UncompiledPresentation;
        if (!std.ascii.eqlIgnoreCase(rest[0..end], "__NOTOC__") and
            !std.ascii.eqlIgnoreCase(rest[0..end], "__NOEDITSECTION__")) return error.UncompiledPresentation;
        rest = std.mem.trimStart(u8, rest[end..], " \t");
    }
    if(suffix.len==0 or suffix.len>6)return error.UncompiledPresentation;
    const begin=std.mem.lastIndexOfScalar(u8,source[0..offset],'\n');
    const prefix=std.mem.trim(u8,source[(if(begin)|p|p+1 else 0)..offset]," \t");
    if (!std.mem.eql(u8, prefix, suffix)) {
        // In an asymmetric heading the extra closing '=' is body text.
        // Only bind the DIV and its invisible category, never that text.
        const ns = catalog orelse return error.UncompiledPresentation;
        if ((prefix.len != 1 and prefix.len != 2) or suffix.len != prefix.len + 1 or
            !std.mem.eql(u8, prefix, suffix[0..prefix.len]) or
            !std.mem.eql(u8, ns.wiki, "kaawiktionary") or
            (!std.mem.eql(u8, ns.dump_date, "20261001") and !std.mem.eql(u8, ns.dump_date, "20261201")) or
            !std.mem.eql(u8, line[0..owner_end], kaa_banner)) return error.UncompiledPresentation;
    }
    // Only already-supported, unpositioned formatting children. Text and wiki
    // links remain the ordinary parser's responsibility, never reparsed by a reader.
    var cursor=tag.end;
    while(std.mem.indexOfScalarPos(u8,line[0..pair.inner_end],cursor,'<'))|pos|{
        const child=syntax.tagAt(line,pos) orelse return error.UncompiledPresentation;
        if((!child.is("big") and !child.is("small") and !child.is("b") and !child.is("i")) or
            std.mem.trim(u8,child.attrs," \t\r").len!=0 or child.self_closing)return error.UncompiledPresentation;
        cursor=child.end;
    }
    return .{.id=id,.opening=offset,.end=offset+owner_end};
}
// These dated banners have a fixed literal ID and no dynamic content token.
// Require disjoint tracked missing-template links, the exact
// banner bytes, and ordinary ID-collision checks. The page remains unknown.
pub const kaa_banner = "<div id=\"toc\" class=\"toccolours\" ><big>[[Fayl:Flag of Karakalpakstan.svg|50px|]] '''Qaraqalpaqsha<small><small> (kaa)</small></small>'''</big></div>[[Kategoriya:Qaraqalpaq tili]]";
// Somali pronunciation templates can leave an unknown page with no
// residual links. The language label and code here contain only plain
// ASCII words. Neither can change the literal destination or add an ID.
fn somaliLanguageBanner(bytes: []const u8) bool {
    const prefix = "<div id=\"toc\" class=\"toccolours\" ><big><big><big> ";
    const middle = "</big></big></big> (";
    const suffix = ")</div>";
    if (!std.mem.startsWith(u8, bytes, prefix) or !std.mem.endsWith(u8, bytes, suffix)) return false;
    const split = std.mem.indexOfPos(u8, bytes, prefix.len, middle) orelse return false;
    const label = bytes[prefix.len..split];
    if (label.len == 0 or label.len > 64) return false;
    var words = std.mem.splitAny(u8, label, "- ");
    while (words.next()) |word| {
        if (word.len == 0) return false;
        for (word) |c| if (!std.ascii.isAlphabetic(c)) return false;
    }
    const code = bytes[split + middle.len .. bytes.len - suffix.len];
    return code.len == 2 and std.ascii.isLower(code[0]) and std.ascii.isLower(code[1]);
}
// The observed Mongolian flag heading is one formatting-only label and
// one ordinary Image, with fixed ID, file, options and language spelling.
fn mongolianLanguageBanner(bytes: []const u8) bool {
    const prefix = "<div id=\"toc\" class=\"toccolours\" ><big><big><big>[[Image:Flag";
    const suffix = " </big></big></big></div>";
    if (!std.mem.startsWith(u8, bytes, prefix) or !std.mem.endsWith(u8, bytes, suffix) or bytes.len <= prefix.len + suffix.len) return false;
    const contents = bytes[prefix.len .. bytes.len - suffix.len];
    for ([_][]const u8{
        " of Mongolia.svg|border|35px]] Монголоор",
        " of Bulgaria.svg|border|35px]] Болгараар",
        "_of_Mordovia.svg|border|35px]] Мокшенаар",
        " of Russia.svg|border|35px]] Оросоор",
        " of Portugal.svg|border|35px]] Португалаар",
    }) |value| if (std.mem.eql(u8, contents, value)) return true;
    return false;
}
// A 50px file or pair of flags, plain language and short code. The
// candidate parser already verifies any trailing category membership.
fn uzbekLanguageBanner(bytes: []const u8, ns: *const Registry) bool {
    const prefix = "<div id=\"toc\" class=\"toccolours\" ><big>";
    const tail = "</big></div>";
    if (!std.mem.startsWith(u8, bytes, prefix)) return false;
    const end = std.mem.indexOfPos(u8, bytes, prefix.len, tail) orelse return false;
    var text = bytes[prefix.len..end];
    var n: usize = 0;
    while (std.mem.startsWith(u8, text, "[[")) : (n += 1) {
        if (n >= 2) return false;
        const at = std.mem.indexOfScalar(u8, text, '|') orelse return false;
        const target = text[2..at];
        if (target.len == 0 or target.len > 255 or std.mem.indexOfAny(u8, target, "[]<>{}#&\r\n") != null) return false;
        const file = ns.ofTitle(target);
        const title = std.mem.trim(u8, file.text, " ");
        if (file.id != 6 or !(std.mem.endsWith(u8, title, ".svg") or std.mem.endsWith(u8, title, ".png") or
            std.mem.endsWith(u8, title, ".jpg") or std.mem.endsWith(u8, title, ".gif"))) return false;
        const rest = text[at..];
        const size: []const u8 = if (std.mem.startsWith(u8, rest, "|50px|]] ")) "|50px|]] " else "|50px]] ";
        if (!std.mem.startsWith(u8, rest, size)) return false;
        text = std.mem.trimStart(u8, rest[size.len..], " ");
    }
    if (n == 0 and std.mem.eql(u8, text, "'''Xalqaro'''")) return true;
    if (n == 0 or !std.mem.startsWith(u8, text, "'''")) return false;
    if (std.mem.eql(u8, text, "'''Yaponcha (Romaji)<small></small>") or
        std.mem.eql(u8, text, "'''Xitoycha (pinyin)<small></small>")) return true;
    const mid = "<small><small> (";
    const split = std.mem.indexOf(u8, text, mid) orelse return false;
    const label = std.mem.trimEnd(u8, text[3..split], "'");
    if (label.len == 0 or label.len > 96 or std.mem.indexOfAny(u8, label, "[]<>{}#&'|\r\n") != null) return false;
    const suffix = ")</small></small>";
    const rest = text[split + mid.len ..];
    const close = std.mem.indexOf(u8, rest, suffix) orelse return false;
    if (close < 2 or close > 12) return false;
    for (rest[0..close]) |c| if (!std.ascii.isLower(c) and c != '-') return false;
    return close + suffix.len == rest.len or std.mem.eql(u8, rest[close + suffix.len ..], "'''");
}

// Plain Sinhala labels have no nested targets, attributes or destination IDs.
fn sinhalaLanguageBanner(bytes: []const u8) bool {
    const prefix = "<div id=\"toc\" class=\"toccolours\" ><big><big><big> ";
    const suffix = " </big></big></big></div>";
    inline for (.{ "සිංහල", "ඉංග්‍රීසි", "ක්‍රෝයේශියානු", "අයිස්ලන්ත" }) |label|
        if (std.mem.eql(u8, bytes, prefix ++ label ++ suffix)) return true;
    return false;
}

// Fijian language banners use one link, followed by an optional code.
// The escaped #language form is literal text. Preserve its diagnostics.
fn fijianLanguageBanner(bytes: []const u8) bool {
    const prefix = "<div id=\"toc\" class=\"toccolours\" ><big>A [[Vosa Vaka";
    const middle = "]] <small><small>";
    const suffix = "</small></small></big></div>";
    if (bytes.len > 200 or !std.mem.startsWith(u8, bytes, prefix) or !std.mem.endsWith(u8, bytes, suffix)) return false;
    const label = bytes[prefix.len .. bytes.len - suffix.len];
    const split = std.mem.indexOf(u8, label, middle) orelse return false;
    const target = label[0..split];
    const code = label[split + middle.len ..];
    if (code.len != 0 and (code.len != 4 or code[0] != '(' or code[3] != ')' or
        !std.ascii.isLower(code[1]) or !std.ascii.isLower(code[2]))) return false;
    if (std.mem.eql(u8, target, "valagi")) return std.mem.eql(u8, code, "(en)");
    const escaped = "-&#123;&#123;#language:";
    const tail = "|fj&#125;&#125;";
    if (std.mem.startsWith(u8, target, escaped)) {
        if (code.len != 0 or !std.mem.endsWith(u8, target, tail)) return false;
        const language = target[escaped.len .. target.len - tail.len];
        if (language.len != 2 and language.len != 3) return false;
        for (language) |c| if (!std.ascii.isLower(c)) return false;
        return true;
    }
    if (target.len < 2 or target.len > 48 or target[0] != '-') return false;
    for (target[1..]) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

// A single file and a plain label inside balanced formatting. The page
// parser has already verified the heading boundary and unique ID attribute.
fn fileLabelBanner(bytes: []const u8, ns: *const Registry) bool {
    if (bytes.len > 4096) return false;
    const tag = syntax.tagAt(bytes, 0) orelse return false;
    const pair = syntax.matchingTag(bytes, tag) orelse return false;
    var text = std.mem.trim(u8, bytes[tag.end..pair.inner_end], " \t");
    while (syntax.tagAt(text, 0)) |wrap| {
        if (!wrap.is("big") or wrap.closing or wrap.self_closing or wrap.attrs.len != 0) return false;
        const end = syntax.matchingTag(text, wrap) orelse return false;
        if (end.end != text.len) return false;
        text = std.mem.trim(u8, text[wrap.end..end.inner_end], " \t");
    }
    if (!std.mem.startsWith(u8, text, "[[")) return false;
    const link = syntax.balanced(text, 0) orelse return false;
    var parts = std.mem.splitScalar(u8, text[2..link.inner_end], '|');
    const target = parts.next() orelse return false;
    if (target.len == 0 or target[0] == ':' or std.mem.indexOfAny(u8, target, "[]{}<>&#") != null) return false;
    const file = ns.ofTitle(target);
    if (file.id != 6 or std.mem.trim(u8, file.text, " \t").len == 0) return false;
    if (!std.mem.eql(u8, parts.next() orelse return false, "border")) return false;
    const size = parts.next() orelse return false;
    if (parts.next() != null or size.len <= 2 or !std.mem.endsWith(u8, size, "px")) return false;
    for (size[0..size.len - 2]) |c| if (!std.ascii.isDigit(c)) return false;
    const width = std.fmt.parseUnsigned(u16, size[0..size.len - 2], 10) catch return false;
    const label = std.mem.trim(u8, text[link.end..], " \t");
    return width != 0 and label.len != 0 and std.mem.indexOfAny(u8, label, "<>[]{}|&'") == null;
}

fn fixedBannerOutsideMissing(source: Text, value: Candidate, catalog: ?*const Registry) bool {
    const ns = catalog orelse return false;
    if (source.lost_missing_range or source.literal_curly_ranges.len != 0 or
        source.generated_source != null or source.generated_links.len != 0) return false;
    const banner = source.bytes[value.opening..value.end];
    const traced = source.ranges.len != 0 and fileLabelBanner(banner, ns);
    const kaa = !traced and std.mem.eql(u8, ns.wiki, "kaawiktionary") and std.mem.eql(u8, ns.content_language, "kaa");
    if (!traced) {
        const current = std.mem.eql(u8, ns.dump_date, "20261201");
        const previous = std.mem.eql(u8, ns.dump_date, "20261001");
        if (!current and !previous) return false;
        if (kaa) {
            if (!std.mem.eql(u8, banner, kaa_banner)) return false;
        } else if (std.mem.eql(u8, ns.wiki, "siwiktionary") and std.mem.eql(u8, ns.content_language, "si")) {
            if (!sinhalaLanguageBanner(banner)) return false;
        } else if (previous and std.mem.eql(u8, ns.wiki, "uzwiktionary") and std.mem.eql(u8, ns.content_language, "uz")) {
            if (!uzbekLanguageBanner(banner, ns)) return false;
        } else if (std.mem.eql(u8, ns.wiki, "mnwiktionary") and std.mem.eql(u8, ns.content_language, "mn")) {
            if (!mongolianLanguageBanner(banner)) return false;
        } else if (std.mem.eql(u8, ns.wiki, "sowiktionary") and std.mem.eql(u8, ns.content_language, "so")) {
            if (!somaliLanguageBanner(banner)) return false;
        } else if (!current or source.ranges.len == 0 or !std.mem.eql(u8, ns.wiki, "fjwiktionary") or
            !std.mem.eql(u8, ns.content_language, "fj") or !fijianLanguageBanner(banner)) return false;
    }
    var prefix_end: usize = 0;
    var previous: usize = 0;
    for (source.ranges) |range| {
        if (range.start < previous or range.end <= range.start or range.end > source.bytes.len or
            (range.start < value.end and range.end > value.opening) or
            (kaa and range.end <= value.opening and std.mem.trim(u8, source.bytes[previous..range.start], " \t\r\n").len != 0)) return false;
        const link = source.bytes[range.start..range.end];
        if (link.len <= 5 or !std.mem.startsWith(u8, link, "[[:") or !std.mem.endsWith(u8, link, "]]")) return false;
        const target = link[3 .. link.len - 2];
        if (std.mem.indexOfAny(u8, target, "<>[]{}|#&\r\n") != null or ns.ofTitle(target).id != 10) return false;
        // A later missing template cannot move the start of this heading.
        if (range.end <= value.opening) prefix_end = range.end;
        previous = range.end;
    }
    return !kaa or (prefix_end != 0 and std.mem.eql(u8, std.mem.trimStart(u8, source.bytes[prefix_end..value.opening], " \t\r\n"), "== "));
}

/// items come from the normal complete-page heading parser. Resolve exact
/// author IDs once before projected records; duplicate spellings are not renamed.
pub fn assign(a:A,source:Text,items:anytype, catalog: ?*const Registry) !void {
    const selected=try a.alloc(?Candidate,items.len);defer a.free(selected);
    var count:usize=0;
    for(items,selected)|item,*slot|{slot.*=try candidate(source.bytes,item.source_offset,catalog);if(slot.*!=null)count+=1;}
    if(count==0)return;
    if (source.lost_missing_range) return error.UncompiledPresentation;
    for (selected) |value| if (value) |v| {
        const owner = try @import("missing_dependency").slice(a, source, v.opening, v.end);
        if (owner.lost_missing_range or owner.ranges.len != 0 or
            ((source.unknown or owner.unknown) and !fixedBannerOutsideMissing(source, v, catalog)))
            return error.UncompiledPresentation;
    };
    // Closed source domain: any other literal ID owner is an unresolved possible
    // collision, including opaque/protected source. Never guess past it.
    const si = if (catalog) |ns| std.mem.eql(u8, ns.wiki, "siwiktionary") and
        std.mem.eql(u8, ns.content_language, "si") and (std.mem.eql(u8, ns.dump_date, "20261001") or std.mem.eql(u8, ns.dump_date, "20261201")) else false;
    var first_body_toc: ?usize = null;
    var cursor:usize=0;
    while(std.mem.indexOfScalarPos(u8,source.bytes,cursor,'<'))|pos|{
        cursor=pos+1;
        const tag=syntax.tagAt(source.bytes,pos) orelse continue;
        cursor=tag.end;
        if(tag.attr("id")!=null){
            var owned=false;
            for(selected)|value|if(value)|v|{if(v.opening==pos)owned=true;};
            // An explicit HTML heading already occupies its own anchor.
            // Match the emitted ID and the actual body selected by
            // headingColonListBody or the ordinary HTML heading parser.
            const colon_prefix = "__NOEDITSECTION__\n:";
            const colon = tag.is("h4") and std.mem.startsWith(u8, source.bytes[tag.end..], colon_prefix);
            const ordinary = tag.is("h2") and std.mem.startsWith(u8, source.bytes[tag.end..], "__NOEDITSECTION__");
            const id = tag.attr("id").?;
            if (!owned and (colon or ordinary) and !tag.closing and !tag.self_closing and
                (safeId(id) or (ordinary and compoundHeadingId(id))) and tag.attrs.len == id.len + 6 and
                std.mem.startsWith(u8, tag.attrs, " id=\"") and tag.attrs[tag.attrs.len - 1] == '"')
            {
                const body = if (colon) tag.end + colon_prefix.len else tag.end;
                for (items) |item| {
                    if (item.source_offset == body and std.mem.eql(u8, item.anchor, id)) {
                        const owner = try @import("missing_dependency").slice(a, source, pos, body);
                        if (owner.unknown or owner.lost_missing_range or owner.ranges.len != 0)
                            return error.UncompiledPresentation;
                        owned = true;
                        break;
                    }
                }
            }
            // Plain table wrappers and verification notices can have their
            // own IDs. Check those literal attributes against every destination.
            const table_wrapper = safeId(id) and tag.attrs.len == id.len + 6 and
                std.mem.startsWith(u8, tag.attrs, " id=\"") and tag.attrs[tag.attrs.len - 1] == '"' and
                std.mem.startsWith(u8, std.mem.trimStart(u8, source.bytes[tag.end..], " \t\r\n"), "<table ");
            // The next banner can be joined to the final definition rather
            // than form a heading. It must follow the owner of the same ID.
            if (!owned and tag.is("div") and !tag.closing and std.mem.eql(u8, id, "toc") and
                (std.mem.endsWith(u8, source.bytes[0..pos], "= ") or (pos > 0 and source.bytes[pos - 1] == '\n')) and catalog != null and
                std.mem.eql(u8, catalog.?.wiki, "uzwiktionary") and std.mem.eql(u8, catalog.?.dump_date, "20261001")) {
                const pair = syntax.matchingTag(source.bytes, tag) orelse return error.UncompiledPresentation;
                const duplicate = source.bytes[pos..pair.end];
                if (!uzbekLanguageBanner(duplicate, catalog.?)) return error.UncompiledPresentation;
                const tracked = try @import("missing_dependency").slice(a, source, pos, pair.end);
                if (tracked.lost_missing_range or tracked.ranges.len != 0 or tracked.generated_links.len != 0 or
                    tracked.literal_curly_ranges.len != 0) return error.UncompiledPresentation;
                for (selected) |earlier| if (earlier) |first| {
                    if (first.end <= pos and std.mem.eql(u8, first.id, id)) owned = true;
                };
            }
            // NavFrame IDs are fixed by the opening tag even where a
            // translations table is implicitly closed by the next section.
            const quoted = "Translations-soʻzlarning_tartibli_roʻyxatining_ma&amp;#039;nolarini_tushuntiruvchi_nashr";
            const decoded = "Translations-soʻzlarning_tartibli_roʻyxatining_ma&#039;nolarini_tushuntiruvchi_nashr";
            // The first Sinhala banner is sometimes a standalone article lead.
            // A later heading with the same literal ID cannot own the destination.
            if (!owned and si and std.mem.eql(u8, id, "toc") and
                std.mem.eql(u8, source.bytes[0..pos], "[[ප්‍රවර්ගය:සිංහල]]\n")) {
                const pair = syntax.matchingTag(source.bytes, tag) orelse return error.UncompiledPresentation;
                const original = try @import("missing_dependency").slice(a, source, pos, pair.end);
                if (original.lost_missing_range or original.ranges.len != 0 or original.generated_links.len != 0 or
                    original.literal_curly_ranges.len != 0 or !sinhalaLanguageBanner(original.bytes)) return error.UncompiledPresentation;
                first_body_toc = pos;
                owned = true;
            }
            const translation = if (catalog) |ns| (si or (std.mem.eql(u8, ns.wiki, "uzwiktionary") and
                std.mem.eql(u8, ns.dump_date, "20261001"))) and std.mem.startsWith(u8, tag.attrs, " class=\"NavFrame\" id=\"Translations-") and
                tag.attrs.len == " class=\"NavFrame\" id=\"\"".len + id.len and (std.mem.eql(u8, id, quoted) or std.mem.indexOfAny(u8, id, "[]<>{}#&'|\r\n") == null) else false;
            const si_id = si and (std.mem.eql(u8, source.bytes[pos..tag.end], "<span class=\"etymid\" id=\"ලතින්:_you\">") or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<span class=\"template-anchor\" id=\"italian-preposition\">") or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<li class=\"senseid\" id=\"ඉතාලි:_style\" data-senseid=\"style\">") or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<li class=\"senseid\" id=\"පෘතුගීසි:_particle of spontaneity\" data-senseid=\"particle of spontaneity\">"));
            const auxiliary_id = if (si) si_id else if (catalog) |ns| std.mem.eql(u8, ns.wiki, "uzwiktionary") and
                std.mem.eql(u8, ns.dump_date, "20261001") and
                ((tag.is("span") and safeId(id) and std.mem.startsWith(u8, id, "Reference-") and
                std.mem.startsWith(u8, tag.attrs, " class=\"book\" id=\"Reference-") and tag.attrs.len == " class=\"book\" id=\"\"".len + id.len) or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<span id=\"attentionseekingzh\" class=\"attentionseeking\" tili=\"zh\" >") or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<table id=\"offensive-header\" class=\"plainlinks fmbox\nfmbox-warning offensive-header\" style=\"background-color:#ffeeee;\">") or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<span id=\"internet\">") or
                std.mem.eql(u8, source.bytes[pos..tag.end], "<tr class=\"mw-collapsible mw-collapsed\" id=\"mw-customcollapsible-cmnhom\">")) else false;
            const notice = std.mem.eql(u8, tag.attrs, " class=\"notice metadata plainlinks\" id=\"qátesiz\"");
            if (!owned and !tag.closing and !tag.self_closing and ((tag.is("div") and (table_wrapper or notice or translation)) or auxiliary_id) and
                (syntax.matchingTag(source.bytes, tag) != null or
                    (translation and std.mem.eql(u8, id, "Translations-leksik_kategoriya") and
                    std.mem.startsWith(u8, source.bytes[tag.end..], "<div class=\"NavHead\" style=\"text-align:left\">leksik kategoriya</div><div class=\"NavContent\"><table class=\"translations\""))))
            {
                const owner = try @import("missing_dependency").slice(a, source, pos, tag.end);
                const fixed_notice = notice and count == 1 and source.unknown and blk: {
                    for (selected) |candidate_value| if (candidate_value) |banner| {
                        break :blk banner.end <= pos and std.mem.eql(u8, source.bytes[banner.opening..banner.end], kaa_banner) and
                            fixedBannerOutsideMissing(source, banner, catalog);
                    };
                    break :blk false;
                };
                const fixed_translation = (translation or auxiliary_id) and source.unknown and verified: {
                    for (selected) |entry| if (entry) |banner| {
                        if ((banner.end <= pos or ((auxiliary_id or (si and translation)) and tag.end <= banner.opening)) and fixedBannerOutsideMissing(source, banner, catalog)) break :verified true;
                    };
                    break :verified false;
                };
                if ((owner.unknown and !fixed_notice and !fixed_translation) or owner.lost_missing_range or owner.ranges.len != 0)
                    return error.UncompiledPresentation;
                for (selected) |value| if (value) |v| {
                    if (std.mem.eql(u8, v.id, id)) return error.UncompiledPresentation;
                };
                for (items) |item| {
                    if (std.mem.eql(u8, item.anchor, id) or std.mem.eql(u8, item.anchor_fallback, id) or
                        (translation and std.mem.eql(u8, id, quoted) and
                        (std.mem.eql(u8, item.anchor, decoded) or std.mem.eql(u8, item.anchor_fallback, decoded))))
                        return error.UncompiledPresentation;
                }
                owned = true;
            }
            // A second, inline language banner can follow a category on
            // the same line. It cannot supersede the first physical ID.
            if (!owned and tag.is("div") and !tag.closing and !source.unknown and
                source.ranges.len == 0 and std.mem.eql(u8, source.bytes[pos..tag.end], "<div id=\"toc\" class=\"toccolours\" >"))
            {
                if (catalog) |ns| if (std.mem.eql(u8, ns.wiki, "anwiktionary") and std.mem.endsWith(u8, source.bytes[0..pos], "]] =") and
                    std.mem.startsWith(u8, source.bytes[tag.end..], "[[Image:Flag_of_"))
                {
                    for (selected) |earlier| if (earlier) |first| {
                        if (first.opening < pos and std.mem.eql(u8, first.id, "toc")) owned = true;
                    };
                };
            }
            if(!owned)return error.UncompiledPresentation;
        }
    }
    for(items,selected)|*item,value|if(value)|v|{
        for(items)|other|if(std.mem.eql(u8,v.id,other.anchor) or std.mem.eql(u8,v.id,other.anchor_fallback))return error.UncompiledPresentation;
        var first=!(first_body_toc != null and first_body_toc.? < v.opening and std.mem.eql(u8, v.id, "toc"));
        for(selected)|previous|if(previous)|p|{
            if(p.opening<v.opening and std.mem.eql(u8,p.id,v.id))first=false;
        };
        if (comptime @hasField(@TypeOf(item.*), "fixed_banner_verified"))
            item.fixed_banner_verified = source.unknown and first;
        item.heading_content_destination=if(first)try a.dupe(u8,v.id) else "";
    };
}
