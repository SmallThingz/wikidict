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
    if(!std.mem.eql(u8,prefix,suffix))return error.UncompiledPresentation;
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
/// items come from the normal complete-page heading parser. Resolve exact
/// author IDs once before projected records; duplicate spellings are not renamed.
pub fn assign(a:A,source:Text,items:anytype, catalog: ?*const Registry) !void {
    const selected=try a.alloc(?Candidate,items.len);defer a.free(selected);
    var count:usize=0;
    for(items,selected)|item,*slot|{slot.*=try candidate(source.bytes,item.source_offset,catalog);if(slot.*!=null)count+=1;}
    if(count==0)return;
    if(source.unknown or source.lost_missing_range)return error.UncompiledPresentation;
    // Complete known coordinates may belong to unrelated body text. The exact
    // author owner must remain clean; global unknown/lost provenance never does.
    for(selected)|value|if(value)|v|{
        const owner=try @import("missing_dependency").slice(a,source,v.opening,v.end);
        if(owner.unknown or owner.lost_missing_range or owner.ranges.len!=0)return error.UncompiledPresentation;
    };
    // Closed source domain: any other literal ID owner is an unresolved possible
    // collision, including opaque/protected source. Never guess past it.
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
                safeId(id) and tag.attrs.len == id.len + 6 and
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
            if(!owned)return error.UncompiledPresentation;
        }
    }
    for(items,selected)|*item,value|if(value)|v|{
        for(items)|other|if(std.mem.eql(u8,v.id,other.anchor) or std.mem.eql(u8,v.id,other.anchor_fallback))return error.UncompiledPresentation;
        var first=true;
        for(selected)|previous|if(previous)|p|{
            if(p.opening<v.opening and std.mem.eql(u8,p.id,v.id))first=false;
        };
        item.heading_content_destination=if(first)try a.dupe(u8,v.id) else "";
    };
}
