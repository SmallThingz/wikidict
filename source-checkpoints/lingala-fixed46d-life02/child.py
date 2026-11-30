
import os,sys,json,pathlib,time,hashlib,traceback,subprocess,tarfile,io,gzip,base64,re,signal
R=pathlib.Path('/workspace/wikidict');OUT=pathlib.Path(sys.argv[1]);RAM=OUT/'ram';P=json.loads(gzip.decompress((OUT/'plan.json.gz').read_bytes()));M=1<<20
assert P['selectors']==['Lingala dated setembe ar row joins original DPR5 and space-only pair', 'Lingala exact empty template keeps diagnosis and refuses borrowed contexts']
os.chdir(R);os.environ.update(TMPDIR=str(RAM),ZIG_GLOBAL_CACHE_DIR=str(RAM/'global'),ZIG_LOCAL_CACHE_DIR=str(RAM/'local'),C_INCLUDE_PATH=str(R/'.tmp/toolchain/usr/include'),PYTHONDONTWRITEBYTECODE='1',LD_LIBRARY_PATH=str(R/'.tmp/toolchain/usr/lib/x86_64-linux-gnu'))
os.sched_setaffinity(0,{P['cpu']})
W=RAM/'reports'
def sha(p):
 with open(p,'rb') as f:
  a=os.fstat(f.fileno());h=hashlib.file_digest(f,'sha256').hexdigest();b=os.fstat(f.fileno())
 assert (a.st_size,a.st_mtime_ns,a.st_ctime_ns)==(b.st_size,b.st_mtime_ns,b.st_ctime_ns),str(p)
 return {'bytes':b.st_size,'sha256':h}
def allocated(root):
 return root.stat().st_blocks*512+sum(p.lstat().st_blocks*512 for p in root.rglob('*') if p!=RAM and not p.is_relative_to(RAM) and p!=OUT/'source' and not p.is_relative_to(OUT/'source') and p!=OUT/'source.tar')
def put(p,b):
 if p.parent==OUT:
  if p.exists():raise FileExistsError(str(p))
  if allocated(OUT)+((len(b)+4095)//4096)*4096+65536>P['profile']['persistent_max']:raise RuntimeError('inclusive2MiB retention cap')
 with p.open('xb') as f:f.write(b);f.flush();os.fsync(f.fileno())
def save(p,x):put(p,(json.dumps(x,sort_keys=True,separators=(',',':'))+'\n').encode())
res={'schema':'ln-current46d.focused-native.child.v1','passed':False,'phases':[],'native_started':False,'compiler_invocations':0,'canonical_writes':0,'whole_edition':False,'selected':P['selectors'],'source_before':False,'source_after':False}
res.update(failure_latched=False,secondary_failures=[],execution_passed=False,evidence_complete=False)

class ChildDeadline(TimeoutError):
 pass
def clock_expired(sig,frame):raise ChildDeadline('child lifecycle deadline')
def child_remaining(until):
 left=until-time.monotonic()
 if left<=0:raise ChildDeadline('child lifecycle deadline')
 return left
def child_arm(until):
 global _child_timer_deadline
 signal.setitimer(signal.ITIMER_REAL,child_remaining(until));_child_timer_deadline=until
def child_disarm():
 global _child_timer_deadline
 signal.setitimer(signal.ITIMER_REAL,0);_child_timer_deadline=None
def remember(label,e):
 res['passed']=False;res['failure_latched']=True
 row={'stage':label,'error':repr(e)[:2048]}
 if 'primary_failure' not in res:
  res['primary_failure']=row;res['error']=row['error']
 elif len(res['secondary_failures'])<24:res['secondary_failures'].append(row)
 else:res['secondary_failure_overflow']=True
def final_attempt(label,fn):
 enclosing=globals().get('_child_timer_deadline')
 selected=P['work_deadline_monotonic']
 if enclosing is not None:selected=min(selected,enclosing)
 try:
  child_arm(selected)
  value=fn();child_remaining(selected)
  return True,value
 except BaseException as e:
  remember(label,e);return False,None
 finally:
  try:
   child_disarm()
   if enclosing is not None:child_arm(enclosing)
  except BaseException as e:
   remember(label+'.enclosing_timer',e)
   raise
def payload_put_once(p,body):
 # A prior completed payload survives a later metadata/RAM write failure.
 if p.exists():
  actual=sha(p)
  if actual!={'bytes':len(body),'sha256':hashlib.sha256(body).hexdigest()}:
   raise RuntimeError('existing partial/mismatched payload retained; never overwritten')
  return
 put(p,body)
 if sha(p)!={'bytes':len(body),'sha256':hashlib.sha256(body).hexdigest()}:
  raise RuntimeError('payload readback mismatch')
def payload_json_once(p,obj):
 payload_put_once(p,(json.dumps(obj,sort_keys=True,separators=(',',':'))+'\n').encode())

def phase(label,argv,seconds):
 remaining=P['deadline_monotonic']-time.monotonic()
 if remaining<=0:raise TimeoutError('native1800 deadline')
 stdout=W/(label+'.stdout');stderr=W/(label+'.stderr');guard=W/(label+'-guard.json')
 row={'label':label,'argv':argv,'exit':None};res['phases'].append(row);error=None
 boot="import os,sys; a=os.open(sys.argv[1],os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600); b=os.open(sys.argv[2],os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600); os.dup2(a,1); os.dup2(b,2); os.close(a); os.close(b); os.execv(sys.argv[3],sys.argv[3:])"
 print(json.dumps({'event':'phase','label':label,'unix':time.time()}),flush=True)
 try:
  row['exit']=limits.supervise_watchdog(argv=['-c',boot,str(stdout),str(stderr),*argv],report_path=guard,wall_seconds=min(seconds,remaining),memory_limit_bytes=P['profile']['process_memory'],address_space_limit_bytes=P['profile']['address_space'],max_tasks=P['profile']['tasks'],max_cpus=1,max_open_files=512,disk_paths=[R],disk_floor_bytes=P['profile']['floor'])
 except BaseException as e:
  error=e;remember(label+'.supervision',e);row['exception']=repr(e);row['traceback']=traceback.format_exc()
 finally:
  row['evidence_errors']=[]
  try:
   g=json.loads(guard.read_text());row['guard']=g;res['native_started']|=g.get('runtime_started',False)
   row['cleanup']=g.get('cleanup_complete') is True
  except BaseException as e:row['evidence_errors'].append('guard '+repr(e))
  for name,p in [('stdout',stdout),('stderr',stderr)]:
   try:row[name]=sha(p)
   except BaseException as e:row['evidence_errors'].append(name+' '+repr(e))
  try:save(W/(label+'-phase.json'),row)
  except BaseException as e:
   remember(label+'.phase_report',e)
   if error is None:error=e
  print(json.dumps({'event':'phase_return','label':label,'exit':row['exit'],'exception':row.get('exception'),'cleanup':row.get('cleanup')}),flush=True)
 if error:raise error
 if row['evidence_errors'] or not row.get('cleanup'):raise RuntimeError('phase cleanup/evidence incomplete')
 return row['exit']
def capture_payload(label):
 raw=(W/(label+'.stderr')).read_bytes()
 matches=re.findall(rb'^LN_ROW2300_CODEC_V1 bytes=([0-9]+) base64=([A-Za-z0-9+/=]+)$',raw,re.M)
 if len(matches)>1:raise ValueError('duplicate native payload marker')
 records=[line.decode('utf-8','strict') for line in raw.splitlines() if line.startswith(b'LN_ROW2300_')]
 if not matches:return {'present':False,'reason':'new native selector emitted no successful original-case codec payload'}
 declared,encoded=matches[0];body=base64.b64decode(encoded,validate=True)
 if len(body)!=int(declared) or not 4<=len(body)<=65536 or not body.startswith(b'DPR'):raise ValueError('invalid native payload marker')
 out=OUT/'actual-codec-payload.bin'
 payload_put_once(out,body)
 p={'present':True,'path':str(out),**sha(out),'origin':'actual selected Encoder stderr marker','stored_not_synthesized':True}
 # Record the verified durable payload before any later optional RAM operation.
 res['payload']=p
 payload_json_once(OUT/'actual-codec-payload.json',p)
 for name,fn in [
  ('RAM payload',lambda:payload_put_once(W/'original-case.dpr',body)),
  ('RAM payload markers',lambda:payload_json_once(W/'payload-markers.json',{'lines':records,'native_codec_payload_present':True}))]:
  try:fn()
  except BaseException as e:remember(name,e)
 return p
def posts():
 bad=[]
 for x in P['source_manifest']:
  v=sha(R/x['path'])
  if v!={k:x[k] for k in ('bytes','sha256')}:bad.append(x['path'])
 return bad
def collect_child_archive():
 files=sorted(x for x in W.rglob('*') if x.is_file());total=sum(x.stat().st_size for x in files)
 assert total<=20*M,('evidence-uncompressed-bound',total)
 buf=io.BytesIO()
 with tarfile.open(fileobj=buf,mode='w:xz',preset=1) as t:
  for p in files:
   body=p.read_bytes();info=tarfile.TarInfo(p.relative_to(W).as_posix());info.size=len(body);info.mode=0o444;info.mtime=0;t.addfile(info,io.BytesIO(body))
 packed=buf.getvalue();assert len(packed)<=768*1024,('evidence-compressed-bound',len(packed))
 with tarfile.open(fileobj=io.BytesIO(packed),mode='r|xz') as t:
  for m in t:
   body=t.extractfile(m).read();assert body==(W/m.name).read_bytes()
 disk=os.statvfs(R);available=disk.f_bavail*disk.f_frsize
 assert available>=P['profile']['floor']+P['profile']['peer']+len(packed)+65536,(available,len(packed))
 dst=OUT/'evidence-current46d-cdd5.tar.xz';put(dst,packed)
 assert sha(dst)=={'bytes':len(packed),'sha256':hashlib.sha256(packed).hexdigest()}
 return {'path':str(dst),**sha(dst),'members':len(files),'reopened_all':True}

def retain_child_result():
 body=(json.dumps(res,sort_keys=True,separators=(',',':'))+'\n').encode()
 put(OUT/'child-result.json',body)
 assert sha(OUT/'child-result.json')=={'bytes':len(body),'sha256':hashlib.sha256(body).hexdigest()}
 return {'bytes':len(body),'sha256':hashlib.sha256(body).hexdigest()}
def retain_child_diagnostic(name):
 body=json.dumps(res,sort_keys=True).encode();assert len(body)<=128*1024
 put(OUT/name,body)
def finalize_child():
 child_disarm()
 # Probe failure is itself contained and cannot bypass other retention attempts.
 ok,present=final_attempt('case1 stderr probe',lambda:(W/'case1.stderr').exists())
 if ok and present:final_attempt('payload capture/recovery',lambda:capture_payload('case1'))
 ok,bad=final_attempt('source posts',posts)
 res['source_after']=ok and not bad;res['source_changed']=bad if ok else None
 if not res['source_after']:remember('source posts',RuntimeError('source equality unavailable/false'))
 ok,used=final_attempt('tmpfs usage',lambda:os.statvfs(RAM).f_frsize*(os.statvfs(RAM).f_blocks-os.statvfs(RAM).f_bfree))
 res['tmpfs_used_final']=used
 res['passed']=False;res['aggregate_pass_candidate']=False
 res['receipt_status']='PROVISIONAL_BEFORE_ARCHIVE_AND_AGGREGATE'
 final_attempt('RAM child report',lambda:save(W/'child-result.json',res))
 final_attempt('RAM source manifest',lambda:save(W/'source-manifest.json',{'schema':'ln-current46d.test-successor.source-manifest.v1','head':P['head'],'files':P['source_manifest']}))
 ok,arc=final_attempt('archive',collect_child_archive)
 if ok:res['archive']=arc;res['evidence_complete']=True
 if not ok or res['failure_latched']:
  final_attempt('durable diagnostic',lambda:retain_child_diagnostic('archive-failure.json'))
  for label in ('compile','discovery','case1','case2'):
   def window(label=label):
    p=W/(label+'.stderr')
    if p.exists():
     b=p.read_bytes()
     save(OUT/(label+'-failure-window.json'),{'bytes':len(b),'sha256':hashlib.sha256(b).hexdigest(),'head_b64':base64.b64encode(b[:8192]).decode(),'tail_b64':base64.b64encode(b[-2048:]).decode(),'truncated':len(b)>10240})
   final_attempt(label+'.durable window',window)
 res['ephemeral_native_ELF']='not retained; no future raw borrower'
 res['aggregate_pass_candidate']=bool(res['execution_passed'] and res['source_after'] and res['evidence_complete'] and not res['failure_latched'])
 res['receipt_status']='PROVISIONAL_REQUIRES_GUARDED_CHILD_EXIT0'
 res['passed']=False
 ok,_=final_attempt('durable child result',retain_child_result)
 return 0 if ok and res['aggregate_pass_candidate'] and not res['failure_latched'] else 1

signal.signal(signal.SIGALRM,clock_expired)
try:
 child_arm(P['deadline_monotonic'])
 sys.path.insert(0,str(R/'compiler/tools'));import native_qualification as nq;import build_resource_limits as limits
 W.mkdir()
 assert os.statvfs(RAM).f_blocks*os.statvfs(RAM).f_frsize==P['profile']['cache_cap']
 bad=posts();assert not bad,bad;res['source_before']=True
 report=W/'cache-artifacts.json';zig=P['toolpins'][0]['path']
 args=[zig,'build','prepare-tests','--search-prefix',str(R/'.tmp/toolchain/usr'),'--cache-dir',str(RAM/'local'),'-j1','-Dtest-optimize=debug','-Dprepare-test-group=encoder','-Dprepare-test-error-tracing=true','-Dprepare-test-strip=true',*['-Dprepare-test-filter='+x for x in P['selectors']]]
 command=nq.test_cache_report_command(args,report=report,recorder=R/'compiler/tools/native_qualification.py',context={'family':'prepare','scope':'LN-current46d-cdd5-changed-row2300-and-refusal-guards','cache_local':str(RAM/'local')})
 res['compiler_invocations']=1
 if phase('compile',command,1500):raise RuntimeError('focused Encoder compile failed')
 art=json.loads(report.read_text())['artifacts'];assert len(art)==1 and art[0]['group']=='encoder',art
 exe=pathlib.Path(art[0]['path']);assert exe.resolve().is_relative_to(RAM.resolve());res['artifact']={'path':str(exe),**sha(exe)}
 if phase('discovery',[str(exe),'--dict-list-tests'],30):raise RuntimeError('discovery failed')
 names=json.loads((W/'discovery.stdout').read_text())['tests'];mapping={s:[n for n in names if n.endswith('.test.'+s)] for s in P['selectors']}
 assert all(len(x)==1 for x in mapping.values()),names
 selected={x[0] for x in mapping.values()};other=[x for x in names if x not in selected]
 assert other==['root.test.encoder root imports bundle-time presentation modules'] and len(names)==len(selected)+1,other
 res['discovery']={'selected':mapping,'root_discovery_only':other};res['outcomes']=[]
 for i,s in enumerate(P['selectors']):
  rc=phase('case'+str(i+1),[str(exe),'--dict-run-test',mapping[s][0]],180)
  res['outcomes'].append({'selector':s,'exit':rc,'passed':rc==0})
  if s==P['selectors'][0]:res['payload']=capture_payload('case'+str(i+1))
 assert sha(exe)=={k:res['artifact'][k] for k in ('bytes','sha256')}
 res['execution_passed']=all(x['passed'] for x in res['outcomes']) and bool(res.get('payload',{}).get('present'))
except BaseException as e:
 child_disarm();remember('execution',e);res['traceback']=traceback.format_exc()[-16384:]
finally:
 child_status=1
 try:
  child_status=finalize_child()
 except BaseException as e:
  child_disarm();remember('unexpected child finalization',e)
  try:final_attempt('last durable diagnostic',lambda:retain_child_diagnostic('child-finalization-failure.json'))
  except BaseException:pass
 finally:
  # Parent's actual guard exit/report joins this provisional aggregate.
  # Avoid any terminal print or buffered interpreter shutdown.
  os._exit(child_status)
