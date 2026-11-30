const TiHelloQualification=struct{
const SC=source_category_language;const DS=dump_source;const LR=language_registry;const NR=namespace_registry;const BE=bundle_expander;
const E=std.testing.expect;const EQ=std.testing.expectEqual;const S=std.testing.expectEqualStrings;const SL=std.testing.expectEqualSlices;const D=std.testing.expectEqualDeep;const ER=std.testing.expectError;
const Builder=encoder.blob_builder;const Codec=encoder.presentation_codec;const Types=encoder.presentation_types;
fn eq(a:[]const u8,b:[]const u8)bool{return std.mem.eql(u8,a,b);}
fn join(a:std.mem.Allocator,p:[]const []const u8)![]const u8{return std.mem.concat(a,u8,p);}
const Bridge=struct{
const C=Builder;const T=Types;const A=std.mem.Allocator;
a:A,ns:*NR.Registry,registry:*LR.Registry,reader:*DS.SourceReader,proof:*SC.Context,raw:[]const u8,category_source:[]const u8,index_offset:u64,
fn hash(b:[]const u8,n:usize,h:[]const u8)!void{try EQ(n,b.len);var d:[32]u8=undefined;std.crypto.hash.sha2.Sha256.hash(b,&d,.{});try S(h,&std.fmt.bytesToHex(d,.lower));}
fn read(a:A,root:[]const u8,name:[]const u8)![]const u8{return std.Io.Dir.cwd().readFileAlloc(std.testing.io,try std.fs.path.join(a,&.{root,name}),a,.limited(16*1024*1024));}
fn init(a:A,root:[]const u8,dump:[]const u8)!@This(){
const ns=try a.create(NR.Registry);ns.*=try NR.Registry.init(a,try read(a,root,"namespace-registry.tsv"));
try ns.attachInterwikiMap(try read(a,root,"interwiki-map.tsv"));try E((try loadSiteMainPage(std.testing.io,a,root,ns))==null);
try S("tiwiktionary",ns.wiki);try S("ti",ns.content_language);try S("20261001",ns.dump_date);
const registry=try a.create(LR.Registry);registry.*=try loadLanguageRegistry(std.testing.io,a,root,ns);
const index=try read(a,root,"page-index.tsv");const titles=try DS.PageTitleIndex.init(try read(a,root,"page-title-index.bin"));const kind=DS.pageIndexKind(index);
try E(titles.page_index_size==index.len and titles.kind==kind and titles.row_count==titles.unique_count);
const reader=try a.create(DS.SourceReader);reader.*=try DS.SourceReader.openForRoot(std.testing.io,a,a,root,dump,kind,index,if(DS.isMultistream(kind))try std.fs.path.join(a,&.{root,"dump-streams.tsv"}) else null,.legacy);errdefer reader.deinit();
const proof=try a.create(SC.Context);proof.*=.{.allocator=a,.registry=registry,.namespace_catalog=ns,.source=reader,.page_index=index,.title_index=titles};
return .{.a=a,.ns=ns,.registry=registry,.reader=reader,.proof=proof,.index_offset=@intCast(DS.pageRowRefOffset((try titles.lookup(index,"hello")) orelse return error.MissingAuthenticPage)),
.raw=try sourcePage(proof,a,"hello",0,2461,8580,147,"759cef5bf5cd680c3a30e47a6b532d4e69181545d6cf32a1af0af3b8fdc40bc8"),
.category_source=try sourcePage(proof,a,Case.target,14,2466,8876,84,"a43fd26f866cfae189c0c1ee5ed9d8a9f6079888b72614a28f45c83dbde132ef")};
}
fn sourcePage(p:*SC.Context,a:A,title:[]const u8,ns:u32,id:u64,rev:u64,size:usize,h:[]const u8)![]const u8{
const ref=(try p.title_index.lookup(p.page_index,title)) orelse return error.MissingAuthenticPage;const at=DS.pageRowRefOffset(ref);
const end=std.mem.indexOfScalarPos(u8,p.page_index,at,'\n') orelse p.page_index.len;const row=try DS.parsePageIndexLine(p.title_index.kind,p.page_index[at..end]);
try E(row.ns==ns and row.page_id==id and row.revision_id==rev and row.has_source and row.redirect==null);
try S(title,row.title);try S("wikitext",row.content_model);
if(DS.sourceLen(row.source)>16384)return error.AuthenticSourceCap;
const encoded=try p.source.readAlloc(a,row.source);const raw=if(row.source_needs_decode)try xml_decode.decodeSinglePassAlloc(a,encoded) else encoded;try hash(raw,size,h);return raw;
}
fn deinit(s:*@This())void{s.reader.deinit();}
fn codes(s:*@This())C.LanguageCodes{var c=languageCodes(s.registry,s.ns);c.source_category_ctx=s.proof;c.source_category_fn=SC.Context.callback;c.source_category_agreement_fn=SC.Context.agreementCallback;c.source_category_heading_fn=SC.Context.headingCallback;return c;}
fn compilePrepared(s:*@This(),e:BE.Expansion,agree:bool)!C.PreparedPage{
if(e.page_effect_metadata!=null)return error.UnexpectedHelloPageEffects;if(e.unsupported_parser_function)return error.UnsupportedHelloParserFunction;
try SL(u8,s.raw,e.source);var c=s.codes();if(!agree)c.source_category_agreement_fn=null;
var p:C.PreparedPage=.{.ns=.{.id=0,.kind=.language},.title="hello"};try p.compileWithPhasesAndRoot(s.a,c,e.source,s.raw,e.display_title,e.poem_metadata,e.missing_dependency_metadata,null,.parser_output);
if(p.records.items.len==1)try Case.output(s.a,if(agree)"hello-en.dpr" else "hello-withheld.dpr",p.records.items[0].payload);
try EQ(@as(usize,1),p.records.items.len);const r=p.records.items[0];try S("hello",r.title);try S(if(agree)"en" else "",r.language_code);
if(!agree)try S("Unclassified",r.key);
if(agree)try E(!p.fallbacks.missing_language_heading and !p.fallbacks.unresolved_language_heading);
const d=try s.decoded(p);try SL(u8,r.payload,try Codec.encodeBuildAlloc(s.a,d.display_title,d.sections,d.organization,d.references,d.media));return p;
}
fn decoded(s:*@This(),p:C.PreparedPage)!T.Entry{const r=p.records.items[0];return(try Codec.decodeAlloc(s.a,r.payload,r.title,r.kind,.{.heading=r.key,.code=r.language_code})).entry;}
fn sameBody(s:*@This(),x:C.PreparedPage,y:C.PreparedPage)!void{
const l=try s.decoded(x);var r=try s.decoded(y);
const english=s.registry.resolve("en") orelse return error.MissingEnglishCode;
try S(english.heading,x.records.items[0].key);try S("Unclassified",y.records.items[0].key);
try S(english.heading,l.language orelse return error.MissingOwnedLanguage);
try S("Unclassified",r.language orelse return error.MissingWithheldLanguage);
try S("en",l.language_code);try S("",r.language_code);
try EQ(@as(usize,1),l.sections.len);try EQ(@as(usize,1),r.sections.len);
try EQ(@as(u8,2),l.sections[0].level);
try S(english.heading,l.sections[0].title);try S("Unclassified",r.sections[0].title);
var root=r.sections[0];root.title=l.sections[0].title;
try D(l.sections[0],root);
const roots=[_]T.Section{root};r.sections=&roots;
r.language=l.language;r.language_code=l.language_code;
try D(l,r);
}
};
const Case = struct {
const B=Bridge;
const A=Builder.TiHelloQualificationAccess;
const T=Types;
const dir="compiler/tools/testdata/ti-hello/";
const root=dir++"expander";
const dump=dir++"input/pages.xml.zst";
const target="መደብ:ናይ እንግሊዝኛ ቛንቋ";
fn setup(a:std.mem.Allocator)!B {return B.init(a,root,dump);}
fn output(a:std.mem.Allocator,name:[]const u8,value:[]const u8)!void {
if(value.len>65536)return error.HelloOutputCap;
try std.Io.Dir.cwd().writeFile(std.testing.io,.{.sub_path=try std.fs.path.join(a,&.{"__HELLO_OUTPUT__",name}),.data=value});
}
fn acquire(b:*B)!BE.Expansion {
var worker=BE.Worker.init(std.testing.io,root,root++"/dict-bundle-expander",dump);
defer worker.deinit();
worker.timeout_ms=60000;
const id:BE.PageIdentity=.{.index_offset=b.index_offset,.page_id=2461,.revision_id=8580,.namespace=0};
const value=worker.expand(b.a,0,id,"hello",b.raw) catch |err| {
const evidence=std.json.Stringify.valueAlloc(b.a,.{.error_name=@errorName(err),.remote=worker.last_failure,.page_ordinal=@as(u64,0),.identity=id,.now_unix=worker.now_unix},.{}) catch |capture_error| {
std.debug.print("TI_HELLO Worker={s}; failure serialization={s}\n",.{@errorName(err),@errorName(capture_error)});return err;
};
output(b.a,"worker-failure.json",evidence) catch |capture_error| {
std.debug.print("TI_HELLO Worker={s}; failure output={s}\n",.{@errorName(err),@errorName(capture_error)});
};
return err;
};
const expanded=value orelse return error.UnexpectedHelloSkip;
const evidence=try std.json.Stringify.valueAlloc(b.a,.{.page_ordinal=@as(u64,0),.identity=id,.now_unix=worker.now_unix,.expansion=expanded,.generations=worker.generation,.oom_retry_attempts=worker.oom_retry_attempts},.{});
try output(b.a,"worker-output.json",evidence);
return expanded;
}
fn witness(a:std.mem.Allocator,entry:T.Entry)!void {
var text:std.ArrayList(u8)=.empty;
var targets:std.ArrayList([]const u8)=.empty;
for(entry.sections)|section| for(section.blocks)|block|{
try E(block.table==null and block.container==null and block.figure==null and block.flow==null and block.description_body==null);
for(block.spans)|span|{
try text.appendSlice(a,span.text);try text.appendSlice(a,span.trail);
if(span.kind==.link or span.kind==.external_link){
try E(span.kind==.link);
try S("መርሓባ",span.text);
try targets.append(a,span.target);
}
}
};
try EQ(@as(usize,1),targets.items.len);
try S("መርሓባ",targets.items[0]);
const label=std.mem.indexOf(u8,text.items,"ትግርኛ") orelse return error.MissingTranslationLabel;
const link=std.mem.indexOf(u8,text.items,"መርሓባ") orelse return error.MissingTranslationText;
try E(label<link);
}
const Category=struct{source:?[]const u8,ns:u32=14,redirect:bool=false,mismatch:bool=false,wrong_owner:bool=false,ok:bool=false,registry:?*const LR.Registry=null,generic:bool=false};
fn category(b:*B,c:Category,expected:Builder.ResolvedLanguage)!bool {
var tmp=std.testing.tmpDir(.{});defer tmp.cleanup();
const a=b.a;const io=std.testing.io;
const r=try std.fmt.allocPrint(a,".zig-cache/tmp/{s}",.{tmp.sub_path});
var f:TeCategoryFixture=.{.a=a};
const named=if(c.generic)"መደብ:unrelated-route-control" else target;
const generic_support=c.generic or (c.source!=null and eq(c.source.?,"[[Category:English పదాలు]]"));
try f.page("መደብ:unused-control",14,"","wikitext");
if(c.source)|body|try f.page(named,c.ns,body,"wikitext");
if(generic_support){
const template_ns=b.ns.byId(10) orelse return error.MissingTemplateNamespace;
try f.page(try std.fmt.allocPrint(a,"{s}:topic cat",.{template_ns.name}),10,TeCategoryCaptured.topic_template,"wikitext");
try f.page("መደብ:English పదాలు",14,"{{topic cat|en|English పదాలు}}","wikitext");
}
if(c.redirect){
const old=try std.fmt.allocPrint(a,"{s}\t\t",.{named});
const new=try std.fmt.allocPrint(a,"{s}\tother\t",.{named});
const changed=try std.mem.replaceOwned(u8,a,f.index.items,old,new);
try E(!eq(changed,f.index.items));f.index.items=changed;
}
const inp=try std.fs.path.join(a,&.{r,"input.xml"});
const idx=try std.fs.path.join(a,&.{r,"page-index.tsv"});
const tidx=try std.fs.path.join(a,&.{r,DS.page_title_index_filename});
try std.Io.Dir.cwd().writeFile(io,.{.sub_path=inp,.data=f.source.items});
try std.Io.Dir.cwd().writeFile(io,.{.sub_path=idx,.data=f.index.items});
try DS.buildPageTitleIndex(io,a,idx,tidx);
var index=try mmapPath(io,idx);defer index.deinit();
var title=try mmapPath(io,tidx);defer title.deinit();
var reader=try DS.SourceReader.open(io,a,a,inp,.raw_xml,null);defer reader.deinit();
var proof:SC.Context=.{.allocator=a,.registry=c.registry orelse b.registry,.namespace_catalog=b.ns,.source=&reader,.page_index=index.bytes,.title_index=try DS.PageTitleIndex.init(title.bytes)};
if(generic_support){
const owner=(try proof.resolve("መደብ:English పదాలు")) orelse return error.MissingGenericSourceOwner;
try S("en",owner.code);
try E(proof.template_support==true);
}
if(c.mismatch)proof.title_index.page_index_size+=1;
return SC.Context.agreementCallback(&proof,named,if(c.wrong_owner).{.code="ti",.heading="Tigrinya"} else expected);
}
};
test "TI hello authentic root label normal indexed agreement and encoded body conservation" {
var arena=std.heap.ArenaAllocator.init(std.testing.allocator);defer arena.deinit();
const a=arena.allocator();var b=try Case.setup(a);defer b.deinit();
const expanded=try Case.acquire(&b);
const owned=try b.compilePrepared(expanded,true);
const withheld=try b.compilePrepared(expanded,false);
try b.sameBody(owned,withheld);
try Case.witness(a,try b.decoded(owned));
}
test "TI hello indexed category authentication refusals and generic route conservation" {
var arena=std.heap.ArenaAllocator.init(std.testing.allocator);defer arena.deinit();
const a=arena.allocator();var b=try Case.setup(a);defer b.deinit();
const C=Builder;
const resolved=b.registry.resolveStrong("እንግሊዝኛ") orelse b.registry.resolveSourceTrusted("እንግሊዝኛ") orelse return error.MissingAuthenticEnglishOwner;
const owner:C.ResolvedLanguage=.{.code=resolved.code,.heading=resolved.heading};
var count:usize=0;
const cases=[_]Case.Category{
.{.source=b.category_source,.ok=true},
.{.source="ናይ እንግሊዝኛ ቃላት\n\n[[Category:ቋንቋታት|ትግርኛ]]"},
.{.source="ናይ ትግርኛ ቃላት\n\n[[Category:ቋንቋታት|እንግሊዝኛ]]"},
.{.source="ናይ እንግሊዝኛ ቃላት\n\n[[Category:ቋንቋታት|እንግሊዝኛ]]\n[[Category:ትግርኛ]]"},
.{.source="<nowiki>ናይ እንግሊዝኛ ቃላት\n\n[[Category:ቋንቋታት|እንግሊዝኛ]]</nowiki>"},
.{.source=null},
.{.source=b.category_source,.wrong_owner=true},
.{.source=b.category_source,.ns=0},
.{.source=b.category_source,.redirect=true},
.{.source=b.category_source,.mismatch=true},
};
for(cases,0..)|c,i|{
std.debug.print("TI_HELLO_CATEGORY index={d}\n",.{i});
const result=Case.category(&b,c,owner);
if(c.mismatch)try ER(error.PageTitleIndexMismatch,result) else try EQ(c.ok,try result);
count+=1;
}
{
var changed=try loadLanguageRegistry(std.testing.io,a,Case.root,b.ns);
try S("en",(changed.resolve("እንግሊዝኛ") orelse return error.MissingOriginalLabel).code);
const owned=changed.arena.allocator();
try changed.names.put(owned,try owned.dupe(u8,"እንግሊዝኛ"),try owned.dupe(u8,"ti"));
_ = changed.english_added_aliases.remove("እንግሊዝኛ");
const ordinary=changed.resolve("እንግሊዝኛ") orelse return error.OrdinaryConflictSetupUnresolved;
try S("ti",ordinary.code);
try E(changed.codes.contains("en") and changed.codes.contains("ti"));
try S((b.registry.resolve("ti") orelse return error.MissingTigrinyaCode).heading,ordinary.heading);
std.debug.print("TI_HELLO_CATEGORY ordinary_label_conflict\n",.{});
try E(!try Case.category(&b,.{.source=b.category_source,.registry=&changed},owner));count+=1;
}
{
var changed=LR.Registry.empty(a);
const ti=(b.registry.resolve("ti") orelse return error.MissingTigrinyaCode).heading;
try changed.addTsv(try std.fmt.allocPrint(a,"# iso-639-3\nen\t{s}\tእንግሊዝኛ\nti\t{s}\n",.{owner.heading,ti}));
const ordinary=changed.resolve("እንግሊዝኛ") orelse return error.MissingUntrustedOrdinary;
try E(changed.codes.contains("en") and changed.codes.contains("ti"));
try S("en",ordinary.code);try S(owner.heading,ordinary.heading);
try S(ti,(changed.resolve("ti") orelse return error.MissingTigrinyaCode).heading);
try E(changed.resolveStrong("እንግሊዝኛ")==null and changed.resolveTrusted("እንግሊዝኛ")==null and changed.resolveSourceTrusted("እንግሊዝኛ")==null);
std.debug.print("TI_HELLO_CATEGORY no_source_trusted_label\n",.{});
try E(!try Case.category(&b,.{.source=b.category_source,.registry=&changed},owner));count+=1;
}
std.debug.print("TI_HELLO_ROUTE unrelated_TI_NS14_target_preserves_generic_acceptance\n",.{});
try E(try Case.category(&b,.{.source="[[Category:English పదాలు]]",.generic=true},owner));count+=1;
std.debug.print("TI_HELLO_ROUTE exact_named_category_authentication_failure_never_falls_through\n",.{});
try E(!try Case.category(&b,.{.source="[[Category:English పదాలు]]"},owner));count+=1;
try EQ(@as(usize,14),count);
}
const Proxy=struct {
registry:*const LR.Registry, case:u8,
fn resolve(raw:?*const anyopaque,label:[]const u8)?Builder.ResolvedLanguage {
const self:*const @This()=@ptrCast(@alignCast(raw orelse return null));
if((self.case==25 and eq(label,"እንግሊዝኛ")) or
(self.case==26 and eq(label,"ናይ እንግሊዝኛ ቛንቋ")))return .{.code="ti",.heading="Tigrinya"};
const found=self.registry.resolve(label) orelse return null;return .{.code=found.code,.heading=found.heading};
}
fn authority(raw:?*const anyopaque,label:[]const u8,comptime use_strong:bool)?Builder.ResolvedLanguage {
const self:*const @This()=@ptrCast(@alignCast(raw orelse return null));
if(eq(label,"ናይ እንግሊዝኛ ቛንቋ")){
if(self.case==27 or (self.case==37 and use_strong) or (self.case==38 and !use_strong))return .{.code="ti",.heading="Tigrinya"};
if(self.case==37 or self.case==38)return null;
}
const found=(if(use_strong)self.registry.resolveStrong(label) else self.registry.resolveTrusted(label)) orelse return null;
return .{.code=found.code,.heading=found.heading};
}
fn strong(raw:?*const anyopaque,label:[]const u8)?Builder.ResolvedLanguage{return authority(raw,label,true);}
fn trusted(raw:?*const anyopaque,label:[]const u8)?Builder.ResolvedLanguage{return authority(raw,label,false);}
fn refuse(_: ?*anyopaque,_:[]const u8,_:Builder.ResolvedLanguage)anyerror!bool {return false;}
};
test "TI hello root recognizer refusals and unowned homepage boundary" {
var arena=std.heap.ArenaAllocator.init(std.testing.allocator);defer arena.deinit();
const a=arena.allocator();var b=try Case.setup(a);defer b.deinit();
const A=Case.A;const hello=b.raw;
const ordinary=b.codes();
try S("en",(try A.owner(ordinary,"hello",hello,.{.bytes=hello})).?.code);
const mutations=[_]struct{usize,usize,[]const u8}{
.{99,147,""},
.{110,145,"ትግርኛ"},
.{147,147,"\n[[Category:ትግርኛ]]"},
.{147,147,"\n[[Category:Unknown]]"},
.{101,101,":"},
.{110,110,"Unknown|"},
.{99,147,"<!--[[Category:ናይ እንግሊዝኛ ቛንቋ]]-->"},
.{99,147,"<nowiki>[[Category:ናይ እንግሊዝኛ ቛንቋ]]</nowiki>"},
.{26,31,"other"},
.{3,18,"ትግር"},
.{3,36,""},
.{0,147,try join(a,&.{"<!--",hello,"-->"})},
.{0,147,try join(a,&.{"<nowiki>",hello,"</nowiki>"})},
.{0,147,try join(a,&.{"{{x|",hello,"}}"})},
.{0,0,"note\n"},
.{147,147,"\n==ትግርኛ==\nother"},
.{81,97,"hello"},
.{83,95,""},
.{21,25,":'''"},
};
var count:usize=0;
for(mutations,0..)|m,i|{
const changed=try join(a,&.{hello[0..m[0]],m[2],hello[m[1]..]});
std.debug.print("TI_HELLO_REFUSAL index={d}\n",.{i});
try E((try A.owner(ordinary,"hello",changed,.{.bytes=changed}))==null);count+=1;
}
for(19..39)|n|{
var ns=b.ns.*;var codes=ordinary;codes.namespace_catalog=&ns;
var raw:?[]const u8=hello;var tracked:A.Source=.{.bytes=hello};
var proxy:Proxy=.{.registry=b.registry,.case=@intCast(n)};
switch(n){
19=>ns.wiki="sswiktionary",20=>ns.content_language="ss",21=>ns.dump_date="20260901",
22=>raw=null,23=>codes.resolve_fn=null,
24=>{codes.strong_fn=null;codes.trusted_fn=null;},
25,26,27,37,38=>{codes.ctx=&proxy;codes.resolve_fn=Proxy.resolve;codes.strong_fn=Proxy.strong;codes.trusted_fn=Proxy.trusted;},
28=>codes.source_category_agreement_fn=null,
29=>codes.source_category_agreement_fn=Proxy.refuse,
30=>tracked.unknown=true,31=>tracked.lost_missing_range=true,
32=>tracked.ranges=&.{.{.start=0,.end=3,.occurrence=1}},
33=>tracked.generated_source="held-other-source",
34=>tracked.bytes=try join(a,&.{hello,"\n"}),
35=>tracked.literal_curly_ranges=&.{undefined},
36=>tracked.generated_links=&.{undefined},
else=>unreachable,
}
if(n==27 or n==37 or n==38){
const label="ናይ እንግሊዝኛ ቛንቋ";
const strong=codes.strong_fn.?(codes.ctx,label);const trusted=codes.trusted_fn.?(codes.ctx,label);
if(n==38)try E(strong==null) else try S("ti",(strong orelse return error.MissingStrongConflict).code);
if(n==37)try E(trusted==null) else try S("ti",(trusted orelse return error.MissingTrustedConflict).code);
}
std.debug.print("TI_HELLO_REFUSAL index={d}\n",.{n});
try E((try A.owner(codes,"hello",raw,tracked))==null);count+=1;
}
try EQ(@as(usize,39),count);
const home=try Bridge.sourcePage(b.proof,a,"መበገሲ ገጽ",0,1634,9392,11291,"f40916f5bcbe4ef0dcebbad10777a8a6337976e0c87c9b94b80caedf1687fb1c");
try E((try A.owner(ordinary,"መበገሲ ገጽ",home,.{.bytes=home}))==null);
}

};
comptime { if(@import("builtin").is_test)_=TiHelloQualification; }

// ENCODER_ONLY_HELPER
pub const TiHelloQualificationAccess = struct {
pub const Source = MissingText;
pub fn owner(codes: LanguageCodes, title: []const u8, raw: ?[]const u8,
source: Source) !?ResolvedLanguage
{
return tigrinyaLabelledHeadword(codes, title, raw, source);
}
};
