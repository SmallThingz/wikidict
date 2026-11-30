import os,sys,pathlib,json,hashlib,tarfile,fcntl,resource,gzip,signal,time
R=pathlib.Path('/workspace/wikidict');O=pathlib.Path(sys.argv[1]);S=O/'source';P=json.loads(gzip.decompress((O/'plan.json.gz').read_bytes()))
def expired(sig,frame):raise TimeoutError('source-stage absolute lifecycle deadline')
signal.signal(signal.SIGALRM,expired)
left=P['deadline_monotonic']-time.monotonic()
if left<=0:raise TimeoutError('source-stage absolute lifecycle deadline')
signal.setitimer(signal.ITIMER_REAL,left)
as_old=resource.getrlimit(resource.RLIMIT_AS);cpu_old=resource.getrlimit(resource.RLIMIT_CPU)
resource.setrlimit(resource.RLIMIT_AS,(256<<20,as_old[1]));resource.setrlimit(resource.RLIMIT_CPU,(120,cpu_old[1]))
os.environ['PYTHONDONTWRITEBYTECODE']='1';os.environ['TMPDIR']=str(O/'ram')
v=os.statvfs(S);assert v.f_blocks*v.f_frsize==P['source_tmpfs_cap']
t=P['source_tar']
# --ro-bind-data copies the sealed source once; bwrap closes the original
# input FD before this stage. Only the copied archive and source tmpfs coexist.
f=(O/'source.tar').open('rb')
assert os.fstat(f.fileno()).st_size==t['bytes']<=P['source_tar_cap']
assert hashlib.file_digest(f,'sha256').hexdigest()==t['sha256'];f.seek(0)
rows={x['path']:x for x in P['source_manifest']};seen=set()
with tarfile.open(fileobj=f,mode='r|') as arc:
 for m in arc:
  assert m.isfile() and m.name in rows and m.name not in seen and not m.pax_headers
  x=rows[m.name];assert m.size==x['bytes'] and m.mode==(0o555 if x['mode']=='100755' else 0o444)
  dst=S/m.name;assert dst.is_relative_to(S) and '..' not in pathlib.PurePosixPath(m.name).parts
  dst.parent.mkdir(parents=True,exist_ok=True)
  h=hashlib.sha256();n=0
  with arc.extractfile(m) as inp,dst.open('xb') as out:
   while b:=inp.read(1<<20):h.update(b);n+=len(b);out.write(b)
  assert n==x['bytes'] and h.hexdigest()==x['sha256'];dst.chmod(m.mode);seen.add(m.name)
assert seen==set(rows);f.close()
receipt={'schema':'ln-current46d.source-tar-materialization.v1','source_files':len(seen),'sealed_tar':t,'verified_all':True,'source_tmpfs_cap':P['source_tmpfs_cap'],'used_final':os.statvfs(S).f_frsize*(os.statvfs(S).f_blocks-os.statvfs(S).f_bfree)}
(O/'source-stage.json').write_text(json.dumps(receipt,sort_keys=True)+'\n')
cmd=[P['toolpins'][1]['path'],'--die-with-parent','--unshare-net','--ro-bind','/','/','--dev','/dev','--proc','/proc','--bind',str(O),str(O),'--bind',str(O/'ram'),str(O/'ram')]
for name in ('build.zig','build.zig.zon','compiler/src','compiler/tools','renderer/src'):cmd+=['--ro-bind',str(S/name),str(R/name)]
cmd+=['--chdir',str(R),P['toolpins'][2]['path'],'-B',str(O/'child.py'),str(O)]
assert len(cmd)<100
resource.setrlimit(resource.RLIMIT_AS,as_old);resource.setrlimit(resource.RLIMIT_CPU,cpu_old)
signal.setitimer(signal.ITIMER_REAL,0)  # Parent pipe pump bounds the exec handoff.
os.execv(cmd[0],cmd)
