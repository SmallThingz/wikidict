const std=@import("std");
const wiki=@import("presentation_compile.zig");
const roles=@import("manx_heading_roles.zig");
const missing=@import("missing_dependency");
const doc=@import("presentation_document.zig");
const Section=struct {title:[]const u8,level:u8,anchor:[]const u8,is_heading:bool=true,title_depth:u8=0,title_list_path:[]const u8="",blocks:[]const wiki.Block,manx_part:?roles.Part=null,heading_source_offset:?usize=null};
const sections=[_]Section{.{.title="Baarle", .level=2, .anchor="Baarle", .blocks=&.{}},
.{.title="Coraaghey", .level=3, .anchor="Coraaghey", .blocks=&.{.{.kind=.list_item, .depth=1, .list_path="*", .number="", .spans=&.{.{.text="IPA: /baɹf/", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Ennymockle", .level=3, .anchor="Ennymockle", .blocks=&.{.{.kind=.paragraph, .depth=0, .list_path="", .number="", .spans=&.{.{.text="barf", .kind=.text, .target="", .flags=.{.bold=true, .italic=false}}}},.{.kind=.definition, .depth=1, .list_path="#", .number="1", .spans=&.{.{.text="(", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="garroo", .kind=.text, .target="", .flags=.{.bold=false, .italic=true}},.{.text=") ", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="skeay", .kind=.link, .target="skeay", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Co-Cheayllagh", .level=4, .anchor="Co-Cheayllagh", .blocks=&.{.{.kind=.definition, .depth=1, .list_path="#", .number="1", .spans=&.{.{.text="puke", .kind=.link, .target="puke", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Breear", .level=3, .anchor="Breear", .blocks=&.{.{.kind=.paragraph, .depth=0, .list_path="", .number="", .spans=&.{.{.text="barf", .kind=.text, .target="", .flags=.{.bold=true, .italic=false}}}},.{.kind=.definition, .depth=1, .list_path="#", .number="1", .spans=&.{.{.text="(", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="garroo", .kind=.text, .target="", .flags=.{.bold=false, .italic=true}},.{.text=") ", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="skeayrey", .kind=.link, .target="skeayrey", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Co-Cheayllagh", .level=4, .anchor="Co-Cheayllagh_2", .blocks=&.{.{.kind=.definition, .depth=1, .list_path="#", .number="1", .spans=&.{.{.text="puke", .kind=.link, .target="puke", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Bretnish", .level=2, .anchor="Bretnish", .blocks=&.{}},
.{.title="Coraaghey", .level=3, .anchor="Coraaghey_2", .blocks=&.{.{.kind=.list_item, .depth=1, .list_path="*", .number="", .spans=&.{.{.text="IPA: /baɾv/", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Ennymockle", .level=3, .anchor="Ennymockle_2", .blocks=&.{.{.kind=.paragraph, .depth=0, .list_path="", .number="", .spans=&.{.{.text="barf", .kind=.text, .target="", .flags=.{.bold=true, .italic=false}},.{.text=" ", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="bwo.", .kind=.text, .target="", .flags=.{.bold=false, .italic=true}},.{.text=" (", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="ylrey", .kind=.text, .target="", .flags=.{.bold=false, .italic=true}},.{.text=": ", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}},.{.text="barfau", .kind=.text, .target="", .flags=.{.bold=true, .italic=false}},.{.text=")", .kind=.text, .target="", .flags=.{.bold=false, .italic=false}}}},.{.kind=.definition, .depth=1, .list_path="#", .number="1", .spans=&.{.{.text="faasaag", .kind=.link, .target="faasaag", .flags=.{.bold=false, .italic=false}}}}}},
.{.title="Kurdish", .level=2, .anchor="Kurdish", .blocks=&.{}},
.{.title="Ennymockle", .level=3, .anchor="Ennymockle_3", .blocks=&.{.{.kind=.paragraph, .depth=0, .list_path="", .number="", .spans=&.{.{.text="barf", .kind=.text, .target="", .flags=.{.bold=true, .italic=false}}}},.{.kind=.definition, .depth=1, .list_path="#", .number="1", .spans=&.{.{.text="sniaghtey", .kind=.link, .target="sniaghtey", .flags=.{.bold=false, .italic=false}}}}}}};
const raw = @embedFile("testdata/gv-barf/barf.wikitext");
const output = @embedFile("testdata/gv-barf/barf.expanded");
fn require(ok: bool) !void { if (!ok) return error.ManxHeadingMismatch; }

pub fn verify(comptime layout: type, a: std.mem.Allocator) !void {
    const body = missing.Text.untracked(output);
    var roots: [3]usize = undefined;
    var all: [sections.len]usize = undefined;
    var n: usize = 0;
    var nr: usize = 0;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "==")) continue;
        try require(n < all.len);
        all[n] = @intFromPtr(line.ptr) - @intFromPtr(output.ptr);
        const section = sections[n];
        try require(std.mem.eql(u8, section.title, line[section.level..line.len-section.level]));
        if (section.level == 2) {
            try require(nr < roots.len);
            roots[nr] = all[n];
            nr += 1;
        }
        n += 1;
    }
    try require(n == sections.len and nr == roots.len);
    const scope: doc.HeadingObservation = .{ .items=&.{}, .page_html_source=output, .page_wiki_scope_complete=true,
        .page_wiki_openings=&roots, .page_wiki_all_openings=&all };
    const found = try roles.observe(a, raw, body, body, scope);
    defer a.free(found);
    try require(found.len == 7);
    for ([_]roles.Language{.en,.cy,.ku}, [_]usize{0,6,9}, [_]usize{6,9,11}, 0..) |lang, first, last, i| {
        const start = roots[i];
        const end = if (i+1 < roots.len) roots[i+1] else output.len;
        const bytes = try a.dupe(u8,output[start..end]);
        defer a.free(bytes);
        const local = missing.Text.untracked(bytes);
        const range = doc.HeadingSourceRange{ .page_start=start, .owner_start=0, .len=bytes.len };
        const projected = try roles.project(a, found, @tagName(lang),lang.name(),output,local,&[_]doc.HeadingSourceRange{range});
        defer a.free(projected);
        const kinds: []const roles.Part = if (lang == .en) &.{.noun,.verb} else &.{.noun};
        try require(projected.len==kinds.len);
        const parts = try a.dupe(Section,sections[first..last]);
        defer a.free(parts);
        for (parts,all[first..last]) |*s, opening| s.heading_source_offset = opening-start+s.level;
        roles.apply(parts,bytes,@tagName(lang),lang.name(),projected);
        const result=try layout.buildForEntryWithClassifiedCode(a,parts,false,lang.name(),@tagName(lang),null,"gvwiktionary",&.{},"barf");
        try require(result.lexemes.len==kinds.len);
        for(result.lexemes,kinds,0..) |lex, kind, j| {
            const section:usize=if(lang==.en) 2+2*j else if(lang==.cy) 2 else 1;
            try require(lex.section==section and std.mem.eql(u8,lex.language,lang.name()) and std.mem.eql(u8,lex.kind,kind.name()) and
                lex.definitions.len==1 and lex.definitions[0].block==1 and std.mem.eql(usize,lex.introduction,&.{0}));
            const spans=parts[section].blocks[1].spans;
            const target:[]const u8 = switch(lang){.en=>if(j==0) "skeay" else "skeayrey",.cy=>"faasaag",.ku=>"sniaghtey"};
            try require(std.mem.eql(u8,spans[spans.len-1].target,target));
            if(lang==.en){
                try require(lex.related_sections.len==1 and lex.related_sections[0]==section+1);
                try require(std.mem.eql(u8,parts[section+1].blocks[0].spans[0].target,"puke"));
            } else try require(lex.related_sections.len==0);
        }
        const unowned: []const usize = if (lang==.ku) &.{0} else &.{0,1};
        try require(std.mem.eql(usize,result.other_sections,unowned));
        for(parts) |*s| s.manx_part=null;
        const copy = try a.dupe(u8,bytes);
        defer a.free(copy);
        roles.apply(parts,copy,@tagName(lang),lang.name(),projected);
        roles.apply(parts,bytes,"??",lang.name(),projected);
        for(parts) |s| try require(s.manx_part==null);
        try require((try roles.project(a,found,@tagName(lang),lang.name(),output,local,&[_]doc.HeadingSourceRange{range,range})).len==0);
        var clipped=range;clipped.page_start+=2;clipped.len-=2;
        try require((try roles.project(a,found,@tagName(lang),lang.name(),output,local,&[_]doc.HeadingSourceRange{clipped})).len==0);
        if(lang!=.ku) {
            parts[0].is_heading=false;
            roles.apply(parts,bytes,@tagName(lang),lang.name(),projected);
            for(parts) |s| try require(s.manx_part==null);
        }
    }
    var incomplete=scope;incomplete.page_wiki_scope_complete=false;
    try require((try roles.observe(a,raw,body,body,incomplete)).len==0);
    incomplete=scope;incomplete.page_wiki_all_openings=all[1..];
    try require((try roles.observe(a,raw,body,body,incomplete)).len==0);
    incomplete=scope;incomplete.page_wiki_openings=roots[1..];
    try require((try roles.observe(a,raw,body,body,incomplete)).len==0);
    const lost=missing.Text.transformed(output);
    try require((try roles.observe(a,raw,lost,body,scope)).len==0);
    var tainted=body;tainted.literal_curly_ranges=&.{.{.start=0,.end=1}};
    try require((try roles.observe(a,raw,body,tainted,scope)).len==0);
    const changed = try a.dupe(u8,raw);
    defer a.free(changed);
    const at=std.mem.indexOf(u8,changed,"{{-verb-}}").?;
    changed[at+3]='x';
    try require((try roles.observe(a,changed,body,body,scope)).len==0);
}
