from pathlib import Path
import os,sys,json,gzip,hashlib,base64,fcntl,signal,time,subprocess,stat,traceback,io,tarfile,shlex,threading
sys.dont_write_bytecode=True
R=Path('/workspace/wikidict');P=None;F=None;OUT=None
ENV={**os.environ,'GIT_NO_LAZY_FETCH':'1','GIT_OPTIONAL_LOCKS':'0'}
def dump(v):return json.dumps(v,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
def sig(b):return [len(b),hashlib.sha256(b).hexdigest()]
def pin(p):
 lifecycle_check();p=Path(p).resolve(strict=True)
 fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK);first=None;result=None
 try:
  a=os.fstat(fd);assert stat.S_ISREG(a.st_mode)
  remaining=a.st_size;h=hashlib.sha256()
  while remaining:
   lifecycle_check();chunk=os.read(fd,min(65536,remaining))
   assert chunk;h.update(chunk);remaining-=len(chunk)
  assert not os.read(fd,1);b=os.fstat(fd)
  assert (a.st_dev,a.st_ino,a.st_size,a.st_mtime_ns,a.st_ctime_ns)==(b.st_dev,b.st_ino,b.st_size,b.st_mtime_ns,b.st_ctime_ns)
  result={'path':str(p),'bytes':a.st_size,'sha256':h.hexdigest()}
 except BaseException as e:first=e
 finally:
  try:os.close(fd)
  except BaseException as e:
   if first is None:first=e
   else:first.operand_close_error=type(e).__name__
 if first is not None:raise first
 return result
def verify(r):
 x=pin(r['path']);assert all(x[k]==r[k] for k in ('bytes','sha256')),r['path'];return Path(r['path'])
def born(pid):return int(Path('/proc',str(pid),'stat').read_text().rsplit(')',1)[1].split()[19])
def allocated(root):
 root=Path(root);assert not root.is_symlink()
 total=0
 for p in [root,*root.rglob('*')]:
  lifecycle_check();st=p.lstat();assert not stat.S_ISLNK(st.st_mode);total+=st.st_blocks*512
 return total
def prior():return sum(allocated(R/'.tmp'/n) for n in P['prior_roots'])
H=None
def ident(p):
 s=Path(p).lstat()
 assert not stat.S_ISLNK(s.st_mode)
 return {'dev':s.st_dev,'ino':s.st_ino,'mode':stat.S_IMODE(s.st_mode),'uid':s.st_uid,'gid':s.st_gid,'allocated':s.st_blocks*512}
def mount_path(s):
 import re
 assert not re.search(r'\\(?!040|011|012|134)',s)
 return re.sub(r'\\(040|011|012|134)',lambda m:chr(int(m[1],8)),s)
def mount_rows(text,root):
 rows=[]
 for line in text.splitlines():
  left,right=line.split(' - ',1);a=left.split();b=right.split();point=mount_path(a[4])
  if point==root or point.startswith(root+'/'):
   rows.append({'point':point,'dev':a[2],'root':mount_path(a[3]),'options':a[5].split(','),'fs':b[0]})
 return rows
def boundary(root,host,root_now,ram_now,mounts,ram_bytes,limit):
 assert all(root_now[k]==host['root'][k] for k in ('dev','ino','mode','uid','gid'))
 ram=root+'/ram';tree=ram+'/tree'
 mounted=ram_now['dev']!=host['ram']['dev'];by={}
 for m in mounts:
  assert m['point'] not in by,('duplicate mount',m['point'])
  by[m['point']]=m
  assert m['point'] in ([root,ram,tree] if mounted else [root]),('unexpected mount',m['point'])
  expected=root_now['dev'] if m['point']==root else ram_now['dev']
  assert m['dev']==str(os.major(expected))+':'+str(os.minor(expected))
 if mounted:
  m=by.get(ram);assert m and m['fs']=='tmpfs' and m['root']=='/' and 'rw' in m['options']
  assert ram_bytes==limit
  assert (ram_now['uid'],ram_now['gid'])==(host['ram']['uid'],host['ram']['gid'])
  if tree in by:
   t=by[tree];assert t['fs']=='tmpfs' and t['root']=='/tree' and 'ro' in t['options']
 else:
  assert all(ram_now[k]==host['ram'][k] for k in ('dev','ino','mode','uid','gid','allocated'))
 return mounted
def count_durable(root,host,root_now,ram_now,mounts,ram_bytes,limit,nodes):
 mounted=boundary(root,host,root_now,ram_now,mounts,ram_bytes,limit)
 total=0;seen=set();ram=root+'/ram'
 for n in nodes:
  name=n['path'];assert name not in seen;seen.add(name)
  assert name==root or name.startswith(root+'/')
  assert n['kind'] in ('file','dir'),('non-regular owned path',name,n['kind'])
  in_ram=name==ram or name.startswith(ram+'/')
  assert n['dev']==(ram_now['dev'] if in_ram and mounted else root_now['dev']),('unexpected filesystem',name)
  if mounted and in_ram:continue
  if not mounted and name.startswith(ram+'/'):raise AssertionError('host RAM mountpoint not empty')
  total+=n['allocated']
 assert root in seen and ram in seen
 assert all(n['kind']=='dir' for n in nodes if n['path'] in (root,ram))
 if mounted:total+=host['ram']['allocated']
 return total
def durable_allocated():
 global H
 if H is None:H=json.loads((OUT/'admission.json').read_bytes())['owned']
 root=str(OUT);root_now=ident(OUT);ram_now=ident(OUT/'ram')
 mounts=mount_rows(Path('/proc/self/mountinfo').read_text(),root)
 v=os.statvfs(OUT/'ram');ram_bytes=v.f_blocks*v.f_frsize
 boundary(root,H,root_now,ram_now,mounts,ram_bytes,F['tmpfs'])
 nodes=[]
 def walk(p):
  lifecycle_check();s=p.lstat();kind='dir' if stat.S_ISDIR(s.st_mode) else ('file' if stat.S_ISREG(s.st_mode) else 'other')
  assert kind!='other',('symlink/special owned path',str(p))
  nodes.append({'path':str(p),'dev':s.st_dev,'kind':kind,'allocated':s.st_blocks*512})
  if kind=='dir':
   for q in sorted(p.iterdir()):walk(q)
 walk(OUT)
 return count_durable(root,H,root_now,ram_now,mounts,ram_bytes,F['tmpfs'],nodes)
def bounded_error(e,phase):
 try:message=str(e)
 except BaseException:message='<exception message unavailable>'
 b=message.encode('utf-8',errors='replace')
 value={'type':type(e).__name__,'phase':phase,'message_bytes':len(b),'message_sha256':hashlib.sha256(b).hexdigest(),'message_prefix_base64':base64.b64encode(b[:384]).decode(),'message_truncated':len(b)>384}
 for name in ('primary_cleanup_errors','output_close_error','owned_capture_status','operand_close_error'):
  if hasattr(e,name):value[name]=getattr(e,name)
 return value
def primary_record(old,state,result,stages,error=None):
 value=dict(old);value.update(state=state,passed=bool(result.get('passed',old.get('passed',False))),
  compile_passed=bool(result.get('compile_passed',old.get('compile_passed',False))),source_posts=bool(result.get('source_posts',old.get('source_posts',False))),
  runtime_posts=bool(result.get('runtime_posts',old.get('runtime_posts',False))))
 if stages:value['stages']=[{'name':s['name'],'exit':s['exit'],'log':s['log']} for s in stages]
 else:value.setdefault('stages',[])
 pending=result.get('pending_controller_error')
 if pending is not None:
  assert isinstance(pending,dict)
  if value.get('error') is None:value['error']=pending
  elif pending!=value['error'] and pending not in value.get('finalization_errors',[]):
   previous=value.get('finalization_errors',[])
   if len(previous)<2:value['finalization_errors']=[*previous,pending]
   else:
    fingerprint=list(sig(dump(pending)))
    if value.get('pending_controller_error_overflow')!=fingerprint:
     value['pending_controller_error_overflow']=fingerprint
     value['additional_finalization_errors']=value.get('additional_finalization_errors',0)+1
 if 'observed_guarded_exit' in result:
  observed=result['observed_guarded_exit'];assert type(observed) is int
  value['observed_guarded_exit']=observed
  if observed!=0:
   value['passed']=False
   if value.get('error') is None:value['error']={'type':'ObservedGuardedExit','exit':observed,'compiler_reason':None}
 phase=stages[-1]['name'] if stages else old.get('phase','setup')
 value['phase']=result.get('phase',phase)
 if error is not None:
  record=bounded_error(error,value['phase'])
  if value.get('error') is None:value['error']=record
  elif record!=value['error'] and record not in value.get('finalization_errors',[]) and list(sig(dump(record)))!=value.get('pending_controller_error_overflow'):
   previous=value.get('finalization_errors',[])
   if len(previous)<2:value['finalization_errors']=[*previous,record]
   else:value['additional_finalization_errors']=value.get('additional_finalization_errors',0)+1
 for k in ('evidence','evidence_readback','retention_refusal','filesystem','native_activity','closing_write_checks_required'):
  if k in result:
   value[k]=result[k] if k!='filesystem' else {x:result[k][x] for x in ('peak_used','limit') if x in result[k]}
 if value.get('error') is not None:value['passed']=False
 b=dump(value)
 assert len(b)<=4096,('bounded primary metadata',len(b))
 return b
def guarded_primary_data(result,phase):
 data={'phase':phase}
 if 'exit' in result:data['observed_guarded_exit']=result['exit']
 pending=result.get('runner_error') or result.get('error')
 if pending is not None:data['pending_controller_error']=pending
 return data
POST_RELEASE=False
def closing_space(growth=0):
 lifecycle_check();space=os.statvfs(R)
 assert space.f_bavail*space.f_frsize>=F['disk_floor']+F['peer']+growth,('post-release disk floor',growth)
def actual_retention():
 owned=durable_allocated();old=prior()
 assert owned<=F['root_cap'] and old+owned<=F['inclusive_cap'],('actual retention',owned,old)
 return owned
def primary_event(state,result,stages,error=None):
 global H
 if H is None:H=json.loads((OUT/'admission.json').read_bytes())['owned']
 fd=os.open(OUT/'primary.json',os.O_RDWR|os.O_NOFOLLOW);locked=False;first=None;cleanup=[]
 try:
  stop=min(time.monotonic()+2.0,float(os.environ.get('OHM_BRIDGE14_CLOSING_DEADLINE','inf')),operation_deadline())
  while True:
   if time.monotonic()>=stop:raise TimeoutError('bounded primary writer lock')
   try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB);locked=True;break
   except BlockingIOError:
    remaining=stop-time.monotonic()
    if remaining<=0:raise TimeoutError('bounded primary writer lock')
    time.sleep(min(.01,remaining))
  info=os.fstat(fd)
  assert stat.S_ISREG(info.st_mode) and info.st_nlink==1 and info.st_size==4096
  assert (info.st_dev,info.st_ino)==(H['primary']['dev'],H['primary']['ino'])
  old=json.loads(os.pread(fd,4096,0))
  closing=POST_RELEASE or old.get('closing_write_checks_required',False) or result.get('closing_write_checks_required',False)
  if closing:closing_space(4096)
  data=primary_record(old,state,result,stages,error).ljust(4096,b' ')
  assert os.pwrite(fd,data,0)==4096;os.fsync(fd)
  assert os.pread(fd,4096,0)==data
  actual_retention()
  if closing:closing_space()
 except BaseException as e:first=e
 finally:
  try:
   if locked:
    try:fcntl.flock(fd,fcntl.LOCK_UN)
    except BaseException as e:cleanup.append(e)
  finally:
   try:os.close(fd)
   except BaseException as e:cleanup.append(e)
 if first is None and cleanup:first=cleanup.pop(0)
 if first is not None:
  first.primary_cleanup_errors=[bounded_error(e,'primary-fd-cleanup') for e in cleanup[:2]]
  raise first
def write(n,b):
 path=OUT/n;caps=F['file_caps']
 assert path.parent==OUT and n in caps and not path.exists() and not path.is_symlink()
 assert len(b)<=caps[n],('file cap',n,len(b),caps[n])
 growth=((len(b)+4095)//4096)*4096
 reserve=sum(v for k,v in caps.items() if k!=n and k!='evidence.tar.xz' and not (OUT/k).exists())
 assert durable_allocated()+growth+reserve<=F['root_cap'],('durable root retention',n,len(b))
 if POST_RELEASE:closing_space(growth)
 first=None;file=None
 try:
  file=path.open('xb');file.write(b);file.flush();os.fsync(file.fileno())
 except BaseException as e:first=e
 finally:
  if file is not None:
   try:file.close()
   except BaseException as e:
    if first is None:first=e
    else:first.output_close_error=bounded_error(e,'output-close')
 if first is not None:raise first
 assert sig(path.read_bytes())==sig(b)
 actual_retention()
 if POST_RELEASE:closing_space()
def save(n,v):write(n,dump(v))
def read_ref(ref):
 return READ_EXACT({'path':ref['path'],'pin':[ref['bytes'],ref['sha256']]})
def runtime():
 ref=P['runtime_inventory'];raw=read_ref(ref)
 assert sig(raw)==[ref['bytes'],ref['sha256']]
 rows=json.loads(gzip.decompress(raw));result={}
 for row in rows:
  if row['path'].startswith(tuple(P['runtime_prefixes'])):
   r=pin(verify(row));result[r['path']]=r
 for row in P['runtime_pins']:
  r=pin(verify(row));result[r['path']]=r
 assert len(result)==ref['count'] and sig(dump(result))==ref['map_pin']
 return result
def inputs():
 known=runtime()
 for r in [P['qt_capsule'],*P['helpers'],*P['tools'],*P['runtime']]:
  v=pin(verify(r));known[v['path']]=v
 return known
CAPTURE_STATUS=None
def operation_deadline():
 return float(os.environ['OHM_BRIDGE_LIFECYCLE_DEADLINE'])
def lifecycle_check():
 if time.monotonic()>=operation_deadline():raise TimeoutError('controller operation deadline')
 if IS_CONTROLLER and CLOSING_STOP is None and INTERRUPTED is not None:raise InterruptedError('controller interrupted '+str(INTERRUPTED))
def bounded_wait(proc,stop):
 while True:
  lifecycle_check()
  left=stop-time.monotonic()
  if left<=0:return proc.wait(timeout=0)
  try:return proc.wait(timeout=min(.2,left))
  except subprocess.TimeoutExpired:continue
def owned_capture(argv,payload,limit):
 global CAPTURE_STATUS
 import selectors
 proc=None;selector=None;first=None;errors=[];output=bytearray();sent=0;reaped=False;rc=None
 stop=operation_deadline();close_limit=min(float(os.environ['OHM_BRIDGE_HARD_END']),stop+30.)
 try:
  if time.monotonic()>=stop:raise TimeoutError('source reader deadline')
  proc=subprocess.Popen(argv,cwd=R,env={**ENV,**{'OHM_BRIDGE_LIFECYCLE_DEADLINE':repr(stop)}},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
  selector=selectors.DefaultSelector()
  os.set_blocking(proc.stdin.fileno(),False);os.set_blocking(proc.stdout.fileno(),False)
  selector.register(proc.stdout,selectors.EVENT_READ,'out')
  if payload:selector.register(proc.stdin,selectors.EVENT_WRITE,'in')
  else:proc.stdin.close()
  eof=False
  while not eof:
   lifecycle_check()
   left=stop-time.monotonic()
   if left<=0:raise TimeoutError('source reader output deadline')
   for key,mask in selector.select(min(.1,left)):
    if key.data=='in':
     n=os.write(key.fd,payload[sent:sent+65536]);sent+=n
     if n<=0:raise OSError('source reader stdin stalled')
     if sent==len(payload):selector.unregister(proc.stdin);proc.stdin.close()
    else:
     b=os.read(key.fd,min(65536,limit+1-len(output)))
     if not b:eof=True;break
     output.extend(b)
     if len(output)>limit:raise RuntimeError('source reader output bound')
  rc=bounded_wait(proc,stop);reaped=True
  if rc!=0:raise RuntimeError('Source reader observed exit '+str(rc))
 except BaseException as e:first=e
 finally:
  close_stop=min(close_limit,time.monotonic()+3.)
  if first is not None:
   try:close_stop=min(close_stop,lifecycle_closing())
   except BaseException as e:errors.append(e)
  else:close_stop=min(close_stop,stop)
  if proc is not None and not reaped:
   for method,reserve in ((proc.terminate,1.),(proc.kill,0.)):
    try:method()
    except ProcessLookupError:pass
    except BaseException as e:errors.append(e)
    try:
     rc=proc.wait(timeout=max(0.,close_stop-reserve-time.monotonic()));reaped=True;break
    except BaseException as e:errors.append(e)
  for item in (selector,None if proc is None else proc.stdin,None if proc is None else proc.stdout):
   if item is not None:
    try:item.close()
    except BaseException as e:errors.append(e)
  CAPTURE_STATUS={'returned_handle':proc is not None,'reaped':reaped,'exit':rc,'bytes':len(output),'cleanup_errors':[bounded_error(e,'source-reader-close') for e in errors[:2]],'additional_cleanup_errors':max(0,len(errors)-2)}
  if first is None and errors:first=errors[0]
  if first is None and proc is not None and not reaped:first=RuntimeError('Source reader reap unconfirmed')
 if first is not None:
  first.owned_capture_status=CAPTURE_STATUS
  raise first
 return bytes(output)
def git(*args):return owned_capture(['git','--no-replace-objects',*args],b'',4*1024*1024)
def source_files():
 qraw=read_ref(P['qt_capsule'])
 ns={};exec(json.loads(gzip.decompress(qraw))['patch_helper'],ns);apply=ns['apply']
 files={}
 # Immutable object reads only: no checkout fingerprint or source write.
 request=b''.join(r['oid'].encode()+b'\n' for r in P['git_sources'].values())
 bound=sum(r['bytes']+len(r['oid'])+32 for r in P['git_sources'].values())
 response=io.BytesIO(owned_capture(['git','--no-replace-objects','cat-file','--batch'],request,bound))
 for name,r in P['git_sources'].items():
  assert response.readline().split()==[r['oid'].encode(),b'blob',str(r['bytes']).encode()]
  b=response.read(r['bytes']);assert response.read(1)==b'\n' and sig(b)==[r['bytes'],r['sha256']]
  files[name]=b
 assert not response.read(1)
 patch=P['bridge']['patch'].encode();assert sig(patch)==P['bridge']['patch_pin']
 lines=patch.splitlines(True);starts=[i for i,l in enumerate(lines) if l.startswith(b'diff --git ')]
 for j,i in enumerate(starts):
  block=lines[i+1:starts[j+1] if j+1<len(starts) else len(lines)]
  while block and not block[0].startswith((b'--- a/',b'--- /dev/null')):block=block[1:]
  assert block and block[1].startswith(b'+++ b/')
  name=block[1][6:].strip().decode();delta=b''.join(block);old=files.get(name,b'')
  post=apply(old,delta);assert apply(post,delta,True)==old
  leaf=next(l for l in P['bridge']['leaves'] if l['path']==name)
  assert (sig(old) if name in files else None)==leaf['pre'] and sig(post)==leaf['post']
  files[name]=post
 packed=base64.b64decode(P['driver_transport']['gzip_base64'],validate=True)
 assert sig(packed)==P['driver_transport']['gzip_pin']
 driver=gzip.decompress(packed);assert sig(driver)==P['driver_pin']
 # Validate the actual source region compiled in the After namespace.
 main=files['desktop/src/MainWindow.cpp']
 a=main.index(b'QJsonArray sectionHeadingSpans(');z=main.index(b'QStringList poemClassTokens(',a)
 extracted=main[a:z];assert sig(extracted)==P['extractions']['after']
 assert driver.count(b'namespace After {\n'+extracted+b'\n}')==1
 files['desktop/tests/HeadingBridge13Test.cpp']=driver
 paint=P['paint'];old=files[paint['path']];assert sig(old)==paint['base_pin']
 at=paint['observer_byte_offset'];observer=paint['observer'].encode()
 post=paint['prefix'].encode()+old[:at]+observer+old[at:]
 assert sig(post)==paint['post_pin']
 assert post.removeprefix(paint['prefix'].encode()).replace(observer,b'',1)==old
 files[paint['path']]=post
 inv={n:{'bytes':len(b),'sha256':sig(b)[1]} for n,b in sorted(files.items())}
 assert inv==P['source_posts'] and sig(dump(inv))==P['source_inventory']
 assert len(files)==P['source_files'] and sum(len(b) for b in files.values())==P['source_bytes']
 return files
def sample():
 cg=Path('/sys/fs/cgroup');cur=int((cg/'memory.current').read_text());lim=(cg/'memory.max').read_text().strip()
 host=int(next(l.split()[1] for l in Path('/proc/meminfo').read_text().splitlines() if l.startswith('MemAvailable:')))*1024
 memory=host if lim=='max' else min(host,int(lim)-cur)
 pm=(cg/'pids.max').read_text().strip();pc=int((cg/'pids.current').read_text());fs=os.statvfs(R)
 try:psi=Path('/proc/pressure/memory').read_text()
 except FileNotFoundError:psi=None
 return {'unix':time.time(),'memory':memory,'disk':fs.f_bavail*fs.f_frsize,'task_headroom':None if pm=='max' else int(pm)-pc,'psi_advisory':psi}
def closure_verdict(reaped,guard,guardian,root_pid,root_birth,guardian_absent):
 if not reaped:return {'confirmed':False,'basis':'guard_not_reaped'}
 if guard.get('cleanup_complete') is True:
  if type(guard.get('child_exit_status')) is int and type(guard.get('guardian_exit_status')) is int and guard.get('guardian_exit_status')==0:
   return {'confirmed':True,'basis':'maintained_watchdog_owned_reap'}
 if guard.get('runtime_started') is False and guard.get('cleanup_scope')=='no_child_or_guardian_launched':
  if guard.get('child_pid') is None and guard.get('guardian_pid') is None:
   return {'confirmed':True,'basis':'maintained_no_child_or_guardian'}
 joined=(type(root_birth) is int and guardian.get('supervisor_pid')==root_pid and
  guardian.get('supervisor_start')==root_birth and type(guard.get('guardian_pid')) is int and
  guardian.get('guardian_pid')==guard.get('guardian_pid') and
  type(guard.get('guardian_start_time_ticks')) is int)
 if joined and guardian_absent:
  if (guardian.get('status')=='no_child_started' and guard.get('runtime_started') is False and
   guardian.get('reason') is None and guardian.get('remaining',{})=={} and
   guardian.get('root_pid') is None and guardian.get('root_start') is None):
   return {'confirmed':False,'live_absence_confirmed':True,'basis':'guardian_only_no_child_report_not_independent_reap'}
  terminal_reason=((guardian.get('status')=='disarmed' and guardian.get('reason')=='normal_done') or
   (guardian.get('status')=='owned_session_gone' and guardian.get('reason') in
    ('normal_done','supervisor_lost','independent_wall_limit','supervisor_liveness_pipe_closed','invalid_liveness_message')))
  if (terminal_reason and guardian.get('remaining',{})=={} and
   type(guardian.get('tracked_processes')) is int and guardian['tracked_processes']>=1 and
   type(guard.get('child_pid')) is int and type(guard.get('child_start_time_ticks')) is int and
   guardian.get('root_pid')==guard['child_pid'] and guardian.get('root_start')==guard['child_start_time_ticks']):
   return {'confirmed':False,'live_absence_confirmed':True,'basis':'guardian_live_absence_not_every_descendant_reap'}
 return {'confirmed':False,'basis':'missing_or_unjoined_owned_closure'}
def read_owned_closure(result,deadline):
 refs={};records={};errors={}
 def read(name):
  p=OUT/name
  try:
   fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW)
   with os.fdopen(fd,'rb') as f:
    first=os.fstat(f.fileno());assert stat.S_ISREG(first.st_mode)
    assert first.st_size<=F['file_caps'][name]
    b=f.read(F['file_caps'][name]+1);last=os.fstat(f.fileno())
   assert (first.st_dev,first.st_ino,first.st_size,first.st_mtime_ns,first.st_ctime_ns)==(last.st_dev,last.st_ino,last.st_size,last.st_mtime_ns,last.st_ctime_ns)
   assert len(b)==first.st_size
   r={'path':str(p),'bytes':len(b),'sha256':sig(b)[1]}
   value=json.loads(b);assert isinstance(value,dict)
   refs[name]=r;records[name]=value;return value
  except (OSError,ValueError,AssertionError) as e:
   errors[name]=bounded_error(e,'owned-closure-read');return {}
 while True:
  guard=read('guard.json');guardian=read('guard-guardian.json')
  child=result.get('child') or {};absent=False
  if (guardian.get('supervisor_pid')==child.get('pid') and
   type(child.get('birth')) is int and guardian.get('supervisor_start')==child['birth'] and
   type(guard.get('guardian_pid')) is int and guardian.get('guardian_pid')==guard['guardian_pid'] and
   type(guard.get('guardian_start_time_ticks')) is int):
   pid=guard['guardian_pid'];birth=guard['guardian_start_time_ticks']
   try:absent=born(pid)!=birth
   except (FileNotFoundError,ProcessLookupError):absent=True
   except (OSError,ValueError) as e:errors['guardian_identity']=bounded_error(e,'owned-guardian-identity')
  answer=closure_verdict(result.get('true_reap',False),guard,guardian,child.get('pid'),child.get('birth'),absent)
  if answer['confirmed'] or time.monotonic()>=deadline:
   return {**answer,'guard_receipt':refs.get('guard.json'),'guardian_receipt':refs.get('guard-guardian.json'),
    'errors':{k:sig(dump(v)) for k,v in errors.items()}}
  # Only named this-run receipts and its joined guardian identity are revisited.
  time.sleep(min(.1,max(0.0,deadline-time.monotonic())))

def run_owned_guard(result):
 # One Popen object owns this child; no foreign PID or process-group signalling.
 import selectors
 assert signal.getsignal(signal.SIGCHLD)==signal.SIG_DFL
 assert threading.active_count()==1
 proc=None;selector=None;kept=bytearray();outer_hash=hashlib.sha256();outer_bytes=0
 started=time.monotonic();work_deadline=operation_deadline();closing_deadline=min(float(os.environ['OHM_BRIDGE_HARD_END']),work_deadline+30.)
 os.environ['OHM_BRIDGE14_CLOSING_DEADLINE']=repr(closing_deadline)
 result['child']=None;result['true_reap']=False;result['stop_actions']=[];first_exception=None
 def note_error(e,phase):
  nonlocal first_exception
  if first_exception is None:first_exception=(e,phase)
  record=bounded_error(e,phase)
  result.setdefault('runner_error',record)
  return record
 def record_exit(rc):
  assert type(rc) is int
  result['exit']=rc;result['true_reap']=True
  try:primary_event('guarded_reaped',guarded_primary_data(result,'guarded-return'),[])
  except BaseException as e:result.setdefault('primary_write_error',note_error(e,'guarded_reaped'))
 def record_error(e,phase):
  note_error(e,phase)
  data=guarded_primary_data(result,phase)
  try:primary_event('controller_failure',data,[],None if e is first_exception[0] else e)
  except BaseException as p:result.setdefault('primary_write_error',bounded_error(p,'controller_primary'))
 try:
  proc=subprocess.Popen(launched_python('--guarded'),
   stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
  # Register the returned direct-child object/PID before the fallible birth read.
  result['child']={'pid':proc.pid,'birth':None}
  result['child']['birth']=born(proc.pid)
  os.set_blocking(proc.stdout.fileno(),False)
  selector=selectors.DefaultSelector();selector.register(proc.stdout,selectors.EVENT_READ)
  eof=False
  while not eof:
   lifecycle_check()
   remaining=work_deadline-time.monotonic()
   if remaining<=0:raise TimeoutError('guarded output/reap deadline')
   for key,mask in selector.select(min(.2,remaining)):
    chunk=os.read(key.fd,4096)
    if not chunk:eof=True;break
    outer_hash.update(chunk);outer_bytes+=len(chunk)
    kept.extend(chunk[:max(0,4096-len(kept))])
  record_exit(bounded_wait(proc,work_deadline))
 except BaseException as e:
  record_error(e,'owned-guard-controller')
 finally:
  close_deadline=min(closing_deadline,time.monotonic()+30.)
  try:close_deadline=min(close_deadline,lifecycle_closing())
  except BaseException as e:
   try:record_error(e,'owned-guard-closing-entry')
   except BaseException as diagnostic:
    result.setdefault('primary_write_error',{'type':type(diagnostic).__name__,'phase':'owned-guard-closing-entry-diagnostic'})
  # Every post-spawn path uses this same owned handle, even if poll/signal fails.
  if proc is not None and not result['true_reap']:
   try:
    observed=proc.poll()
    if observed is not None:record_exit(observed)
   except BaseException as e:record_error(e,'owned-guard-poll')
   for name,method,reserve in (('TERM',proc.terminate,2.0),('KILL',proc.kill,0.0)):
    if result['true_reap']:break
    try:method();result['stop_actions'].append(name+'_owned_guard')
    except ProcessLookupError:pass
    except BaseException as e:record_error(e,'owned-guard-'+name.lower())
    # A failed poll/signal must not bypass wait on the successfully returned child.
    try:record_exit(proc.wait(timeout=max(0.0,close_deadline-reserve-time.monotonic())))
    except subprocess.TimeoutExpired as e:
     if name=='KILL':
      result['reap_error']=bounded_error(e,'owned-guard-reap')
      record_error(e,'owned-guard-reap')
    except BaseException as e:
     result['reap_error']=bounded_error(e,'owned-guard-reap')
     record_error(e,'owned-guard-reap')
  try:
   if proc is not None:
    result['descendant_closure']=read_owned_closure(result,close_deadline)
    if not result['descendant_closure']['confirmed']:
     record_error(RuntimeError('Owned descendant closure unconfirmed; no absence or cleanup PASS asserted'),'owned-closure-unconfirmed')
   else:result['descendant_closure']={'confirmed':False,'basis':'Popen_constructor_failed_no_returned_handle'}
  except BaseException as e:
   result['descendant_closure']={'confirmed':False,'basis':'owned_closure_check_failed'}
   record_error(e,'owned-closure-check')
  finally:
   for item in (selector,None if proc is None else proc.stdout):
    if item is not None:
     try:item.close()
     except BaseException as e:record_error(e,'owned-handle-close')
  if first_exception is not None and result.get('primary_write_error'):
   record_error(*first_exception)
 result['outer_log']={'bytes':outer_bytes,'sha256':outer_hash.hexdigest(),
  'complete':outer_bytes<=4096 and 'runner_error' not in result}
 result['owned_guard_closure']={
  'pid':None if result['child'] is None else result['child']['pid'],
  'birth':None if result['child'] is None else result['child']['birth'],
  'reaped':result['true_reap'],'exit':result.get('exit'),
  'descendants_confirmed':result['descendant_closure']['confirmed'],
  'closing_allowance_seconds':30.0}
 return bytes(kept)

def release_owned_locks(fds,locks):
 rows=[];failures=[];mask=None
 try:
  mask=signal.pthread_sigmask(signal.SIG_BLOCK,{signal.SIGALRM,signal.SIGINT,signal.SIGTERM})
 except BaseException as e:failures.append((None,'mask_error',e))
 try:
  for index in range(len(fds)-1,-1,-1):
   fd=fds[index];acquired=locks[index].get('acquired',True)
   row={'index':index,'acquired':acquired,'unlock':not acquired,'close':False};rows.append(row)
   try:
    if acquired:
     try:fcntl.flock(fd,fcntl.LOCK_UN);row['unlock']=True
     except BaseException as e:failures.append((row,'unlock_error',e))
   finally:
    try:os.close(fd);row['close']=True
    except BaseException as e:failures.append((row,'close_error',e))
 finally:
  if mask is not None:
   try:signal.pthread_sigmask(signal.SIG_SETMASK,mask)
   except BaseException as e:failures.append((None,'signal_restore_error',e))
 general=[]
 for row,key,error in failures:
  diagnostic=bounded_error(error,key)
  if row is None:general.append(diagnostic)
  else:row[key]=diagnostic
 return {'order':'reverse','attempted':len(rows),'expected':len(fds),
  'complete':len(rows)==len(fds) and not general and all(r['unlock'] and r['close'] for r in rows),'rows':rows,'errors':general}
def bounded_terminal_notice(value,deadline):
 import select
 b=dump(value)+b'\n';assert len(b)<=1024
 fd=sys.stdout.fileno();blocking=os.get_blocking(fd);sent=0;first=None
 try:
  os.set_blocking(fd,False)
  while sent<len(b):
   remaining=deadline-time.monotonic()
   if remaining<=0:raise TimeoutError('terminal stdout deadline')
   try:
    n=os.write(fd,b[sent:])
    if n<=0:raise OSError('terminal stdout made no progress')
    sent+=n
   except BlockingIOError:select.select([], [fd], [], min(.05,remaining))
 except BaseException as e:first=e
 finally:
  try:os.set_blocking(fd,blocking)
  except BaseException as e:
   if first is None:first=e
   else:first.terminal_restore_error=bounded_error(e,'terminal-stdout-restore')
 if first is not None:raise first
 if time.monotonic()>=deadline:raise TimeoutError('terminal stdout completion deadline')
 return {'complete':True,'bytes':len(b),'sha256':sig(b)[1]}
def validate_profile():
 expected={'address_space':8589934592,'artifact_cap':0,'cpu':1,'disk_floor':536870912,
  'evidence_limit':24576,'inclusive_cap':4980736,'metadata_and_closing':61440,'peer':19005440,'prep_ram':67108864,
  'prior_allocated':4890624,'pss':2952790016,'queue':3600,'required_disk':556032000,
  'required_memory':3690987520,'reserve':536870912,'root_cap':86016,'tasks':64,
  'tmpfs':134217728,'wall':1200,'unused_disk_headroom':69632}
 for k,v in expected.items():assert F[k]==v,('distinct unstarted profile',k,F[k],v)
 caps={'control.json.gz':12288,'run.py':4096,'admission.json':4096,'primary.json':4096,
  'guard.json':4096,'guard-guardian.json':4096,'guard-guardian.log':4096,
  'guard.json.part':4096,'guard-guardian.json.part':4096,'original.log':4096,
  'FULL.json':4096,'evidence.tar.xz':24576}
 assert F['file_caps']==caps and sum(caps.values())+8192==F['root_cap']
 assert F['prior_allocated']+F['root_cap']<=F['inclusive_cap']
IS_CONTROLLER=False
CLOSING_STOP=None
INTERRUPTED=None
def lifecycle_set(stop):
 os.environ['OHM_BRIDGE_LIFECYCLE_DEADLINE']=repr(stop)
 if IS_CONTROLLER:signal.setitimer(signal.ITIMER_REAL,0 if CLOSING_STOP is not None else max(.000001,stop-time.monotonic()))
def lifecycle_closing():
 global CLOSING_STOP
 if CLOSING_STOP is None:CLOSING_STOP=min(float(os.environ['OHM_BRIDGE_HARD_END']),time.monotonic()+30.)
 os.environ['OHM_BRIDGE14_CLOSING_DEADLINE']=repr(CLOSING_STOP)
 lifecycle_set(CLOSING_STOP)
 return CLOSING_STOP
def finalize_controller(result,admitted,fds,locks):
 global POST_RELEASE
 candidate=bool(result.get('passed'));result['passed']=False
 result['qualification_candidate']=candidate
 def failure(e,phase):
  result['passed']=False;result['closing_failed']=True
  result.setdefault('error',bounded_error(e,phase))
  if H and H.get('primary'):
   try:primary_event('closure_refusal',guarded_primary_data(result,phase),[],e)
   except BaseException as q:result.setdefault('primary_write_error',bounded_error(q,'closure_primary'))
 try:
  result['queue_observation'].setdefault('finished',time.monotonic())
  if 'started' in result['queue_observation']:result['queue_observation']['elapsed_seconds']=result['queue_observation']['finished']-result['queue_observation']['started']
  result['source_reader']=CAPTURE_STATUS
  stop=lifecycle_closing()
  if admitted:
   result['prior_allocated']=prior();result['allocated_before_closing']=durable_allocated()
   result['normal_owned_closure']=bool(result.get('true_reap') and result.get('descendant_closure',{}).get('confirmed'))
   assert result['allocated_before_closing']+4096<=F['root_cap']
   assert result['prior_allocated']+result['allocated_before_closing']+4096<=F['inclusive_cap']
   primary_event('controller_closing',{**guarded_primary_data(result,'closing'),'closing_write_checks_required':True},[])
 except BaseException as e:failure(e,'closing-accounting')
 finally:
  result['lock_return']=release_owned_locks(fds,locks)
  POST_RELEASE=True
 if not result['lock_return']['complete']:
  failure(RuntimeError('Owned lock release incomplete; see lock_return rows'),'lock-return')
 try:
  stop=min(time.monotonic()+2.,lifecycle_closing())
  rows=[{k:r[k] for k in ('index','acquired','unlock','close')} for r in result['lock_return']['rows']]
  result['terminal_stdout']=bounded_terminal_notice({'state':result.get('unstarted_state','LOCK_RETURN_OBSERVED'),
   'lock_return':rows,'lock_return_complete':result['lock_return']['complete'],
   'qualification_final':False,'error_pin':None if result.get('error') is None else sig(dump(result['error']))},stop)
 except BaseException as e:
  result['terminal_stdout']={'complete':False,'error':bounded_error(e,'terminal-stdout')}
  if hasattr(e,'terminal_restore_error'):result['terminal_stdout']['restore_error']=e.terminal_restore_error
  failure(e,'terminal-stdout')
 if admitted:
  result['passed']=bool(candidate and result.get('error') is None and
   'primary_write_error' not in result and result.get('normal_owned_closure',False) and
   result['lock_return']['complete'] and result['terminal_stdout']['complete'])
  result['receipt_authority']='Requires this original controller terminal exit0 and verified FULL readback'
  try:
   b=dump(result);assert len(b)<=4096
   write('FULL.json',b)
  except BaseException as e:failure(e,'full-finalization')
 if result.get('closing_failed'):return 1
 if result.get('unstarted_state'):return 75
 return 0 if result['passed'] else 1
class UnstartedRefusal(Exception):pass
def controller(code,compressed):
 global H,IS_CONTROLLER,POST_RELEASE,CLOSING_STOP,INTERRUPTED
 IS_CONTROLLER=True;POST_RELEASE=False;CLOSING_STOP=None;INTERRUPTED=None;H=None
 started=time.monotonic();queue_deadline=started+F['queue']
 os.environ['OHM_BRIDGE_HARD_END']=repr(queue_deadline+F['wall']+30.)
 locks=[dict(P['lock'],acquired=False),dict(P['build_lock'],acquired=False)];fds=[]
 result={'schema':'ohm.qt.heading-source-successor.full.v1','passed':False,'scope_pin':sig(dump(P['scope'])),
  'native_activity':{'status':'not_started'},'queue_observation':{'admission_started':started,'attempted':0,'acquired':0}}
 admitted=False;phase='preflight'
 def timeout(signum,frame):
  global INTERRUPTED
  if signum!=signal.SIGALRM:INTERRUPTED=signum
 signal.signal(signal.SIGALRM,timeout);signal.signal(signal.SIGTERM,timeout);signal.signal(signal.SIGINT,timeout)
 def refuse(state,observation):
  result['unstarted_state']=state;result['fit_observation']=observation
  raise UnstartedRefusal(state)
 try:
  lifecycle_set(queue_deadline)
  validate_profile()
  assert 0<len(compressed)<=16384,('bundle storage bound',len(compressed))
  if sys.flags.optimize or not sys.flags.isolated or not sys.flags.no_site or not sys.dont_write_bytecode:raise RuntimeError('controller startup contract')
  assert signal.getsignal(signal.SIGCHLD)==signal.SIG_DFL and threading.active_count()==1
  assert sig(code)==P['operator_pin'] and sig(RUNNER)==TRUST['runner'] and sig(compressed)==TRUST['control']
  assert not OUT.exists() and OUT.parent.resolve(strict=True)==R/'.tmp'
  assert F['required_memory']==sum(F[k] for k in ('pss','tmpfs','prep_ram','reserve'))
  assert F['required_disk']==sum(F[k] for k in ('disk_floor','peer','root_cap','unused_disk_headroom'))
  inputs();source_files();assert prior()==F['prior_allocated']
  phase='queue';result['queue_observation']['started']=time.monotonic()
  bounded_terminal_notice({'state':'QUEUED','seconds':F['queue'],'order':[x['path'] for x in locks]},min(queue_deadline,time.monotonic()+1.))
  for lock in locks:
   fd=os.open(lock['path'],os.O_RDONLY|os.O_NOFOLLOW);fds.append(fd)
   result['queue_observation']['attempted']+=1
   st=os.fstat(fd);assert stat.S_ISREG(st.st_mode) and (st.st_dev,st.st_ino)==(lock['dev'],lock['ino'])
   while True:
    lifecycle_check()
    try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB);break
    except BlockingIOError:time.sleep(min(.05,max(0.,queue_deadline-time.monotonic())))
   lock['acquired']=True
   result['queue_observation']['acquired']+=1
  result['queue_observation']['finished']=time.monotonic()
  phase='locked-preflight'
  def fits(obs):
   return obs['memory']>=F['required_memory'] and obs['disk']>=F['required_disk'] and (obs['task_headroom'] is None or obs['task_headroom']>=F['tasks'])
  first=sample()
  if not fits(first):refuse('UNSTARTED_FIT_REFUSAL',first)
  inputs();source_files();assert prior()==F['prior_allocated'] and not OUT.exists()
  obs=sample()
  if time.monotonic()>=queue_deadline or not fits(obs):refuse('UNSTARTED_FINAL_FIT_REFUSAL',obs)
  lifecycle_set(min(queue_deadline+F['wall'],time.monotonic()+F['wall']))
  phase='admission'
  OUT.mkdir();admitted=True;(OUT/'ram').mkdir()
  H={'root':ident(OUT),'ram':ident(OUT/'ram')}
  write('primary.json',dump({'state':'admitted_no_stage','passed':False,'error':None}).ljust(4096,b' '))
  H['primary']=ident(OUT/'primary.json')
  write('control.json.gz',compressed[:12288]);write('run.py',compressed[12288:])
  controls=[pin(OUT/n) for n in ('control.json.gz','run.py')]
  cpu=min(os.sched_getaffinity(0));os.sched_setaffinity(0,{cpu})
  save('admission.json',{'initial_sample':first,'sample':obs,'post_rehash_final_fit':True,'profile':F,'controller':{'pid':os.getpid(),'birth':born(os.getpid())},'cpu':cpu,'operator':sig(code),'runner':TRUST['runner'],'logical_plan':sig(dump(P)),'borrowed_plan':BORROWED_PLAN,'owned':H,'locks':locks,'one_queue_deadline_monotonic':queue_deadline,'lifecycle_deadline':operation_deadline()})
  bounded_terminal_notice({'state':'ADMITTED','controller':{'pid':os.getpid(),'birth':born(os.getpid())}},min(operation_deadline(),time.monotonic()+1.))
  phase='guarded'
  result['native_activity']={'status':'unknown_guard_invoked'}
  kept=run_owned_guard(result)
  write('original.log',kept)
  phase='postchecks'
  inputs();source_files();result['input_posts']=True
  assert all(pin(r['path'])==r for r in controls);result['operator_posts']=True
  for r in BORROW_REFS:verify(r)
  result['borrowed_control_posts']=True
  assert not any((OUT/'ram').iterdir());result['ram_empty']=True
  worker=json.loads((OUT/'primary.json').read_bytes())
  result['native_activity']=worker.get('native_activity',{'status':'unknown_missing_worker_activity'})
  if result.get('exit') not in (None,0) and worker.get('error') is None:
   primary_event('guarded_exit',guarded_primary_data(result,'guarded-return'),worker.get('stages',[]),RuntimeError('Guarded child exit '+str(result['exit'])+'; no preserved compiler reason'))
   worker=json.loads((OUT/'primary.json').read_bytes())
  if not result['outer_log']['complete']:
   primary_event('outer_log_retention_refusal',guarded_primary_data(result,'controller-retention'),worker.get('stages',[]),RuntimeError('Complete outer log not retained'))
   worker=json.loads((OUT/'primary.json').read_bytes())
  result['worker']={'receipt':pin(OUT/'primary.json'),'state':worker.get('state'),'passed':worker.get('passed',False),'compile_passed':worker.get('compile_passed',False),'evidence':worker.get('evidence'),'error':worker.get('error')}
  result['passed']=bool(result.get('exit')==0 and result['true_reap'] and 'runner_error' not in result and 'primary_write_error' not in result and worker.get('passed',False) and worker.get('error') is None and worker.get('evidence_readback',False) and worker.get('source_posts',False) and worker.get('runtime_posts',False) and result.get('descendant_closure',{}).get('confirmed',False) and result['outer_log']['complete'])
 except UnstartedRefusal:pass
 except BaseException as e:
  result['passed']=False;result.setdefault('error',bounded_error(e,phase))
  try:lifecycle_closing()
  except BaseException as q:result['closing_setup_error']=bounded_error(q,'closing-setup')
  if phase=='queue' and isinstance(e,TimeoutError):result['unstarted_state']='UNSTARTED_FULL_BUILD_BUSY'
  if admitted and H and H.get('primary'):
   try:primary_event('controller_failure',guarded_primary_data(result,phase),[],e)
   except BaseException as p:result.setdefault('primary_write_error',bounded_error(p,'controller_primary'))
 finally:
  return finalize_controller(result,admitted,fds,locks)
def launched_python(mode,*args):
 return [sys.executable,'-I','-S','-B','-c',LAUNCHER,dump(TRUST).decode(),mode,*map(str,args)]
def source_helpers():
 import types
 if sys.flags.optimize or not sys.flags.isolated or not sys.flags.no_site or not sys.dont_write_bytecode:raise RuntimeError('provider startup contract')
 modules={}
 for name in ('build_disk_limits','build_resource_limits','build_watchdog_guardian'):
  ref=next(r for r in P['helpers'] if Path(r['path']).name==name+'.py')
  raw=READ_EXACT({'path':ref['path'],'pin':[ref['bytes'],ref['sha256']]})
  module=types.ModuleType(name);module.__file__=ref['path'];module.__package__=''
  sys.modules[name]=module
  exec(compile(raw,ref['path'],'exec',dont_inherit=True,optimize=0),module.__dict__)
  modules[name]=module
 return modules
def guardian_entry():
 module=source_helpers()['build_watchdog_guardian']
 sys.argv=[module.__file__,*sys.argv[3:]]
 module.main();return 0
def guarded():
 import resource
 original=resource.getrlimit(resource.RLIMIT_FSIZE)
 assert original[0]==resource.RLIM_INFINITY or original[0]>=4096
 assert original[1]==resource.RLIM_INFINITY or original[1]>=4096
 os.environ['OHM_BRIDGE14_NATIVE_FSIZE']=json.dumps(list(original))
 resource.setrlimit(resource.RLIMIT_FSIZE,(4096,original[1]))
 assert resource.getrlimit(resource.RLIMIT_FSIZE)==(4096,original[1])
 import types
 modules=source_helpers();limits=modules['build_resource_limits']
 guardian_path=modules['build_watchdog_guardian'].__file__
 original_popen=subprocess.Popen
 def provider_popen(argv,*args,**kwargs):
  if list(argv[:3])==[sys.executable,'-B',guardian_path]:
   argv=launched_python('--guardian',*argv[3:])
  return original_popen(argv,*args,**kwargs)
 limits.subprocess=types.SimpleNamespace(**{**vars(subprocess),'Popen':provider_popen})
 return limits.supervise_watchdog(argv=launched_python('--stage')[1:],report_path=OUT/'guard.json',
  wall_seconds=max(.001,min(F['wall'],operation_deadline()-time.monotonic())),memory_limit_bytes=F['pss'],max_tasks=F['tasks'],max_cpus=F['cpu'],
  address_space_limit_bytes=F['address_space'],disk_paths=[R],disk_floor_bytes=F['disk_floor'],max_open_files=8192)
def stage():
 import resource
 original=json.loads(os.environ['OHM_BRIDGE14_NATIVE_FSIZE'])
 assert isinstance(original,list) and len(original)==2 and all(type(v) is int for v in original)
 inherited=resource.getrlimit(resource.RLIMIT_FSIZE)
 assert inherited==(4096,original[1])
 resource.setrlimit(resource.RLIMIT_FSIZE,tuple(original))
 assert resource.getrlimit(resource.RLIMIT_FSIZE)==tuple(original)
 args=['/usr/bin/bwrap','--die-with-parent','--unshare-net','--ro-bind','/','/','--proc','/proc','--dev','/dev',
  '--bind',str(OUT),str(OUT),'--size',str(F['tmpfs']),'--tmpfs',str(OUT/'ram'),'--chdir',str(OUT/'ram'),
  *launched_python('--materialize')]
 os.execv(args[0],args)
def materialize():
 ram=OUT/'ram';tree=ram/'tree'
 assert os.statvfs(ram).f_blocks*os.statvfs(ram).f_frsize==F['tmpfs']
 files=source_files()
 for name,b in files.items():
  p=tree/name;p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes(b);p.chmod(0o444)
 args=['/usr/bin/bwrap','--die-with-parent','--unshare-net','--ro-bind','/','/','--proc','/proc','--dev','/dev',
  '--bind',str(OUT),str(OUT),'--bind',str(ram),str(ram),'--ro-bind',str(tree),str(tree),
  '--overlay-src','/usr/include','--overlay-src',P['include_overlay'],'--ro-overlay','/usr/include',
  '--chdir',str(tree),*launched_python('--worker')]
 os.execv(args[0],args)
def safe_diagnostic(result,value):
 try:
  bounded_terminal_notice(value,min(operation_deadline(),time.monotonic()+.2))
  return True
 except BaseException as e:
  result['passed']=False
  result.setdefault('diagnostic_error',bounded_error(e,'diagnostic-stdout'))
  return False
def worker_inner():
 ram=OUT/'ram';tree=ram/'tree';used={};known={};stages=[];mapped={};elves={}
 result={'schema':'ohm.qt.heading-source-successor.result.v1','passed':False,'source':P['source_inventory'],'bridge':P['bridge']['patch_pin'],'whole_client':False,'old148_replayed':False,'native_activity':{'status':'not_started','attempted_commands':0,'observed_reaps':0,'completion_unknown':False}}
 def emit(state,error=None,phase=None):
  data={**result,**guarded_primary_data(result,phase or state)}
  try:primary_event(state,data,stages,error);return True
  except BaseException as e:
   result['passed']=False
   diagnostic=bounded_error(e,'worker-primary-write')
   result.setdefault('error',diagnostic);result['primary_write_error']=diagnostic
   result.setdefault('failure_details',[]).append({'phase':'worker-primary-write','type':type(e).__name__,'message':str(e),'traceback':traceback.format_exc()})
   safe_diagnostic(result,{'state':'PRIMARY_WRITE_FAILED','error':diagnostic})
   return False
 def failure(e,phase):
  result['passed']=False;result.setdefault('error',bounded_error(e,phase))
  result.setdefault('failure_details',[]).append({'phase':phase,'type':type(e).__name__,'message':str(e),'traceback':traceback.format_exc()})
  emit('worker_failure',e,phase)
 for n in ['logs','run','heading-run','paint-run','home','config','cache','data','runtime','objects']:(ram/n).mkdir()
 (ram/'runtime').chmod(0o700)
 env={**os.environ,'TMPDIR':str(ram),'HOME':str(ram/'home'),'XDG_CONFIG_HOME':str(ram/'config'),
  'XDG_CACHE_HOME':str(ram/'cache'),'XDG_DATA_HOME':str(ram/'data'),'XDG_RUNTIME_DIR':str(ram/'runtime'),
  'QT_QPA_PLATFORM':'offscreen','QT_PLUGIN_PATH':P['plugin_path'],'LD_LIBRARY_PATH':':'.join(P['library_dirs'])}
 for k in ['LD_PRELOAD','CPATH','CPLUS_INCLUDE_PATH','C_INCLUDE_PATH','PYTHONPATH']:env.pop(k,None)
 stop=threading.Event();mutex=threading.Lock();fs={'phase':'setup','samples':0,'peak_used':0,'phases':{}}
 def measure():
  v=os.statvfs(ram);used_bytes=(v.f_blocks-v.f_bfree)*v.f_frsize
  with mutex:
   fs['samples']+=1;phase=fs['phase'];fs['phases'][phase]=max(fs['phases'].get(phase,0),used_bytes)
   fs['peak_used']=max(fs['peak_used'],used_bytes)
 observer_errors=[]
 def monitor():
  try:
   while not stop.wait(.2):measure()
  except BaseException as e:observer_errors.append(e);stop.set()
 observer=threading.Thread(target=monitor,daemon=True);observer.start()
 def run(name,argv,cwd=tree):
  with mutex:fs['phase']=name
  measure();path=ram/'logs'/name
  assert emit('phase_started',phase=name),'phase receipt write failed before command'
  assert safe_diagnostic(result,{'phase':name,'unix':time.time()}),'phase diagnostic unavailable'
  activity=result['native_activity'];activity['attempted_commands']+=1
  activity['status']='invocation_attempted';activity['completion_unknown']=True
  assert emit('command_attempted',phase=name),'command-attempt receipt unavailable'
  with path.open('xb') as f:
   rc=subprocess.run(list(map(str,argv)),cwd=cwd,env=env,stdout=f,stderr=subprocess.STDOUT,timeout=max(.001,operation_deadline()-time.monotonic())).returncode
   entry={'name':name,'argv':list(map(str,argv)),'cwd':str(cwd),'exit':rc,'log':None};stages.append(entry)
   activity['observed_reaps']+=1;activity['status']='observed_reaped';activity['completion_unknown']=False
   assert emit('phase_reaped',phase=name),'phase receipt write failed after observed exit'
  measure();b=path.read_bytes();entry['log']=sig(b)
  assert emit('phase_logged',phase=name),'phase log receipt write failed'
  assert len(b)<=1<<20,('complete log bound',name,len(b))
  assert rc==0,(name,rc,b[-4000:].decode(errors='replace'))
  return b
 def deps(name,argv):
  d=ram/'objects'/(name+'.d');run(name+'-deps',argv+['-M','-MF',d])
  for path in shlex.split(d.read_text().replace('\\\n',' ').split(':',1)[1]):
   r=pin(Path(path));wanted=source.get(r['path'],known.get(r['path']))
   assert r==wanted,('unbound actual compiler dependency',r);used[r['path']]=r
 def maps(path,exe):
  output={}
  for line in path.read_text().splitlines():
   a=line.split(None,5)
   if len(a)!=6 or not a[5].startswith('/'):continue
   r=pin(a[5]);st=Path(r['path']).stat();major,minor=(int(v,16) for v in a[3].split(':'))
   assert (os.major(st.st_dev),os.minor(st.st_dev),st.st_ino)==(major,minor,int(a[4]))
   assert r==elves.get(r['path'],known.get(r['path'])),('unbound actual runtime',r)
   output[r['path']]=r
  required=[exe,*[Path(r['path']) for r in P['runtime'] if any(k in r['path'] for k in ('libQt6Core.','libQt6Gui.','libQt6Widgets.','libqoffscreen.so'))]]
  for p in required:assert str(p.resolve(strict=True)) in output,('required mapping missing',str(p))
  return output
 try:
  assert emit('worker_started',phase='setup'),'initial worker receipt write failed'
  known=inputs()
  source={str(tree/n):{'path':str(tree/n),**r} for n,r in P['source_posts'].items()}
  for r in source.values():verify(r)
  flags=[s.replace('@TREE@',str(tree)) for s in P['cxx_flags']]
  main=[P['cxx'],*flags,tree/'desktop/src/MainWindow.cpp'];deps('main',main);run('main-syntax',main+['-fsyntax-only'])
  for name,file in [('heading','HeadingBridge13Test.cpp'),('paint','CellPaintTest.cpp')]:
   argv=[P['cxx'],*flags,tree/'desktop/tests'/file];deps(name,argv)
   exe=ram/(name+'-controls');run(name+'-compile-link',argv+['-s','-Wl,--no-undefined',*P['link_libraries'],'-o',exe])
   r=pin(exe);assert exe.read_bytes()[:6]==b'\x7fELF\x02\x01';elves[r['path']]=r
  result['compile_passed']=True;result['compiled_elfs']=elves
  # Keep both exact tools in bounded RAM through downstream tests and evidence.
  raw=run('heading-controls',[ram/'heading-controls',ram/'heading-run'],ram/'heading-run')
  values=[json.loads(l) for l in raw.splitlines() if l.startswith(b'{"')];assert len(values)==1
  h=values[0];assert h['passed'] and len(h['counter_cases'])==8 and h['heading_style_controls']==4
  assert h['generated_path_controls']==4 and h['caption_empty_path_controls']==4 and h['font_family_lines_before']==2 and h['font_family_lines_after']==1
  for i,c in enumerate(h['counter_cases']):
   expected=P['test_cases'][i]
   assert c['case']==i and c['accepted']==expected['expect'] and c['before']==expected['old_companion_accepts'] and c['after']==expected['expect']
  result['heading']=h;mapped['heading']=maps(ram/'heading-run/runtime-maps.txt',ram/'heading-controls')
  raw=run('paint-controls',[ram/'paint-controls',ram/'paint-run/runtime-maps.txt'],ram/'paint-run')
  values=[json.loads(l) for l in raw.splitlines() if l.startswith(b'{"')];assert len(values)==1
  paint=values[0];assert paint['passed'] and paint['checks']==160 and paint['native_tables']==3 and paint['flow_tables']==3 and paint['pixel_reflows']==9
  result['paint']=paint;mapped['paint']=maps(ram/'paint-run/runtime-maps.txt',ram/'paint-controls')
  result['passed']=True
 except BaseException as e:failure(e,stages[-1]['name'] if stages else 'setup')
 finally:
  try:
   for n,r in P['source_posts'].items():assert sig((tree/n).read_bytes())==[r['bytes'],r['sha256']],n
   for r in [*used.values(),*elves.values()]:verify(r)
   inputs();result['source_posts']=True;result['runtime_posts']=True
  except BaseException as e:failure(e,'source-runtime-posts')
  try:measure()
  except BaseException as e:failure(e,'filesystem-final-sample')
  try:stop.set()
  except BaseException as e:failure(e,'filesystem-observer-stop')
  try:observer.join(timeout=max(0.,min(1.,operation_deadline()-time.monotonic())))
  except BaseException as e:failure(e,'filesystem-observer-join')
  alive=True
  try:alive=observer.is_alive()
  except BaseException as e:failure(e,'filesystem-observer-state')
  if alive:failure(RuntimeError('Filesystem observer did not confirm termination'),'filesystem-observer-join')
  for e in observer_errors:failure(e,'filesystem-observer')
  result['filesystem']={k:v for k,v in fs.items() if k!='phase'}
  result['filesystem']['measurement']='0.2s plus phase boundaries; sampled peak, hard tmpfs cap'
  result['filesystem']['limit']=F['tmpfs'];result['stages']=stages;result['mapped_runtime']=mapped
  result['dependency_count']=len(used);result['dependency_map_pin']=sig(dump(used))
  try:
   (ram/'run/worker-detail.json').write_bytes(dump(result))
   (ram/'run/dependency-paths.json').write_bytes(dump(list(used)))
   stream=io.BytesIO();members=[]
   with tarfile.open(fileobj=stream,mode='w:xz',preset=6) as ar:
    paths=[*sorted((ram/'logs').glob('*')),*sorted((ram/'objects').glob('*.d')),*sorted((ram/'run').glob('*'))]
    paths += [ram/'heading-run/runtime-maps.txt',ram/'paint-run/runtime-maps.txt']
    for p in paths:
     if not p.exists():continue
     assert p.is_file() and not p.is_symlink()
     b=p.read_bytes();name=str(p.relative_to(ram));members.append((name,sig(b)))
     info=tarfile.TarInfo(name);info.size=len(b);info.mode=0o400;ar.addfile(info,io.BytesIO(b))
   packed=stream.getvalue()
   if len(packed)>F['evidence_limit']:
    result['passed']=False;result['retention_refusal']={'complete_bytes':len(packed),'complete_sha256':sig(packed)[1],'cap':F['evidence_limit']}
    failure(RuntimeError('Complete evidence archive exceeds selected retention cap'),'evidence-retention')
   else:
    write('evidence.tar.xz',packed);result['evidence']=pin(OUT/'evidence.tar.xz')
    retained=verify(result['evidence']).read_bytes()
    with tarfile.open(fileobj=io.BytesIO(retained),mode='r:xz') as ar:
     assert ar.getnames()==[name for name,p in members]
     for name,wanted in members:
      m=ar.getmember(name);assert m.isfile() and m.mode==0o400 and sig(ar.extractfile(m).read())==wanted
    result['evidence_readback']=True
  except BaseException as e:failure(e,'evidence-finalization')
  finally:
   result['passed']=bool(result.get('passed') and result.get('error') is None and result.get('evidence_readback') and result.get('source_posts') and result.get('runtime_posts') and not alive and 'diagnostic_error' not in result)
   emit('worker_closed',phase='worker-close')
 return 0 if result['passed'] else 1
def worker():
 try:return worker_inner()
 except BaseException as e:
  data={'passed':False,'phase':'worker-unhandled','error':bounded_error(e,'worker-unhandled')}
  try:primary_event('worker_unhandled',guarded_primary_data(data,'worker-unhandled'),[],e)
  except BaseException as p:safe_diagnostic(data,{'state':'WORKER_PRIMARY_UNAVAILABLE','error':data['error'],'finalization':bounded_error(p,'worker-primary')})
  return 1
def dispatch(mode):
 try:
  if mode=='--guarded':return guarded()
  if mode=='--guardian':return guardian_entry()
  if mode=='--stage':stage();return 1
  if mode=='--materialize':materialize();return 1
  if mode=='--worker':return worker()
  raise ValueError('unknown mode')
 except BaseException as e:
  result={'passed':False,'error':bounded_error(e,mode)}
  try:primary_event('entry_failure',guarded_primary_data(result,mode),[],e)
  except BaseException as p:safe_diagnostic(result,{'state':'ENTRY_PRIMARY_UNAVAILABLE','error':result['error'],'finalization':bounded_error(p,'entry-primary')})
  return 1
if __name__=='__main__':
 raise SystemExit('Use the separately pinned borrowed-plan runner; no direct source launch')
