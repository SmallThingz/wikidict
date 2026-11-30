import ast,difflib,gzip,io,json,tarfile
from pathlib import Path
ROOT=Path(__file__).resolve().parent;REPO=ROOT.parent.parent
def held(p,h):
 b=p.read_bytes()
 if sha(b)!=h:raise ValueError('Held input differs:'+str(p))
 return b
def once(s,a,b):
 if s.count(a)!=1:raise ValueError('Exact source anchor:'+a[:80])
 return s.replace(a,b)
def data(name):
 f=json.loads((ROOT/'freeze.json').read_bytes());row=f['inputs'][name]
 b=held(REPO/name,row['sha256'])
 if len(b)!=row['bytes']:raise ValueError('Input length')
 return b
def write(p,b):
 p.parent.mkdir(parents=True,exist_ok=True)
 with p.open('xb') as f:f.write(b);f.flush()
def replace(p,b):
 if p.stat().st_nlink!=1:raise ValueError('Aliased source')
 p.unlink();write(p,b)
INSERT=[
("compiler/src/encoder/blob_builder.zig",4960,r"""}

// The dated TI root headword is distinct from its following translation label.
// No punctuation default or category-only attribution is added to other routes.
fn tigrinyaLabelledHeadword(codes: LanguageCodes, title: []const u8, raw_source: ?[]const u8, expanded: MissingText) !?ResolvedLanguage {
    const ns = codes.namespace_catalog orelse return null;
    if (!std.mem.eql(u8, ns.wiki, "tiwiktionary") or !std.mem.eql(u8, ns.content_language, "ti") or
        !std.mem.eql(u8, ns.dump_date, "20261001")) return null;
    const raw = raw_source orelse return null;
    if (raw.len > 4096 or title.len == 0 or expanded.unknown or expanded.lost_missing_range or
        expanded.ranges.len != 0 or expanded.literal_curly_ranges.len != 0 or
        expanded.generated_links.len != 0 or expanded.generated_source != null or
        !std.mem.eql(u8, raw, expanded.bytes) or !std.mem.startsWith(u8, raw, "'''")) return null;
    const ordinary = codes.resolve_fn orelse return null;
    const agrees = codes.source_category_agreement_fn orelse return null;
    const Shape = struct {
        const Field = struct { label: []const u8, value: []const u8 };
        fn field(line: []const u8) ?Field {
            if (!std.mem.startsWith(u8, line, "'''")) return null;
            const end = std.mem.indexOfPos(u8, line, 3, "''': ") orelse return null;
            const label = line[3..end];
            const value = line[end + "''': ".len ..];
            if (label.len == 0 or value.len == 0 or
                !std.mem.eql(u8, label, std.mem.trim(u8, label, " ")) or
                std.mem.indexOfAny(u8, label, "'{}[]<>&|=:\t\r\n") != null) return null;
            return .{ .label = label, .value = value };
        }
    };
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    const first = Shape.field(lines.next() orelse return null) orelse return null;
    if (!std.mem.eql(u8, first.value, title) or
        std.mem.indexOfAny(u8, title, "'{}[]<>&|=:\t\r\n") != null) return null;
    const labelled = ordinary(codes.ctx, first.label) orelse return null;
    const owner = plainBoldPrefixAuthority(codes, first.label) orelse return null;
    if (!std.mem.eql(u8, labelled.code, owner.code) or !std.mem.eql(u8, owner.code, "en")) return null;
    if (!std.mem.eql(u8, lines.next() orelse return null, "'''''ተርጓሚ'''''<br/>")) return null;
    const translation = Shape.field(lines.next() orelse return null) orelse return null;
    if (!std.mem.eql(u8, translation.label, "ትግርኛ")) return null;
    const translation_owner = plainBoldPrefixAuthority(codes, translation.label) orelse return null;
    if (!std.mem.eql(u8, translation_owner.code, "ti")) return null;
    const link = translation.value;
    if (link.len <= 4 or !std.mem.startsWith(u8, link, "[[") or !std.mem.endsWith(u8, link, "]]")) return null;
    const target = link[2 .. link.len - 2];
    if (std.mem.trim(u8, target, " ").len == 0 or
        std.mem.indexOfAny(u8, target, "'{}[]<>&|=:#\t\r\n") != null) return null;
    const category_line = lines.next() orelse return null;
    if (lines.next() != null or category_line.len <= 4 or
        !std.mem.startsWith(u8, category_line, "[[") or !std.mem.endsWith(u8, category_line, "]]")) return null;
    const category = category_line[2 .. category_line.len - 2];
    if (category.len == 0 or category[0] == ':' or !std.mem.eql(u8, category, std.mem.trim(u8, category, " ")) or
        std.mem.indexOfAny(u8, category, "'{}[]<>&|=#\t\r\n") != null) return null;
    const selected = ns.ofTitle(category);
    if (selected.id != 14) return null;
    // Ordinary as well as trusted conflicting category meanings veto recovery.
    if (ordinary(codes.ctx, selected.text)) |other|
        if (!std.mem.eql(u8, owner.code, other.code)) return null;
    if (plainBoldPrefixAuthority(codes, selected.text)) |other|
        if (!std.mem.eql(u8, owner.code, other.code)) return null;
    if (!try agrees(codes.source_category_ctx, category, owner)) return null;
    // Only attribution changes: the complete authored body and link stay intact.
    return owner;
"""),
("compiler/src/encoder/blob_builder.zig",7365,r"""                (try tigrinyaLabelledHeadword(codes, title, raw_source, source_missing)) orelse
"""),
("compiler/tools/source_category_language.zig",388,r"""// Exact retained p2466/r8876 declaration; this only corroborates an existing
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

"""),
("compiler/tools/source_category_language.zig",562,r"""        if (std.mem.eql(u8, self.namespace_catalog.wiki, "tiwiktionary") and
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
"""),
]
BIND={"compiler/src/encoder/blob_builder.zig":[[1909187,"6d68e711f98c244c03af8c64aa27a472bf7af86b147edd19b8adf38973161d64"],[1913389,"73d51ad29dc80c5771fedb4e28ca025a74c4ae3f7c83e3624fa5713914ea705d"]],"compiler/tools/source_category_language.zig":[[35095,"a2fc515e1b93213e573061591c34c6a986c5f64576a42ed5540e4eaf7b9a1c9d"],[37583,"86d86081c43865e93f51696a7e26197ab6b50c4843240be6f3a77d0eeb83fa1d"]]}
def materialize(project,out,ram):
 runtime=data('.tmp/euler-ti-planet-paint-ordinary01/runtime.py').decode()
 node=next(n for n in ast.parse(runtime).body if isinstance(n,ast.FunctionDef) and n.name=='apply_retained_heading_fix')
 ns={**globals()}
 text=once(ast.get_source_segment(runtime,node),'path.write_bytes(after)','replace(path,after)')
 exec(compile(text,'#retained-production-heading-only','exec'),ns)
 heading=ns['apply_retained_heading_fix'](project)
 manifest=catalogue()
 if len(manifest)!=3340 or {str(p.relative_to(project)) for p in project.rglob('*') if p.is_file()}!=set(manifest):raise ValueError('Graph membership')
 for name,expected in manifest.items():
  b=(project/name).read_bytes()
  if [len(b),sha(b)]!=expected:raise ValueError('Whole input graph:'+name)
 delta='';inverse=''
 for name,(pre,post) in BIND.items():
  p=project/name;b=p.read_bytes()
  if [len(b),sha(b)]!=pre:raise ValueError('Hello preimage')
  rows=b.decode().splitlines(True);new=list(rows)
  edits=sorted((line,add) for n,line,add in INSERT if n==name)
  for line,add in reversed(edits):new[line:line]=add.splitlines(True)
  value=''.join(new).encode()
  if [len(value),sha(value)]!=post:raise ValueError('Hello postimage')
  undo=list(new);offset=0;spans=[]
  for line,add in edits:
   n=len(add.splitlines(True));spans.append((line+offset,n,add));offset+=n
  for line,n,add in reversed(spans):
   if ''.join(undo[line:line+n])!=add:raise ValueError('Inverse operand')
   del undo[line:line+n]
  if ''.join(undo).encode()!=b:raise ValueError('Inverse restoration')
  delta+=''.join(difflib.unified_diff(rows,new,fromfile='a/'+name,tofile='b/'+name))
  inverse+=''.join(difflib.unified_diff(new,rows,fromfile='a/'+name,tofile='b/'+name))
  replace(p,value)
 if len(delta.encode())!=8680 or sha(delta.encode())!='7b485d4108d440a4bb2635921cb86a8e01909d83148dd1221feb8a228a14f5b7' or sha(inverse.encode())!='6a0dd7c1be7042d01e980302b3692480050c99fd4e51ba2ea734d2defab4162d':raise ValueError('Canonical delta custody')
 custody=json.loads(data('.tmp/parent-ti-whole01/worker-custody.json'))['members']
 wanted={n for n in custody if n!='expander/.compiler-inputs.lock'}
 if len(wanted)!=35:raise ValueError('Exact runtime member census')
 fixture=project/'compiler/tools/testdata/ti-hello';seen=set()
 with tarfile.open(fileobj=io.BytesIO(data('.tmp/parent-ti-whole01/fresh-ti-expander.tar.xz')),mode='r:xz') as archive:
  for item in archive:
   n=item.name
   if n not in wanted:continue
   row=custody[n]
   if n in seen or not item.isfile() or item.size!=row['bytes'] or Path(n).is_absolute() or '..' in Path(n).parts:raise ValueError('Unsafe selected member')
   b=archive.extractfile(item).read(row['bytes']+1)
   if len(b)!=row['bytes'] or sha(b)!=row['sha256']:raise ValueError('Member bytes')
   write(fixture/n,b);seen.add(n)
 if seen!=wanted:raise ValueError('Missing runtime member')
 target=ram/'hello-output';target.mkdir()
 tests=(ROOT/'tests.zig').read_text()
 if tests.count('__HELLO_OUTPUT__')!=1 or tests.count('// ENCODER_ONLY_HELPER')!=1:raise ValueError('Test boundaries')
 tools,helper=tests.replace('__HELLO_OUTPUT__',str(target)).split('// ENCODER_ONLY_HELPER')
 for name,extra in [('compiler/tools/blob_build.zig',tools),('compiler/src/encoder/blob_builder.zig',helper)]:
  p=project/name;replace(p,p.read_bytes()+b'\n'+extra.encode())
 write(out/'candidate.patch.gz',gzip.compress(delta.encode(),mtime=0))
 write(out/'source-proof.json',(json.dumps(dict(heading=heading,hello=BIND,workers={n:custody[n] for n in sorted(wanted)},controls=53,executed=False,whole=False),sort_keys=True)+'\n').encode())
def retain(ram,out,success):
 names=set()
 for p in (ram/'hello-output').iterdir():
  if p.name not in ('hello-en.dpr','hello-withheld.dpr','worker-output.json','worker-failure.json') or not p.is_file() or p.stat().st_size>65536:raise ValueError('Output custody cap')
  raw=p.read_bytes();write(out/p.name,raw)
  if (out/p.name).read_bytes()!=raw:raise ValueError('Output custody readback')
  names.add(p.name)
 if success and names!={'worker-output.json','hello-en.dpr','hello-withheld.dpr'}:raise ValueError('Missing success output or failure-only output present')

