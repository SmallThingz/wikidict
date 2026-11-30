import ast,hashlib,json,os,select,sys,types
from pathlib import Path
ROOT=Path(__file__).resolve().parent;REPO=ROOT.parent.parent
SOURCE_ALLOWANCE=65536
BASE=REPO/'.tmp/a3-ti-cell-paint-issuer08/qualify.py'
raw=BASE.read_bytes()
if len(raw)!=15748 or hashlib.sha256(raw).hexdigest()!='31e214b6cf6f94b092b8e5b312f8b0f80a3ef7d9f516209f79493a0d3affa4b5':raise ValueError('Exact08 runner')
text=raw.decode()
def change(old,new):
 global text
 if text.count(old)!=1:raise ValueError('Runner anchor:'+old[:70])
 text=text.replace(old,new)
frozen=(ROOT/'freeze.json').read_bytes()
if hashlib.sha256(frozen).hexdigest()!=os.environ['TI_ISSUER_FREEZE_SHA256']:raise ValueError('Frozen interval contract')
intervals=json.loads(frozen)['source_intervals']
prepare_path=ROOT/'prepare.py'
prepare_bytes=prepare_path.read_bytes()
prepare_pin=json.loads(frozen)['sources']['prepare.py']
if dict(bytes=len(prepare_bytes),sha256=hashlib.sha256(prepare_bytes).hexdigest())!=prepare_pin:raise ValueError('Consumed preparer source differs')
prepare=types.ModuleType('prepare');prepare.__file__=str(prepare_path)
sys.modules['prepare']=prepare
exec(compile(prepare_bytes,str(prepare_path),'exec'),prepare.__dict__)
prepare.sha=lambda b:hashlib.sha256(b).hexdigest()
def splice(source,left,right,role,replacement):
 if source.count(left)!=1 or source.count(right)!=1:raise ValueError('Interval anchors:'+role)
 start=source.index(left);end=source.index(right,start)
 selected=source[start:end].encode()
 expected=intervals[role]
 if expected is None:raise ValueError('Unbound exact source interval:'+role)
 if [len(selected),hashlib.sha256(selected).hexdigest()]!=expected:raise ValueError('Source interval join:'+role)
 return source[:start]+replacement+source[end:]
change("89e6a9b356b62960e6f413b06aaed3dd21bc2c60","46d86a6ef31173158d787d6c8de956dcd521ee46")
change("profile-","")
change("cell paint issuance","hello")
change("E+32768","E+SOURCE_ALLOWANCE")
change(">32768",">SOURCE_ALLOWANCE")
change("],l","],source_charge=source_charge(),l")
change("55 e","55 or name=='compiler/tools/testdata/ti-hello/expander/dict-bundle-expander' e")
text=splice(text," if (RAM/'sun-painted.dpr').exists():"," if (RAM/'manifest.json').exists():",'output_retention'," if status==0:\n  try:current_success(result)\n  except Exception as e:status=1;result['success_contract_error']=str(e)\n try:prepare.retain(RAM,OUT,status==0)\n except Exception as e:status=1;result['output_retention_error']=str(e)\n")
text=splice(text," for pid,birth in [(2031400,53633755)"," locks=[",'historical_closure'," prior12()\n")
text=splice(text,"  s=os.statvfs(ROOT)\n  if ","\ntry:\n if sys.argv",'outer_finalization'," except BaseException as error:\n  failure=retain_failure(failure,fault(error))\n  terminal=finite_close(failure) if started and not closed else dict(exit=1,supervision_error=failure,cleanup_complete=closed,owned_ram_removed=closed,native_remaining=0 if closed else None,native_started=started)\n  terminal['native_exit']=locals().get('native_status')\n finally:\n  release_errors.extend(release_locks(fds))\n return finalize(terminal,release_errors)\n")
change("for fd in fds:os.close(fd)\n     fds=[]","errors=release_locks(fds);release_errors.extend(errors)\n     if errors:\n      active=sys.exc_info()[1]\n      if active is not None:failure=retain_failure(failure,fault(active))\n      raise ValueError('Queue lock release failed')")
change("st=0","st=0;failure=None;terminal=None;release_errors=[]")
change(");R",");claim_attempt();R")
change("started=True;","")
change("try:st","started=True\n  try:st")
change(";failure=dict(type=type(e).__name__,message=str(e",";failure=retain_failure(failure,dict(type=type(e).__name__,message=str(e)")
change("dict(message='Durable cap exceeded',bytes=amount","retain_failure(failure,dict(message='Durable cap exceeded',bytes=amount)")
change("OUT.is_dir() and not(OUT/'failure.json').exists():save(OUT/'failure.json',dict(error=str(e),traceback=traceback.format_exc()","not sys.argv[1:]:os._exit(finalize(dict(exit=1,supervision_error=fault(e),cleanup_complete=False,native_remaining=None),[]")
change("int(Path('/proc/self/stat').read_text().rsplit(')',1)[1].split()[19])","INVOCATION[1]")
change("g=json.loads((HERE/'guard.json').read_bytes());gg=json.loads((HERE/'guard-guardian.json').read_bytes()","native_status=status if failure is None else None\n  g,gg,guard_pins=joined_guards(")
change("sum(p.stat().st_blocks*512 for p in ROOT.rglob('*') if p.is_file()","allocated_total(")
change("s,su","s,native_exit=native_status,su")
change("ref(HERE/'guard.json'),guardian=ref(HERE/'guard-guardian.json')","guard_pins['guard.json'],guardian=guard_pins['guard-guardian.json']")
change("[]:raise SystemE","[]:os._e")
for tag in ('WAITING','ADMITTED'):
 old,=[x.strip().split(';')[0] for x in text.splitlines() if "'"+tag+"_TI_ISSUER08'" in x]
 change(old,old.replace('print(json.dumps(','bounded_log(').replace('),flush=True)',')'))
text=text.replace('TI_ISSUER08','TI_HELLO_OWNER06')
tree=ast.parse(text)
if not isinstance(tree.body[-1],ast.Try):raise ValueError('Runner entry shape')
entry=tree.body[-1]
exec(compile(ast.Module(body=tree.body[:-1],type_ignores=[]),str(BASE)+'#hello-source','exec'),globals())
original_inputs=source_inputs
ATTEMPT=INVOCATION=None
def claim_attempt():
 global ATTEMPT,INVOCATION
 s=HERE.lstat()
 if not stat.S_ISDIR(s.st_mode):raise ValueError('Exclusive attempt is not a directory')
 ATTEMPT=(s.st_dev,s.st_ino)
 INVOCATION=(os.getpid(),int(Path('/proc/self/stat').read_text().rsplit(')',1)[1].split()[19]))
def owned_attempt():
 if ATTEMPT is None:return False
 try:s=HERE.lstat()
 except OSError:return False
 return stat.S_ISDIR(s.st_mode) and (s.st_dev,s.st_ino)==ATTEMPT
def fault(error):return dict(type=type(error).__name__,message=str(error))
def release_locks(fds):
 errors=[]
 for fd in reversed(fds):
  for operation,call in [('unlock',lambda:fcntl.flock(fd,fcntl.LOCK_UN)),('close',lambda:os.close(fd))]:
   try:call()
   except BaseException as error:errors.append(dict(fd=fd,operation=operation,**fault(error)))
 fds.clear()
 return errors
def source_charge():
 paths=[ROOT,*[ROOT/name for name in NAMES]]
 before=[path.lstat() for path in paths]
 if len(NAMES)!=4 or not stat.S_ISDIR(before[0].st_mode) or any(not stat.S_ISREG(s.st_mode) or s.st_nlink!=1 for s in before[1:]):raise ValueError('Source requires directory and four independent regular files')
 allowed=set(NAMES)
 if HERE.exists():
  if not stat.S_ISDIR(HERE.lstat().st_mode):raise ValueError('Attempt is not a directory')
  allowed.add(HERE.name)
 if {p.name for p in ROOT.iterdir()}!=allowed:raise ValueError('Unexpected source-root member')
 if any(signature(path.lstat())!=signature(s) for path,s in zip(paths,before)):raise ValueError('Source allocation changed during measurement')
 logical=sum(s.st_size for s in before[1:])
 allocated=sum(s.st_blocks*512 for s in before)
 if logical>SOURCE_ALLOWANCE or allocated>SOURCE_ALLOWANCE:raise ValueError('TI06 source logical/allocated allowance exceeded')
 return dict(logical_bytes=logical,allocated_bytes=allocated,root_allocated_bytes=before[0].st_blocks*512,file_allocated_bytes={name:s.st_blocks*512 for name,s in zip(NAMES,before[1:])})
def source_inputs():
 plan=original_inputs()
 if plan['schema']!='wikidict.ti.hello-focused-source-plan.v1' or plan['source_phase_cap']!=SOURCE_ALLOWANCE or plan['source_allocation_cap']!=SOURCE_ALLOWANCE:raise ValueError('Plan contract')
 if set(plan['sources'])!=set(NAMES)-{'freeze.json'}:raise ValueError('Four-file source membership')
 source_charge()
 for name,row in plan['sources'].items():pin(ROOT/name,row)
 name='.tmp/a3-ti-cell-paint-issuer08/freeze.json'
 held=json.loads(read_exact(REPO/name,plan['inputs'][name]))['inputs']
 shared={p:row for p,row in held.items() if p.startswith(('/', 'compiler/tools/build_')) or p in (str(BASE.relative_to(REPO)),str(ZU.relative_to(REPO)),'.tmp/toolchain/usr/lib/x86_64-linux-gnu/libLLVM.so.23.1')}
 encoded=json.dumps(shared,sort_keys=True,separators=(',',':')).encode()
 if len(shared)!=9 or hashlib.sha256(encoded).hexdigest()!=plan['shared_input_set_sha256']:raise ValueError('Inherited exact input set')
 for p,row in shared.items():pin(REPO/p,row)
 operators=[p for p in shared if Path(p).name=='python3.12']
 if len(operators)!=1 or Path(sys.executable).resolve()!=Path(operators[0]):raise ValueError('Running Python differs from pinned operator')
 return plan
def current_success(result):
 wanted=source_inputs()['tests']
 found=json.loads((OUT/'discovery.stdout').read_bytes())
 names=found['tests']
 if len(wanted)!=3 or found['compiled_test_count']!=3 or len(names)!=3 or len(set(names))!=3 or any(sum(n.endswith('.test.'+w) for n in names)!=1 for w in wanted):raise ValueError('Current three-selector discovery')
 phases=result['phases']
 if [(p['label'],p['exit']) for p in phases]!=[('compile',0),('discovery',0),('test1',0),('test2',0),('test3',0)]:raise ValueError('Current three-selector execution')
 for phase,name in zip(phases[2:],names):
  if len(phase['command'])!=3 or phase['command'][1:]!=['--dict-run-test',name]:raise ValueError('Current selector command')
def retain_failure(first,later):
 if first is None:return later
 return {**first,'secondary':[*first.get('secondary',[]),later]}
def signature(s):
 return (s.st_dev,s.st_ino,s.st_mode,s.st_nlink,s.st_size,s.st_mtime_ns,s.st_ctime_ns,s.st_blocks)
def attempt(errors,label,call):
 try:return True,call()
 except BaseException as error:errors.append(dict(operation=label,**fault(error)));return False,None
def opened_report(path):
 fd=None;errors=[];raw=b''
 try:
  fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
  before=os.fstat(fd)
  if not stat.S_ISREG(before.st_mode) or before.st_nlink!=1 or not 0<=before.st_size<=65536:raise ValueError('Report FD shape')
  while len(raw)<=before.st_size:
   block=os.read(fd,before.st_size+1-len(raw))
   if not block:break
   raw+=block
  if len(raw)!=before.st_size or signature(os.fstat(fd))!=signature(before) or signature(path.lstat())!=signature(before):raise ValueError('Consumed report changed')
 except BaseException as error:errors.append(fault(error))
 finally:
  if fd is not None:attempt(errors,'report close',lambda:os.close(fd))
 if errors:raise ValueError(json.dumps(errors))
 return json.loads(raw),dict(bytes=len(raw),sha256=hashlib.sha256(raw).hexdigest())
def joined_guards():
 if not owned_attempt() or INVOCATION is None:raise ValueError('Unowned supervisor')
 values={leaf:opened_report(HERE/leaf) for leaf in ('guard.json','guard-guardian.json')}
 g,gg=(values[leaf][0] for leaf in ('guard.json','guard-guardian.json'))
 pairs=[(g[role+'_pid'],g[role+'_start_time_ticks']) for role in ('child','guardian')]
 for pid,birth in pairs:
  if type(pid)!=int or type(birth)!=int or pid<=1 or birth<=0 or pid in (INVOCATION[0],os.getppid()):raise ValueError('Owned process identity')
 if pairs[0][0]==pairs[1][0] or (gg['root_pid'],gg['root_start'])!=pairs[0] or gg['guardian_pid']!=pairs[1][0] or (gg['supervisor_pid'],gg['supervisor_start'])!=INVOCATION:raise ValueError('Guardian identity joins')
 for key in ('root_pid','root_start','guardian_pid','supervisor_pid','supervisor_start'):
  if type(gg[key])!=int:raise ValueError('Guardian identity type')
 if not owned_attempt():raise ValueError('Attempt changed during guard read')
 return g,gg,{leaf:row[1] for leaf,row in values.items()}
def allocated_total():
 if not owned_attempt():raise ValueError('No attempt ownership')
 deadline=time.monotonic()+2;pending=[ROOT];amount=count=0;device=ROOT.lstat().st_dev
 while pending:
  if time.monotonic()>=deadline or count>=4096:raise ValueError('Inventory bound')
  path=pending.pop();s=path.lstat();count+=1;amount+=s.st_blocks*512
  if s.st_dev!=device:raise ValueError('Mounted inventory')
  if stat.S_ISDIR(s.st_mode):
   for child in path.iterdir():
    if len(pending)+count>=4096 or time.monotonic()>=deadline:raise ValueError('Directory inventory bound')
    pending.append(child)
  elif not stat.S_ISREG(s.st_mode):raise ValueError('Unsafe inventory member')
  if signature(path.lstat())!=signature(s):raise ValueError('Inventory member changed')
 return amount
def terminal_emit(value):
 ok=False;blocking=None
 try:
  raw=(json.dumps(value,sort_keys=True)+'\n').encode()
  if len(raw)>32768:raise ValueError('Terminal bound')
  blocking=os.get_blocking(1);os.set_blocking(1,False)
  poll=select.poll();poll.register(1,select.POLLOUT);deadline=time.monotonic()+2;offset=0
  while offset<len(raw):
   remaining=deadline-time.monotonic()
   if remaining<=0:raise TimeoutError('Terminal deadline')
   if not poll.poll(max(1,min(100,int(remaining*1000)))):continue
   if time.monotonic()>=deadline:raise TimeoutError('Late terminal readiness')
   try:n=os.write(1,raw[offset:])
   except BlockingIOError:continue
   if n<=0:raise OSError('Terminal closed')
   offset+=n
  if time.monotonic()>=deadline:raise TimeoutError('Late terminal completion')
  ok=True
 except BaseException:pass
 finally:
  if blocking is not None:
   try:os.set_blocking(1,blocking);ok=ok and time.monotonic()<deadline
   except BaseException:ok=False
 return ok
def bounded_log(value):
 if not terminal_emit(value):raise OSError('Bounded log failed')
def finite_close(primary):
 report=dict(exit=1,primary_error=primary,cleanup_complete=False,native_remaining=None,owned_ram_removed=False,native_started=True,actions=[])
 deadline=time.monotonic()+10
 try:g,gg,pins=joined_guards();report['receipts']=pins
 except BaseException as error:report['join_error']=fault(error);return report
 for role in ('child','guardian'):
  pid,birth=g[role+'_pid'],g[role+'_start_time_ticks'];fd=None
  action=dict(role=role,pid=pid,birth=birth,errors=[]);report['actions'].append(action)
  try:
   if time.monotonic()>=deadline or not owned_attempt():raise ValueError('Cleanup boundary')
   if not alive(pid,birth):action['absent']=True;continue
   try:fd=os.pidfd_open(pid,0)
   except ProcessLookupError:action['absent']=True;continue
   if not alive(pid,birth):action['absent']=True;continue
   poll=select.poll();poll.register(fd,select.POLLIN)
   for sig in (signal.SIGTERM,signal.SIGKILL):
    if time.monotonic()>=deadline or not owned_attempt():raise ValueError('Cleanup boundary')
    if poll.poll(0):break
    try:signal.pidfd_send_signal(fd,sig)
    except ProcessLookupError:break
    poll.poll(max(0,min(1000,int((deadline-time.monotonic())*1000))))
   action['absent']=not alive(pid,birth)
  except BaseException as error:action['errors'].append(fault(error))
  finally:
   if fd is not None:attempt(action['errors'],'pidfd close',lambda:os.close(fd))
 report['known_owned_absent']=all(x.get('absent') is True for x in report['actions'])
 return report
def finalize(terminal,release_errors):
 terminal=dict(terminal or dict(exit=1,cleanup_complete=False,native_remaining=None))
 terminal.update(resource_locks_returned=not release_errors,authoritative_success=False,receipt_after_lock_release=True,controller_exit_and_bound_terminal_required=True)
 if release_errors:
  terminal['exit']=1
  terminal['supervision_error']=retain_failure(terminal.get('supervision_error',terminal.get('primary_error')),dict(lock_release_errors=release_errors))
 try:
  if terminal.get('native_started') and not terminal.get('cleanup_complete'):raise ValueError('Unconfirmed writers')
  amount=allocated_total();raw=(json.dumps(terminal,sort_keys=True)+'\n').encode();fs=os.statvfs(ROOT)
  unit=max(4096,fs.f_bsize,fs.f_frsize);proposed=((len(raw)+unit-1)//unit+1)*unit
  if len(raw)>16384 or amount+proposed+32768>DURABLE or fs.f_bavail*fs.f_frsize<FLOOR+PEER+proposed+32768 or not owned_attempt():raise ValueError('Closing allocation/floor')
  put(HERE/'complete.json',raw)
  _,row=opened_report(HERE/'complete.json')
  if row!=dict(bytes=len(raw),sha256=hashlib.sha256(raw).hexdigest()) or allocated_total()+32768>DURABLE:raise ValueError('Receipt post')
  fs=os.statvfs(ROOT)
  if fs.f_bavail*fs.f_frsize<FLOOR+PEER+32768 or not owned_attempt():raise ValueError('Receipt floor/ownership post')
  terminal['receipt']=row
 except BaseException as error:terminal['exit']=1;terminal['receipt_error']=fault(error)
 return terminal['exit'] if terminal_emit(dict(status='CLOSED_TI_HELLO_OWNER06',terminal=terminal)) else 1
def prior12():
 name='.tmp/a3-ti-cell-paint-issuer12/attempt01/';r=REPO/name
 c=json.loads(prepare.data(name+'complete.json'))
 for leaf,key in [('guard.json','guard'),('guard-guardian.json','guardian')]:pin(r/leaf,c[key])
 g=json.loads((r/'guard.json').read_bytes());gg=json.loads((r/'guard-guardian.json').read_bytes())
 result=json.loads(prepare.data(name+'published/result.json'))
 if c['exit']!=0 or not c['natural_reap'] or not c['cleanup_complete'] or not c['owned_ram_removed'] or not c['FULL_and_build_held_through_cleanup'] or not g['cleanup_complete'] or g['guardian_exit_status']!=0 or gg['reason']!='normal_done' or (r/'ram').exists():raise ValueError('Issuer12 closure')
 if [(p['label'],p['exit']) for p in result['phases']]!=[('compile',0),('discovery',0),('test1',0),('test2',0)]:raise ValueError('Issuer12 scope')
 for p,b in [('child_pid','child_start_time_ticks'),('guardian_pid','guardian_start_time_ticks')]:
  if alive(g[p],g[b]):raise ValueError('Issuer12 child remains')
def stage_change(old,new):
 global stage_source
 if stage_source.count(old)!=1:raise ValueError('Stage anchor:'+old[:70])
 stage_source=stage_source.replace(old,new)
stage_change("['git','ls-tree'","['/usr/bin/git','--no-replace-objects','ls-tree'")
stage_change("['git','cat-file'","['/usr/bin/git','--no-replace-objects','cat-file'")
stage_change("cwd=REPO)\n rows=[]","cwd=REPO,env={**os.environ,'GIT_NO_LAZY_FETCH':'1','GIT_OPTIONAL_LOCKS':'0','GIT_ALLOW_PROTOCOL':''})\n rows=[]")
stage_change("'GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':''","'GIT_NO_LAZY_FETCH':'1','GIT_OPTIONAL_LOCKS':'0','GIT_ALLOW_PROTOCOL':''")
stage_source=splice(stage_source," if hashlib.sha256(listing).hexdigest()!=","\n files={}",'source_cohort'," expected=prepare.catalogue()\n if len(rows)!=3340 or {x[0] for x in rows}!=set(expected) or sum(x[3] for x in rows)!=sum(x[0] for x in expected.values())-604:raise ValueError('Fixed46d source cohort')")
exec(compile(stage_source,str(BASE)+'#fixed46d-stage','exec'),globals())
def catalogue():
 b=gzip.decompress(prepare.data('.tmp/euler-ti-planet-paint-writer03/source-manifest.json.gz'))
 if len(b)!=455348 or prepare.sha(b)!='90bc65ac83e819697fa21227bca0f4c3553be1513a9e22166daea23b599199c2':raise ValueError('Inventory')
 return json.loads(b)
prepare.catalogue=catalogue
def lifecycle_tests(n):
 import types
 S=types.SimpleNamespace;saved=dict(n);case='';events=[];files={};wire=bytearray();fds={};now=0
 base='root/attempt'
 def run(nodes):exec(compile(ast.fix_missing_locations(ast.Module(body=nodes,type_ignores=[])),'actual-lifecycle','exec'),n)
 class Exit(BaseException):pass
 class P:
  def __init__(self,name):self.name=name
  def __truediv__(self,x):return P(self.name+'/'+x)
  def lstat(self):
   directory=self.name in ('root',base,base+'/empty')
   size=len(files.get(self.name,b''))
   return S(st_dev=1,st_ino=9 if case=='changed' else 2,st_mode=0o40755 if directory else 0o100444,st_nlink=1,st_size=size,st_mtime_ns=1,st_ctime_ns=1,st_blocks=10000 if case=='durable' else 8)
  stat=lstat
  def iterdir(self):return iter([P(base)] if self.name=='root' else [P(x) for x in dict.fromkeys([base+'/empty',base+'/partial.part',*files])] if self.name==base else [])
 def clock():
  nonlocal now
  now+=1 if case=='deadline' else .001
  return now
 class Poll:
  def register(self,fd,_):self.fd=fd
  def poll(self,_):
   nonlocal now
   if self.fd==1 and case=='poll':now+=3
   return [1] if self.fd==1 and case!='deadline' else []
 def error():raise OSError('injected')
 def close(fd):
  events.append(('close',fd))
  if (case in ('release','primary') and fd==22) or (case=='pidclose' and fd==103) or (case=='report_close' and fd>=40):error()
 def unlock(fd,_):
  events.append(('unlock',fd))
  if case in ('release','primary') and fd==22:error()
 def put(path,raw):
  if case=='put':error()
  files[path.name]=raw
 def op(path,_):
  fd=40+len(fds);fds[fd]=[path,0,0];return fd
 def fs(fd):
  path,_,calls=fds[fd];fds[fd][2]+=1;s=path.lstat()
  if case=='oversize':s.st_size=65537
  if case=='fd_changed' and calls:s.st_mtime_ns=2
  return s
 def read(fd,size):
  path,offset,_=fds[fd];data=files[path.name][offset:offset+size];fds[fd][1]+=len(data);return data
 def write(fd,raw):
  nonlocal now
  if case=='emit':error()
  if case=='write':now+=3
  data=raw if case=='write' else raw[:512];wire.extend(data);return len(data)
 def blocking(fd,value):
  nonlocal now
  if case=='restore' and value:error()
  if case=='late_restore' and value:now+=3
 def alive(pid,birth):
  if case=='probe' and pid==3:error()
  return True
 def pidfd(pid,_):
  if case=='acquire' and pid==3:error()
  return pid+100
 def stop(code):raise Exit(code)
 try:
  outer=next(x for x in ast.parse(n['text']).body if isinstance(x,ast.FunctionDef) and x.name=='outer')
  tail=outer.body[-2:];assert isinstance(tail[0],ast.Try) and isinstance(tail[1],ast.Return)
  tail[0].body=ast.parse("if trigger:raise ValueError('trigger')").body
  outer.name='probe';outer.body=ast.parse("failure=initial_failure;terminal=dict(exit=0,native_exit=0,cleanup_complete=True);started=closed=False;fds=[11,22];release_errors=[]").body+tail
  run([outer])
  n.update(ROOT=P('root'),HERE=P(base),RAM=P(base+'/ram'),ATTEMPT=(1,2),INVOCATION=(100,1000),put=put,time=S(monotonic=clock),fcntl=S(LOCK_UN=8,flock=unlock),alive=alive)
  n['os']=S(O_RDONLY=0,O_NOFOLLOW=1,O_NONBLOCK=2,open=op,read=read,fstat=fs,close=close,statvfs=lambda _:S(f_bavail=0 if case=='floor' else (n['FLOOR']+n['PEER']+32768)//4096 if case=='proposed' else 10**9,f_frsize=4096,f_bsize=4096),getppid=lambda:101,pidfd_open=pidfd,get_blocking=lambda _:True,set_blocking=blocking,write=write,_exit=stop)
  n['select']=S(POLLIN=1,POLLOUT=2,poll=Poll)
  n['signal']=S(SIGTERM=15,SIGKILL=9,pidfd_send_signal=lambda fd,sig:events.append(('signal',fd,sig)))
  for case in (*json.loads(n['frozen'])['lifecycle_cases'],'late_restore'):
   events.clear();files.clear();wire.clear();fds.clear();now=0
   n.update(ATTEMPT=None if case=='unowned' else (1,2),trigger=case=='primary',initial_failure={'message':'first'} if case=='primary' else None)
   result=n['probe']()
   assert result==(0 if case=='normal' else 1),case
   assert [x for x in events if x[1] in (11,22)]==[('unlock',22),('close',22),('unlock',11),('close',11)]
   for raw in files.values():assert json.loads(raw)['authoritative_success'] is False
   if case in ('unowned','changed','floor','proposed','durable','put'):assert not files,case
   if case=='primary':assert json.loads(wire)['terminal']['supervision_error']['message']=='first'
   if case=='poll':assert not wire
   if case in ('write','late_restore'):assert json.loads(wire)['terminal']['exit']==0 and result==1
  case='normal';files.clear();assert n['allocated_total']()==4*4096
  for case in ('unowned','normal'):
   files.clear();wire.clear();n['ATTEMPT']=None if case=='unowned' else (1,2);n['outer']=error;n['sys']=S(argv=['fake'])
   try:run([n['entry']])
   except Exit as e:assert e.args==(1,)
   else:raise AssertionError('entry failure')
   assert bool(files)==(case=='normal')
  g=dict(child_pid=3,child_start_time_ticks=30,guardian_pid=4,guardian_start_time_ticks=40)
  gg=dict(root_pid=3,root_start=30,guardian_pid=4,supervisor_pid=100,supervisor_start=1000)
  n['ATTEMPT']=(1,2)
  for key in ('valid',*gg):
   case='normal';bad=dict(gg)
   if key!='valid':bad[key]=None
   files.clear();fds.clear()
   for leaf,value in [('guard.json',g),('guard-guardian.json',bad)]:files[base+'/'+leaf]=json.dumps(value).encode()
   try:n['joined_guards']()
   except (ValueError,TypeError):assert key!='valid'
   else:assert key=='valid'
  for case in ('probe','acquire','pidclose','oversize','fd_changed','report_close'):
   events.clear();fds.clear()
   files[base+'/guard-guardian.json']=json.dumps(gg).encode()
   result=n['finite_close']({'message':'first'})
   assert result['exit']==1 and result['native_remaining'] is None
   if case in ('probe','acquire','pidclose'):assert ('close',104) in events
   else:assert not any(x[0]=='signal' for x in events)
 finally:n.clear();n.update(saved)
if sys.argv[1:]==['--lifecycle-tests']:
 lifecycle_tests(globals());raise SystemExit(0)
exec(compile(ast.Module(body=[entry],type_ignores=[]),str(BASE)+'#hello-entry','exec'),globals())
