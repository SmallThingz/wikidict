# Consolidated Qt operator fault controls. PREPARED/UNRUN.
# Subject functions are extracted from operator; no target module import, real process, signal or filesystem.
import ast,base64,copy,gzip,hashlib,io,json,stat,sys,traceback,types,zlib
from pathlib import Path
from unittest.mock import patch
tree=ast.parse(operator)
wanted={'dump','sig','bounded_error','primary_record','guarded_primary_data','primary_event',
 'operation_deadline','lifecycle_check','lifecycle_set','lifecycle_closing','bounded_wait',
 'release_owned_locks','bounded_terminal_notice','finalize_controller','controller','validate_profile',
 'UnstartedRefusal','safe_diagnostic','closing_space','actual_retention','write','closure_verdict',
 'launched_python','source_helpers','guarded','guardian_entry','owned_capture','run_owned_guard'}
selected=[n for n in tree.body if isinstance(n,(ast.FunctionDef,ast.ClassDef)) and n.name in wanted]
compiled=compile(ast.Module(body=selected,type_ignores=[]),'<consolidated-mocked-subject>','exec')
checks=[]
class Clock:
 def __init__(self):self.t=0.
 def monotonic(self):return self.t
 def sleep(self,n):self.t+=max(0.,n)
 def time(self):return self.t+1000.
def signal_mock():
 return types.SimpleNamespace(SIG_BLOCK=0,SIG_SETMASK=2,SIGALRM=14,SIGINT=2,SIGTERM=15,
  SIGCHLD=17,SIG_DFL=0,ITIMER_REAL=0,pthread_sigmask=lambda *a:set(),
  getsignal=lambda *a:0,signal=lambda *a:None,setitimer=lambda *a:None)
def fresh():
 clock=Clock()
 ns=dict(json=json,hashlib=hashlib,base64=base64,Path=Path,stat=stat,io=io,traceback=traceback,
  sys=types.SimpleNamespace(flags=types.SimpleNamespace(optimize=0,isolated=1,no_site=1),dont_write_bytecode=True,executable='/mock-python'),
  signal=signal_mock(),time=clock,threading=types.SimpleNamespace(active_count=lambda:1),
  IS_CONTROLLER=False,CLOSING_STOP=None,INTERRUPTED=None,POST_RELEASE=False,H=None,CAPTURE_STATUS=None,
  OUT=Path('/owned'),R=Path('/workspace/wikidict'),
  os=types.SimpleNamespace(environ={'OHM_BRIDGE_LIFECYCLE_DEADLINE':'100','OHM_BRIDGE_HARD_END':'130'}))
 exec(compiled,ns)
 return ns,clock
# Actual primary writer: first read/write/fsync error survives both FD-cleanup errors.
for failed in ('pread','pwrite','fsync','readback'):
 ns,clock=fresh();events=[];first=OSError('primary '+failed);unlock_error=OSError('unlock');close_error=OSError('close')
 data=[json.dumps({'passed':True,'error':None}).encode().ljust(4096,b' ')];reads=[0]
 def open_fd(*a):events.append('open');return 41
 def fstat(fd):return types.SimpleNamespace(st_mode=stat.S_IFREG|0o600,st_nlink=1,st_size=4096,st_dev=27,st_ino=7)
 def pread(fd,n,at):
  reads[0]+=1;events.append('pread')
  if failed=='pread' or (failed=='readback' and reads[0]>1):raise first
  return data[0]
 def pwrite(fd,b,at):
  events.append('pwrite')
  if failed=='pwrite':raise first
  data[0]=b;return len(b)
 def fsync(fd):
  events.append('fsync')
  if failed=='fsync':raise first
 def flock(fd,mode):
  events.append('unlock' if mode==8 else 'lock')
  if mode==8:raise unlock_error
 def close(fd):events.append('close');raise close_error
 ns.update(os=types.SimpleNamespace(environ=ns['os'].environ,O_RDWR=2,O_NOFOLLOW=131072,open=open_fd,fstat=fstat,pread=pread,pwrite=pwrite,fsync=fsync,close=close),
  fcntl=types.SimpleNamespace(LOCK_EX=2,LOCK_NB=4,LOCK_UN=8,flock=flock),H={'primary':{'dev':27,'ino':7}},
  actual_retention=lambda:4096,closing_space=lambda *a:None)
 try:ns['primary_event']('worker_failure',{},[],OSError('worker'));raise AssertionError('expected first error')
 except OSError as caught:
  assert caught is first and [e['type'] for e in caught.primary_cleanup_errors]==['OSError','OSError']
 assert events[-2:]==['unlock','close']
checks.append('actual_primary_first_error_survives_unlock_and_close_failures')
# Actual release helper attempts every descriptor even when error formatting is broken.
for bad_unlock,bad_close in ((None,None),(21,None),(None,21),(21,21),(21,20)):
 ns,clock=fresh();events=[]
 class BadMessage(Exception):
  def __str__(self):raise ValueError('formatter')
 def unlock(fd,mode):
  events.append(('unlock',fd))
  if fd==bad_unlock:raise BadMessage()
 def close(fd):
  events.append(('close',fd))
  if fd==bad_close:raise OSError('close')
 ns.update(fcntl=types.SimpleNamespace(LOCK_UN=8,flock=unlock),os=types.SimpleNamespace(close=close))
 returned=ns['release_owned_locks']([20,21],[{'acquired':True},{'acquired':True}])
 assert events==[('unlock',21),('close',21),('unlock',20),('close',20)]
 assert returned['complete']==(bad_unlock is None and bad_close is None)
checks.append('actual_all_fd_release_with_double_fault')
# Execute the actual controller's acquisition exception paths and actual finalizer.
class UncreatedRoot:
 def __init__(self):
  self.parent=types.SimpleNamespace(resolve=lambda strict=True:Path('/workspace/wikidict/.tmp'))
 def exists(self):return False
for fault in ('second-acquire','second-open','queue-timeout','queue-timeout-plus-close'):
 ns,clock=fresh();events=[];saved=[];opened=[0];acquire_error=OSError('acquisition fixture')
 profile={
  'address_space':8589934592,'artifact_cap':0,'cpu':1,'disk_floor':536870912,'evidence_limit':24576,
  'inclusive_cap':4980736,'metadata_and_closing':61440,'peer':19005440,'prep_ram':67108864,
  'prior_allocated':4890624,'pss':2952790016,'queue':3600,'required_disk':556032000,
  'required_memory':3690987520,'reserve':536870912,'root_cap':86016,'tasks':64,'tmpfs':134217728,
  'wall':1200,'unused_disk_headroom':69632,
  'file_caps':{'control.json.gz':12288,'run.py':4096,'admission.json':4096,'primary.json':4096,
   'guard.json':4096,'guard-guardian.json':4096,'guard-guardian.log':4096,'guard.json.part':4096,
   'guard-guardian.json.part':4096,'original.log':4096,'FULL.json':4096,'evidence.tar.xz':24576}}
 plan={'operator_pin':ns['sig'](b'op'),'scope':{},'lock':{'path':'/full','dev':27,'ino':1},
  'build_lock':{'path':'/build','dev':27,'ino':2}}
 def open_fd(path,flags):
  opened[0]+=1
  if fault=='second-open' and opened[0]==2:raise acquire_error
  fd=19+opened[0];events.append(('open',fd));return fd
 def fstat(fd):return types.SimpleNamespace(st_mode=stat.S_IFREG|0o600,st_dev=27,st_ino=fd-19)
 def flock(fd,mode):
  events.append(('unlock' if mode==8 else 'acquire',fd))
  if mode!=8 and fd==21:
   if fault.startswith('queue-timeout'):clock.t=3600.;raise BlockingIOError()
   raise acquire_error
 def close_fd(fd):
  events.append(('close',fd))
  if fault=='queue-timeout-plus-close' and fd==21:raise OSError('close fixture')
 def notice(value,deadline):
  events.append(('notice',value['state']));return {'complete':True,'bytes':1,'sha256':'0'*64}
 ns.update(P=plan,F=profile,OUT=UncreatedRoot(),RUNNER=b'runner',
  TRUST={'runner':ns['sig'](b'runner'),'control':ns['sig'](b'control')},
  inputs=lambda:None,source_files=lambda:None,prior=lambda:4890624,bounded_terminal_notice=notice,
  os=types.SimpleNamespace(environ={},O_RDONLY=0,O_NOFOLLOW=131072,open=open_fd,fstat=fstat,close=close_fd),
  fcntl=types.SimpleNamespace(LOCK_EX=2,LOCK_NB=4,LOCK_UN=8,flock=flock))
 actual_finalizer=ns['finalize_controller']
 def capture_finalizer(result,admitted,fds,locks):
  code=actual_finalizer(result,admitted,fds,locks);saved.append(copy.deepcopy(result));return code
 ns['finalize_controller']=capture_finalizer
 status=ns['controller'](b'op',b'control')
 assert saved and saved[0]['native_activity']=={'status':'not_started'}
 assert saved[0]['queue_observation']['acquired']==1
 assert [fd for action,fd in events if action=='close']==([20] if fault=='second-open' else [21,20])
 assert not saved[0]['passed']
 if fault in ('second-acquire','second-open'):
  assert saved[0]['error']['message_sha256']==hashlib.sha256(str(acquire_error).encode()).hexdigest() and status==1
 elif fault=='queue-timeout':assert status==75
 else:assert status==1 and not saved[0]['lock_return']['complete']
checks.append('actual_queue_controller_unwinds_all_opened_fds_and_preserves_refusal')
# Execute actual finalizer success and release/stdout/FULL double-fault paths.
for fault in ('normal','unlock','close','stdout','full','stdout-plus-primary'):
 ns,clock=fresh();events=[];receipts=[];primary_calls=[]
 ns.update(IS_CONTROLLER=True,H={'primary':{'dev':27,'ino':7}},CAPTURE_STATUS=None,
  F={'root_cap':86016,'inclusive_cap':4980736},prior=lambda:4890624,durable_allocated=lambda:8192)
 def unlock(fd,mode):
  events.append(('unlock',fd))
  if fault=='unlock' and fd==21:raise OSError('unlock fixture')
 def close_fd(fd):
  events.append(('close',fd))
  if fault=='close' and fd==21:raise OSError('close fixture')
 def primary(state,result,stages,error=None):
  primary_calls.append((state,copy.deepcopy(result),error))
  if fault=='stdout-plus-primary' and state=='closure_refusal':raise OSError('primary fixture')
 def notice(value,deadline):
  events.append(('notice',value))
  if fault.startswith('stdout'):raise BrokenPipeError('stdout fixture')
  return {'complete':True,'bytes':1,'sha256':'0'*64}
 def write(name,b):
  events.append(('write',name));receipts.append(json.loads(b))
  if fault=='full':raise OSError('FULL fixture')
 ns.update(fcntl=types.SimpleNamespace(LOCK_UN=8,flock=unlock),
  os=types.SimpleNamespace(environ={'OHM_BRIDGE_HARD_END':'130','OHM_BRIDGE_LIFECYCLE_DEADLINE':'100'},close=close_fd),
  primary_event=primary,bounded_terminal_notice=notice,write=write)
 result={'passed':True,'true_reap':True,'descendant_closure':{'confirmed':True},'queue_observation':{'started':0.}}
 status=ns['finalize_controller'](result,True,[20,21],[{'acquired':True},{'acquired':True}])
 assert events[:4]==[('unlock',21),('close',21),('unlock',20),('close',20)]
 assert events[4][0]=='notice' and events[5]==('write','FULL.json')
 assert events[4][1]['qualification_final'] is False
 assert status==(0 if fault=='normal' else 1)
 assert result['passed']==(fault=='normal')
 if fault in ('unlock','close','stdout','stdout-plus-primary'):assert receipts[0]['passed'] is False
 if fault=='full':assert result['closing_failed'] and any(x[0]=='closure_refusal' for x in primary_calls)
 if fault=='stdout-plus-primary':
  assert result['error']['type']=='BrokenPipeError' and result['primary_write_error']['type']=='OSError'
checks.append('actual_finalizer_orders_release_notice_receipt_and_keeps_double_faults_sticky')

# Actual worker nested functions and exact finally suite, with all I/O mocked.
worker_node=next(n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='worker_inner')
nested={n.name:n for n in worker_node.body if isinstance(n,ast.FunctionDef)}
worker_try=next(n for n in worker_node.body if isinstance(n,ast.Try) and n.finalbody)
finally_node=ast.FunctionDef(name='actual_worker_finally',args=ast.arguments(posonlyargs=[],args=[],kwonlyargs=[],kw_defaults=[],defaults=[]),
 body=copy.deepcopy(worker_try.finalbody),decorator_list=[],returns=None,type_comment=None,type_params=[])
finally_code=compile(ast.fix_missing_locations(ast.Module(body=[finally_node],type_ignores=[])),'<actual-worker-finally>','exec')
nested_code=compile(ast.Module(body=[nested['emit'],nested['failure']],type_ignores=[]),'<actual-worker-diagnostics>','exec')
class RamPath:
 def __init__(self,name='ram'):self.name=name
 def __truediv__(self,name):return RamPath(self.name+'/'+str(name))
 def __str__(self):return self.name
 def write_bytes(self,b):events.append(('detail',self.name));files[self.name]=b;return len(b)
 def read_bytes(self):return files.get(self.name,b'')
 def glob(self,pattern):return []
 def exists(self):return False
class EmptyTar:
 def __enter__(self):events.append(('archive-open',None));return self
 def __exit__(self,*a):return False
 def getnames(self):return []
for fault in ('source-posts','observer-join','posts-and-archive'):
 ns,clock=fresh();events=[];files={};primary_calls=[]
 result={'passed':True};stages=[]
 def primary(*args):
  primary_calls.append(args);raise OSError('primary write fixture')
 def stdout(*args):events.append(('stdout-failed',None));raise BrokenPipeError('diagnostic fixture')
 def inputs():
  if fault!='observer-join':raise OSError('source posts fixture')
 def join(timeout):
  events.append(('join',timeout))
  if fault=='observer-join':raise OSError('join fixture')
 def evidence_write(name,b):
  events.append(('evidence-write',name))
  if fault=='posts-and-archive':raise OSError('archive fixture')
  files['evidence']=b
 ns.update(result=result,stages=stages,P={'source_posts':{}},F={'tmpfs':134217728,'evidence_limit':24576},
  tree=RamPath('tree'),ram=RamPath(),used={},elves={},mapped={},observer_errors=[],
  inputs=inputs,verify=lambda r:RamPath('evidence'),pin=lambda p:{'path':'evidence','bytes':0,'sha256':hashlib.sha256(b'').hexdigest()},
  measure=lambda:events.append(('measure',None)),stop=types.SimpleNamespace(set=lambda:events.append(('stop',None))),
  observer=types.SimpleNamespace(join=join,is_alive=lambda:False),fs={'phase':'fixture','peak_used':1,'samples':1,'phases':{}},
  primary_event=primary,bounded_terminal_notice=stdout,write=evidence_write,
  tarfile=types.SimpleNamespace(open=lambda **kw:EmptyTar()))
 exec(nested_code,ns);exec(finally_code,ns)
 ns['actual_worker_finally']()
 kinds=[x[0] for x in events]
 assert kinds.index('stop')<kinds.index('join')<kinds.index('evidence-write')
 assert 'stdout-failed' in kinds and len(primary_calls)>=2 and result['passed'] is False
 assert result['error']['phase']==('filesystem-observer-join' if fault=='observer-join' else 'source-runtime-posts')
 assert 'diagnostic_error' in result and 'primary_write_error' in result
checks.append('actual_worker_finally_continues_after_primary_stdout_and_join_faults')
# Actual run() latches returned status before a failing log context exit.
ns,clock=fresh();events=[];files={};close_error=OSError('log close fixture')
class Mutex:
 def __enter__(self):return self
 def __exit__(self,*a):return False
class Log:
 def __enter__(self):return self
 def __exit__(self,*a):raise close_error
class LogPath(RamPath):
 def __truediv__(self,name):return LogPath(self.name+'/'+str(name))
 def open(self,mode):return Log()
result={'native_activity':{'attempted_commands':0,'observed_reaps':0,'completion_unknown':False}}
stages=[]
def emit(state,error=None,phase=None):
 events.append((state,copy.deepcopy(stages)));return True
ns.update(tree=LogPath('tree'),ram=LogPath(),mutex=Mutex(),fs={'phase':'setup'},
 result=result,stages=stages,env={},measure=lambda:None,emit=emit,safe_diagnostic=lambda *a:True,
 subprocess=types.SimpleNamespace(run=lambda *a,**kw:types.SimpleNamespace(returncode=7)))
exec(compile(ast.Module(body=[nested['run']],type_ignores=[]),'<actual-worker-run>','exec'),ns)
try:ns['run']('fixture',['mock-compiler']);raise AssertionError('expected close failure')
except OSError as e:assert e is close_error
assert stages[0]['exit']==7 and result['native_activity']['observed_reaps']==1
assert result['native_activity']['completion_unknown'] is False
assert any(state=='phase_reaped' and rows[0]['exit']==7 for state,rows in events)
checks.append('actual_worker_observed_status_precedes_log_close_failure')
# Actual closing write checks fresh floor before allocation and actual blocks afterward.
class Artifact:
 def __init__(self,name,owner):self.name=name;self.parent=owner
 def exists(self):return self.name!='FULL.json'
 def is_symlink(self):return False
 def open(self,mode):events.append('open-artifact');return OutputArtifact()
 def read_bytes(self):return artifact_bytes[0]
class ArtifactRoot:
 def __truediv__(self,name):return Artifact(name,self)
class OutputArtifact:
 def write(self,b):artifact_bytes[0]=b;return len(b)
 def flush(self):return None
 def fileno(self):return 44
 def close(self):events.append('close-artifact')
for fault in ('normal','floor-before','floor-after','actual-root','actual-inclusive'):
 ns,clock=fresh();events=[];artifact_bytes=[b''];space_calls=[0];alloc_calls=[0]
 def allocated():
  alloc_calls[0]+=1
  return 86016 if alloc_calls[0]>1 and fault in ('actual-root','actual-inclusive') else 8192
 def prior():
  return 4890624+(8192 if fault=='actual-inclusive' else 0)
 def space(path):
  space_calls[0]+=1
  free=555876352+8192
  if fault=='floor-before' or (fault=='floor-after' and space_calls[0]>1):free=555876351
  return types.SimpleNamespace(f_bavail=free,f_frsize=1)
 profile={'file_caps':{'FULL.json':4096},'root_cap':8192+4096,'inclusive_cap':4980736,
  'disk_floor':536870912,'peer':19005440}
 if fault=='actual-inclusive':profile['root_cap']=86016
 ns.update(OUT=ArtifactRoot(),POST_RELEASE=True,F=profile,durable_allocated=allocated,prior=prior,
  os=types.SimpleNamespace(environ={'OHM_BRIDGE_LIFECYCLE_DEADLINE':'100'},statvfs=space,fsync=lambda fd:None))
 try:
  ns['write']('FULL.json',b'{}')
  assert fault=='normal'
 except AssertionError:assert fault!='normal'
 if fault=='floor-before':assert 'open-artifact' not in events
 else:assert events==['open-artifact','close-artifact']
checks.append('actual_post_release_write_rechecks_floor_and_final_allocations')
# Actual terminal writer: bounded nonblocking writes and preserved double fault.
for case in ('normal','busy','broken','restore','both'):
 ns,clock=fresh();events=[];written=bytearray()
 def output(fd,b):
  events.append('write')
  if case=='busy':raise BlockingIOError()
  if case in ('broken','both'):raise BrokenPipeError('first stdout error')
  n=min(len(b),7);written.extend(b[:n]);return n
 def blocking(fd,value):
  events.append(('blocking',value))
  if value and case in ('restore','both'):raise OSError('restoration error')
 ns.update(os=types.SimpleNamespace(get_blocking=lambda fd:True,set_blocking=blocking,write=output),
  sys=types.SimpleNamespace(stdout=types.SimpleNamespace(fileno=lambda:1)))
 fake_select=types.SimpleNamespace(select=lambda r,w,x,t:clock.sleep(t))
 with patch.dict(sys.modules,{'select':fake_select}):
  try:
   value=ns['bounded_terminal_notice']({'state':'fixture'},.12)
   assert case=='normal' and value['bytes']==len(written)
  except (TimeoutError,OSError) as e:
   assert case!='normal'
   if case=='both':assert isinstance(e,BrokenPipeError) and e.terminal_restore_error['type']=='OSError'
 assert clock.t<=.12+1e-12 and events[0]==('blocking',False) and events[-1]==('blocking',True)
checks.append('actual_terminal_deadline_and_first_error_with_restore_failure')

# The actual launcher reader validates FD type/size before any read.
launcher_tree=ast.parse(launcher)
loader_nodes=[n for n in launcher_tree.body if isinstance(n,ast.FunctionDef)]
loader_code=compile(ast.Module(body=loader_nodes,type_ignores=[]),'<actual-bound-loader>','exec')
for fault in ('normal','oversize','fifo','changed','close-and-pin'):
 events=[];offset=[0];stats=[0];payload=b'abcd'
 def open_fd(path,flags):events.append('open');assert flags&2048;return 60
 def info(fd):
  stats[0]+=1
  return types.SimpleNamespace(st_mode=stat.S_IFIFO if fault=='fifo' else stat.S_IFREG,
   st_size=999 if fault=='oversize' else 4,st_dev=27,st_ino=2 if fault=='changed' and stats[0]>1 else 1,st_mtime_ns=1,st_ctime_ns=1)
 def read(fd,n):
  events.append(('read',n));assert n<=5
  b=payload[offset[0]:offset[0]+n];offset[0]+=len(b);return b
 def close(fd):
  events.append('close')
  if fault=='close-and-pin':raise OSError('close fixture')
 scope=dict(os=types.SimpleNamespace(O_RDONLY=0,O_NOFOLLOW=131072,O_NONBLOCK=2048,open=open_fd,fstat=info,read=read,close=close),
  stat=stat,hashlib=hashlib,json=json,gzip=gzip,base64=base64,io=io)
 exec(loader_code,scope)
 expected=[4,hashlib.sha256(payload if fault!='close-and-pin' else b'wxyz').hexdigest()]
 try:
  assert scope['read_exact']({'path':'/borrowed','pin':expected})==payload
  assert fault=='normal'
 except ValueError as e:
  assert fault!='normal'
  if fault=='close-and-pin':assert e.operand_close_error=='OSError'
 assert events[-1]=='close'
 if fault in ('oversize','fifo'):assert not any(isinstance(x,tuple) and x[0]=='read' for x in events)
checks.append('actual_borrowed_reader_bound_type_stability_pin_and_first_close_error')
# Actual two-fragment launcher, real in-memory DEFLATE, mocked descriptor I/O.
# Only a harmless STATUS fixture is executed after authentication; no target runner import.
assert [len(launcher.encode()),hashlib.sha256(launcher.encode()).hexdigest()]==[4582,'01b4ad7003352168507760a52bf9a4c3af88d2c0b23f5e86d825ba13494577b6']
def tf_pin(b):return [len(b),hashlib.sha256(b).hexdigest()]
def tf_dump(v):return json.dumps(v,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
def tf_frame(transport,runner):
 wire=tf_dump(transport)
 return len(wire).to_bytes(4,'little')+wire+len(runner).to_bytes(4,'little')+runner
def tf_deflate(raw,dictionary):
 encoder=zlib.compressobj(level=9,wbits=-15,zdict=dictionary)
 return encoder.compress(raw)+encoder.flush()
def tf_seal(f,raw=None,packed=None):
 if raw is not None:f['raw']=raw
 if packed is None:packed=tf_deflate(f['raw'],f['dictionary'])
 f['packed']=packed
 trust=f['trust'];trust['control']=tf_pin(packed);trust['bundle_raw']=tf_pin(f['raw'])
 parts=(packed[:12288],packed[12288:]);trust['fragments']=[tf_pin(p) for p in parts]
 for name,part in zip(('control.json.gz','run.py'),parts):f['files']['/owned/'+name]=part
 f['env']['OHM_BRIDGE_REVIEW_CONTROL']=base64.b64encode(packed).decode()
 return f
def tf_fixture(fragmented=False,decoded_size=None):
 base=("def fixture():\n return 'é', \"quoted\", '\\\\path'\n"*32).encode()
 borrowed=gzip.compress(base,mtime=0)
 ref={'path':'/borrowed/operator.py.gz','pin':tf_pin(borrowed)}
 runner=b'STATUS=0\n';loader='reviewed launcher fixture'
 logical={'borrowed_operator':copy.deepcopy(ref),'old_operator':tf_pin(base),
  'runner_pin':tf_pin(runner),'launcher_source':loader,'fixture_probe':base.decode(),
  'edits':[[0,tf_pin(b''),['begin']],[2,tf_pin(base[2:9]),['replacement']],
   [len(base),tf_pin(b''),[]]]}
 if fragmented or decoded_size is not None:logical['padding']=''
 def transport_from(value):
  value=copy.deepcopy(value)
  for edit in value['edits']:edit[1]=edit[1][0]
  return value
 transport=transport_from(logical)
 if fragmented:logical['padding']='x'*12400
 if decoded_size is not None:
  padding=decoded_size-len(tf_frame(transport,runner));assert padding>=0
  logical['padding']='x'*padding
 transport=transport_from(logical);raw=tf_frame(transport,runner)
 if decoded_size is not None:assert len(raw)==decoded_size
 dictionary=tf_dump(base.decode())[1:-1]
 trust={'root':'/owned','dictionary':copy.deepcopy(ref),'dictionary_raw':tf_pin(base),
  'runner':tf_pin(runner),'launcher':tf_pin(loader.encode()),'control_raw':tf_pin(tf_dump(logical))}
 f={'trust':trust,'base':base,'dictionary':dictionary,'runner':runner,'logical':logical,
  'transport':transport,'raw':raw,'files':{ref['path']:borrowed},'env':{}}
 if fragmented:
  # One final stored DEFLATE block gives a deterministic genuine second fragment.
  n=len(raw);assert 12288<n+5<=16384 and n<=65535
  packed=b'\x01'+n.to_bytes(2,'little')+(n^65535).to_bytes(2,'little')+raw
  return tf_seal(f,packed=packed)
 return tf_seal(f)
def tf_reframe(f,transport=None,runner=None,rebind_logical=False):
 if transport is not None:f['transport']=transport
 if runner is not None:f['wire_runner']=runner
 raw=tf_frame(f['transport'],f.get('wire_runner',f['runner']))
 if rebind_logical:
  logical=copy.deepcopy(f['transport'])
  for edit in logical['edits']:
   offset,length=edit[:2];edit[1]=tf_pin(f['base'][offset:offset+length])
  f['logical']=logical;f['trust']['control_raw']=tf_pin(tf_dump(logical))
 return tf_seal(f,raw=raw)
def tf_run(f,mode='--bootstrap',refusal=None,startup=None):
 trace={'opened':[],'reads':[],'closed':[],'decoder':[],'decoded':[],'executed':[]}
 descriptors={};next_fd=[70]
 def open_fd(path,flags):
  assert flags==131072|2048
  assert path in f['files']
  fd=next_fd[0];next_fd[0]+=1
  descriptors[fd]=[path,0];trace['opened'].append(path);return fd
 def info(fd):
  path,offset=descriptors[fd]
  return types.SimpleNamespace(st_mode=stat.S_IFREG|0o400,st_size=len(f['files'][path]),
   st_dev=27,st_ino=fd,st_mtime_ns=1,st_ctime_ns=1)
 def read(fd,n):
  path,offset=descriptors[fd]
  assert 0<n<=65536
  trace['reads'].append((path,n))
  b=f['files'][path][offset:offset+n];descriptors[fd][1]+=len(b);return b
 def close(fd):trace['closed'].append(descriptors.pop(fd)[0])
 class Decoder:
  def __init__(self,real):self.real=real
  def decompress(self,b,limit):
   assert limit==f['trust']['bundle_raw'][0]+1 and 1<=limit<=131073
   value=self.real.decompress(b,limit)
   trace['decoded'].append({'limit':limit,'bytes':len(value),'eof':self.real.eof,
    'unused':bool(self.real.unused_data),'tail':bool(self.real.unconsumed_tail)})
   return value
  def __getattr__(self,name):return getattr(self.real,name)
 def decoder(*a,**kw):
  assert a==(-15,) and kw=={'zdict':f['dictionary']}
  trace['decoder'].append('raw-deflate-with-exact-json-escaped-dictionary')
  return Decoder(zlib.decompressobj(*a,**kw))
 def execute(code,namespace):
  trace['executed'].append(copy.deepcopy(namespace['CONTROL']))
  assert namespace['RUNNER']==f['runner']
  assert namespace['COMPRESSED']==f['packed']
  assert namespace['MODE']==mode and namespace['TRUST']==f['trust']
  exec(code,namespace)
 flags=types.SimpleNamespace(optimize=0,isolated=1,no_site=1)
 fake_sys=types.SimpleNamespace(argv=['-c',json.dumps(f['trust']),mode],
  flags=flags,dont_write_bytecode=True)
 if startup=='optimized':flags.optimize=1
 if startup=='nonisolated':flags.isolated=0
 if startup=='site':flags.no_site=0
 if startup=='bytecode':fake_sys.dont_write_bytecode=False
 scope=dict(os=types.SimpleNamespace(environ=f['env'],O_RDONLY=0,O_NOFOLLOW=131072,O_NONBLOCK=2048,
  open=open_fd,fstat=info,read=read,close=close),sys=fake_sys,
  stat=stat,hashlib=hashlib,json=json,gzip=gzip,base64=base64,io=io,
  zlib=types.SimpleNamespace(decompressobj=decoder))
 exec(loader_code,scope);scope['exec']=execute
 caught=None;status=None
 try:status=scope['main']()
 except (ValueError,TypeError,IndexError,KeyError,OSError,EOFError,RuntimeError,zlib.error) as error:caught=error
 assert not descriptors and sorted(trace['opened'])==sorted(trace['closed'])
 if refusal is None:
  assert caught is None,(type(caught).__name__,str(caught))
  assert status==0 and trace['executed']==[f['logical']]
 else:
  assert caught is not None,'corrupt fixture reached success'
  if isinstance(refusal,str):assert refusal in str(caught),(refusal,str(caught))
  assert not trace['executed'],'runner executed before refusal'
 return trace

# Both startup routes consume the same authenticated bundle, including a real second fragment.
for fragmented in (False,True):
 for mode in ('--bootstrap','--worker'):
  f=tf_fixture(fragmented)
  assert 0<len(f['packed'])<=16384
  trace=tf_run(f,mode)
  assert len(trace['decoder'])==1 and trace['decoded'][0]['eof']
  assert not trace['decoded'][0]['unused'] and not trace['decoded'][0]['tail']
  assert trace['executed'][0]['edits']==f['logical']['edits']
  expected=['/borrowed/operator.py.gz']
  if mode!='--bootstrap':expected=['/owned/control.json.gz','/owned/run.py']+expected
  assert trace['opened']==expected
  if fragmented:assert 0<f['trust']['fragments'][1][0]<=4096
  else:assert f['trust']['fragments'][1][0]==0
f=tf_fixture()
try:without_dictionary=zlib.decompress(f['packed'],-15)
except zlib.error:pass
else:assert without_dictionary!=f['raw'],'fixture did not exercise preset dictionary references'
assert f['dictionary']!=f['base']
f=tf_fixture(decoded_size=131072);trace=tf_run(f)
assert trace['decoded'][0]['limit']==131073 and trace['decoded'][0]['bytes']==131072
for total in (12288,12289,16384):
 f=tf_fixture(decoded_size=total-5);n=len(f['raw'])
 tf_seal(f,packed=b'\x01'+n.to_bytes(2,'little')+(n^65535).to_bytes(2,'little')+f['raw'])
 assert f['trust']['control'][0]==total
 assert [p[0] for p in f['trust']['fragments']]==[min(total,12288),max(0,total-12288)]
 tf_run(f);tf_run(f,'--worker')
checks.append('actual_two_fragment_loader_routes_dictionary_preimage_derivation_and_decode_limit')

# Startup and charged storage bounds reject before descriptor reads or decoder construction.
for startup in ('optimized','nonisolated','site','bytecode'):
 trace=tf_run(tf_fixture(),refusal='isolated nonoptimized no-site -B required',startup=startup)
 assert not trace['opened'] and not trace['decoder']
for value in (0,-1,16385,True,1.5):
 f=tf_fixture();f['trust']['control'][0]=value
 trace=tf_run(f,refusal='bundle storage bound')
 assert not trace['opened'] and not trace['decoder']
for fault in ('one','three','first-cap','second-cap','sum','negative','boolean','shape'):
 f=tf_fixture(True);parts=f['trust']['fragments']
 if fault=='one':parts.pop()
 elif fault=='three':parts.append(tf_pin(b''))
 elif fault=='first-cap':parts[0][0]=12289;parts[1][0]=f['trust']['control'][0]-12289
 elif fault=='second-cap':parts[1][0]=4097;parts[0][0]=f['trust']['control'][0]-4097
 elif fault=='sum':parts[1][0]-=1
 elif fault=='negative':parts[0][0]=-1
 elif fault=='boolean':parts[1][0]=True
 else:parts[0]=[]
 trace=tf_run(f,refusal=True if fault=='shape' else 'fragment bounds')
 assert not trace['opened'] and not trace['decoder']
checks.append('actual_loader_startup_and_fragment_bounds_refuse_before_io')

# Outer transport and each physical fragment are independently authenticated.
for fault in ('base64-size','base64-invalid','bundle-digest','first-pin','second-pin','flipped-byte'):
 f=tf_fixture(True)
 if fault=='base64-size':f['env']['OHM_BRIDGE_REVIEW_CONTROL']+='A'
 elif fault=='base64-invalid':
  v=f['env']['OHM_BRIDGE_REVIEW_CONTROL'];f['env']['OHM_BRIDGE_REVIEW_CONTROL']='!'+v[1:]
 elif fault=='bundle-digest':f['trust']['control'][1]='0'*64
 elif fault=='first-pin':f['trust']['fragments'][0][1]='0'*64
 elif fault=='second-pin':f['trust']['fragments'][1][1]='0'*64
 else:
  b=f['packed'];f['env']['OHM_BRIDGE_REVIEW_CONTROL']=base64.b64encode(bytes([b[0]^1])+b[1:]).decode()
 trace=tf_run(f,refusal=True if fault=='base64-invalid' else 'transport size' if fault=='base64-size' else 'bundle transport pin')
 assert not trace['opened'] and not trace['decoder']
for name in ('control.json.gz','run.py'):
 for fault in ('corrupt','truncated','oversize'):
  f=tf_fixture(True);path='/owned/'+name;b=f['files'][path]
  if fault=='corrupt':f['files'][path]=bytes([b[0]^1])+b[1:]
  elif fault=='truncated':f['files'][path]=b[:-1]
  else:f['files'][path]=b+b'x'
  trace=tf_run(f,'--worker',refusal='operand changed/pin' if fault=='corrupt' else 'operand type/size')
  assert not trace['decoder'] and '/borrowed/operator.py.gz' not in trace['opened']
  if fault!='corrupt':assert not any(p==path for p,n in trace['reads'])
checks.append('actual_outer_bundle_and_both_fragment_corruption_refuse_before_decode')
# An authenticated, within-cap split at the wrong offset must still be refused.
for mode in ('--bootstrap','--worker'):
 f=tf_fixture(True);packed=f['packed'];whole_pin=copy.deepcopy(f['trust']['control'])
 parts=(packed[:12287],packed[12287:])
 assert len(parts[0])==12287 and 0<len(parts[1])<=4096
 f['trust']['fragments']=[tf_pin(part) for part in parts]
 for name,part in zip(('control.json.gz','run.py'),parts):f['files']['/owned/'+name]=part
 assert f['packed']==packed and f['trust']['control']==whole_pin
 assert b''.join(f['files']['/owned/'+name] for name in ('control.json.gz','run.py'))==packed
 trace=tf_run(f,mode,refusal='bundle transport pin')
 assert '/borrowed/operator.py.gz' not in trace['opened']
 assert not trace['decoder'] and not trace['executed']
 assert trace['opened']==([] if mode=='--bootstrap' else ['/owned/control.json.gz','/owned/run.py'])
checks.append('actual_authenticated_within_cap_wrong_fragment_split_refused_before_dictionary')

# Authenticate compressed and decoded dictionary bytes before using their escaped representation.
for value in (-1,True,131073):
 f=tf_fixture();f['trust']['dictionary']['pin'][0]=value
 trace=tf_run(f,refusal='operand bound')
 assert not trace['opened'] and not trace['decoder']
for fault in ('physical-corrupt','physical-oversize','raw-pin','decoded-bound','invalid-gzip'):
 f=tf_fixture();path=f['trust']['dictionary']['path'];b=f['files'][path]
 if fault=='physical-corrupt':f['files'][path]=bytes([b[0]^1])+b[1:]
 elif fault=='physical-oversize':f['files'][path]=b+b'x'
 elif fault=='raw-pin':f['trust']['dictionary_raw'][1]='0'*64
 elif fault=='decoded-bound':f['trust']['dictionary_raw'][0]=131073
 else:
  f['files'][path]=b'not gzip';f['trust']['dictionary']['pin']=tf_pin(f['files'][path])
 trace=tf_run(f,refusal=True)
 assert not trace['decoder']
 if fault=='physical-oversize':assert not trace['reads']
f=tf_fixture();tf_seal(f,packed=tf_deflate(f['raw'],f['base']))
tf_run(f,refusal=True)
for field in ('borrowed_operator','old_operator'):
 f=tf_fixture();t=copy.deepcopy(f['transport'])
 if field=='borrowed_operator':t[field]['path']='/different/base.py.gz'
 else:t[field][1]='0'*64
 tf_reframe(f,t)
 tf_run(f,refusal='dictionary binding')
checks.append('actual_dictionary_byte_pins_escaping_and_logical_binding_refusals')

# Real decoder must reject invalid streams, truncation, trailing members, and output overflow.
for fault in ('invalid','truncated','trailing','concatenated','decoded-overflow','raw-digest'):
 f=tf_fixture()
 if fault=='invalid':tf_seal(f,packed=b'\x07')
 elif fault=='truncated':tf_seal(f,packed=f['packed'][:-1])
 elif fault=='trailing':tf_seal(f,packed=f['packed']+b'\x00')
 elif fault=='concatenated':tf_seal(f,packed=f['packed']+f['packed'])
 elif fault=='decoded-overflow':f['trust']['bundle_raw'][0]=16
 else:f['trust']['bundle_raw'][1]='0'*64
 trace=tf_run(f,refusal=True if fault=='invalid' else 'bundle decode pin')
 assert len(trace['decoder'])==1
 if fault in ('trailing','concatenated'):assert trace['decoded'][0]['unused']
 if fault=='truncated':assert not trace['decoded'][0]['eof']
 if fault=='decoded-overflow':assert trace['decoded'][0]['bytes']<=17 and trace['decoded'][0]['tail']
f=tf_fixture();f['trust']['bundle_raw'][0]=0
trace=tf_run(f,refusal='bundle decode pin');assert trace['decoded'][0]['bytes']<=1
for value in (-1,True,1.5,131073):
 f=tf_fixture();f['trust']['bundle_raw'][0]=value
 trace=tf_run(f,refusal='bundle decode bound');assert not trace['decoder']
checks.append('actual_deflate_invalid_truncated_trailing_and_bounded_decode_refusals')

# Framing is checked even when the entire malformed frame has the declared digest.
for fault in ('empty','short','control-overrun','runner-length','decoded-trailing','json','utf8'):
 f=tf_fixture();raw=f['raw']
 if fault=='empty':raw=b''
 elif fault=='short':raw=b'1234567'
 elif fault=='control-overrun':raw=(2**32-1).to_bytes(4,'little')+raw[4:]
 elif fault=='runner-length':
  end=4+int.from_bytes(raw[:4],'little');raw=raw[:end]+(len(f['runner'])+1).to_bytes(4,'little')+raw[end+4:]
 elif fault=='decoded-trailing':raw+=b'x'
 else:
  wire=b'{' if fault=='json' else b'\xff'
  raw=len(wire).to_bytes(4,'little')+wire+len(f['runner']).to_bytes(4,'little')+f['runner']
 tf_seal(f,raw=raw)
 expected=True if fault in ('json','utf8') else 'bundle frame' if fault in ('empty','short') else 'bundle frame lengths'
 trace=tf_run(f,refusal=expected)
 assert trace['decoded'][0]['eof'] and not trace['decoded'][0]['unused'] and not trace['decoded'][0]['tail']
checks.append('actual_frame_lengths_json_and_utf8_refusals_with_matching_raw_pin')

# Derived edit pins accept boundary intervals and reject malformed or out-of-base operands.
for fault in ('not-list','too-many','shape','old-pin-form','offset-bool','length-bool',
 'negative-offset','negative-length','fraction','past-end'):
 f=tf_fixture();t=copy.deepcopy(f['transport'])
 if fault=='not-list':t['edits']={}
 elif fault=='too-many':t['edits']=[[0,0,[]] for unused in range(129)]
 elif fault=='shape':t['edits']=[[0,0]]
 elif fault=='old-pin-form':t['edits'][0][1]=tf_pin(b'')
 elif fault=='offset-bool':t['edits'][0][0]=True
 elif fault=='length-bool':t['edits'][0][1]=False
 elif fault=='negative-offset':t['edits'][0][0]=-1
 elif fault=='negative-length':t['edits'][0][1]=-1
 elif fault=='fraction':t['edits'][0][0]=0.5
 else:t['edits']=[[len(f['base']),1,[]]]
 tf_reframe(f,t)
 expected='edit count' if fault in ('not-list','too-many') else 'edit shape' if fault=='shape' else 'derived preimage bound'
 tf_run(f,refusal=expected)
f=tf_fixture();t=copy.deepcopy(f['transport']);t['edits']=[[len(f['base']),0,[]] for unused in range(128)]
tf_reframe(f,t,rebind_logical=True);tf_run(f)
checks.append('actual_edit_count_shape_types_and_derived_preimage_bounds')

# Correct outer and frame pins cannot substitute altered logical control or consumed code.
for fault in ('logical-pin','logical-content','runner','runner-declaration','launcher'):
 f=tf_fixture()
 if fault=='logical-pin':f['trust']['control_raw'][1]='0'*64
 elif fault=='logical-content':
  t=copy.deepcopy(f['transport']);t['fixture_probe']+='changed';tf_reframe(f,t)
 elif fault=='runner':tf_reframe(f,runner=b'STATUS=1\n')
 else:
  t=copy.deepcopy(f['transport'])
  if fault=='runner-declaration':t['runner_pin']=tf_pin(b'STATUS=1\n')
  else:t['launcher_source']+='changed'
  tf_reframe(f,t,rebind_logical=True)
 tf_run(f,refusal='consumed loader binding' if fault in ('runner-declaration','launcher') else 'logical control/runner pin')
checks.append('actual_logical_control_runner_and_launcher_binding_refuse_before_execution')
# Exact source consumption replaces cached helper modules before dependent imports.
ns,clock=fresh();reads=[]
bodies={'build_disk_limits':b"TOKEN='disk'\n",
 'build_resource_limits':b"from build_disk_limits import TOKEN\nTOKEN+=':guard'\n",
 'build_watchdog_guardian':b"from build_resource_limits import TOKEN\nTOKEN+=':guardian'\n"}
refs=[{'path':'/controls/'+name+'.py','bytes':len(raw),'sha256':hashlib.sha256(raw).hexdigest()} for name,raw in bodies.items()]
def read_source(ref):
 name=Path(ref['path']).stem;raw=bodies[name];reads.append(name)
 assert ref['pin']==[len(raw),hashlib.sha256(raw).hexdigest()];return raw
ns.update(P={'helpers':refs},READ_EXACT=read_source,
 sys=types.SimpleNamespace(flags=types.SimpleNamespace(optimize=0,isolated=1,no_site=1),dont_write_bytecode=True,modules=sys.modules))
with patch.dict(sys.modules,{name:types.SimpleNamespace(TOKEN='wrong cached helper') for name in bodies}):
 modules=ns['source_helpers']()
 assert modules['build_watchdog_guardian'].TOKEN=='disk:guard:guardian'
 assert reads==list(bodies)
checks.append('actual_helper_loader_consumes_verified_source_not_cached_helpers')
# Actual guarded() replaces only the provider's exact guardian launch route.
ns,clock=fresh();calls=[];limits=types.SimpleNamespace();guardian=types.SimpleNamespace(__file__='/controls/build_watchdog_guardian.py')
def popen(argv,*a,**kw):calls.append((argv,kw));return object()
def supervise(**kw):
 assert kw['argv']==ns['launched_python']('--stage')[1:]
 limits.subprocess.Popen(['/mock-python','-B',guardian.__file__,'--supervisor-pid','9'],pass_fds=(3,4))
 return 0
limits.supervise_watchdog=supervise
current=[(-1,-1)]
resource_fake=types.SimpleNamespace(RLIMIT_FSIZE=1,RLIM_INFINITY=-1,getrlimit=lambda n:current[0],setrlimit=lambda n,v:current.__setitem__(0,v))
ns.update(P={},F={'wall':1200,'pss':2952790016,'tasks':64,'cpu':1,'address_space':8589934592,'disk_floor':536870912},
 LAUNCHER='bound launcher',TRUST={'root':'/owned'},source_helpers=lambda:{'build_resource_limits':limits,'build_watchdog_guardian':guardian},
 subprocess=types.SimpleNamespace(Popen=popen),sys=types.SimpleNamespace(executable='/mock-python'))
with patch.dict(sys.modules,{'resource':resource_fake}):assert ns['guarded']()==0
assert calls[0][0]==ns['launched_python']('--guardian','--supervisor-pid','9') and calls[0][1]['pass_fds']==(3,4)
checks.append('actual_provider_guardian_route_uses_authenticated_isolated_runner')
# Normalized primary invariants survive JSON roundtrips and saturated secondary slots.
ns,clock=fresh()
earlier={'type':'DurableWorkerError'};error=OSError('controller');pending=ns['bounded_error'](error,'controller')
data={'pending_controller_error':pending,'observed_guarded_exit':-15,'phase':'controller','passed':True}
for sig_type in (list,tuple):
 real_sig=ns['sig'];ns['sig']=lambda b,kind=sig_type:kind([len(b),hashlib.sha256(b).hexdigest()])
 record={'passed':True,'error':earlier,'finalization_errors':[{'type':'One'},{'type':'Two'}],'additional_finalization_errors':2}
 for unused in range(3):
  record=json.loads(ns['primary_record'](record,'closure_refusal',data,[],error))
  assert record['error']==earlier and record['passed'] is False and record['observed_guarded_exit']==-15
  assert record['additional_finalization_errors']==3
  assert isinstance(record['pending_controller_error_overflow'],list)
 ns['sig']=real_sig
record=json.loads(ns['primary_record']({'passed':True,'error':None},'guarded_reaped',data,[]))
assert record['error']==pending and record['passed'] is False
record=json.loads(ns['primary_record']({'passed':True,'error':None},'closed',{'passed':True,'observed_guarded_exit':0},[]))
assert record['passed'] is True and record.get('error') is None
checks.append('primary_first_error_status_and_json_stable_secondary_dedup')
# Guardian-only terminal evidence is diagnostic, with reason/remaining consistency.
g={'cleanup_complete':False,'guardian_pid':101,'guardian_start_time_ticks':11,'child_pid':102,'child_start_time_ticks':12}
d={'supervisor_pid':100,'supervisor_start':10,'guardian_pid':101,'root_pid':102,'root_start':12,
 'status':'owned_session_gone','reason':'supervisor_lost','tracked_processes':1}
answer=ns['closure_verdict'](True,g,d,100,10,True)
assert not answer['confirmed'] and answer['live_absence_confirmed']
for change in ({'remaining':{'102':12}},{'reason':'invalid fixture'},{'tracked_processes':True}):
 answer=ns['closure_verdict'](True,g,{**d,**change},100,10,True)
 assert not answer['confirmed'] and not answer.get('live_absence_confirmed',False)
assert ns['closure_verdict'](True,{'cleanup_complete':True,'child_exit_status':0,'guardian_exit_status':0},{},100,10,False)['confirmed']
checks.append('guardian_live_absence_never_substitutes_descendant_reap')
# Closing-entry timer failure cannot bypass actual returned-handle cleanup.
class ClosingTimeout(Exception):pass
for subject in ('run_owned_guard','owned_capture'):
 ns,clock=fresh();events=[];primary_calls=[];original=OSError('original source/read fixture')
 closing_error=OSError('setitimer closing fixture')
 class Stream:
  def __init__(self,name,fd):self.name=name;self.fd=fd
  def fileno(self):return self.fd
  def close(self):events.append(self.name+'-close')
 class Child:
  pid=123
  def __init__(self):
   self.stdin=Stream('stdin',89);self.stdout=Stream('stdout',90);self.waits=0
  def poll(self):events.append('poll');return None
  def terminate(self):events.append('TERM')
  def kill(self):events.append('KILL')
  def wait(self,timeout):
   events.append(('wait',timeout));self.waits+=1
   assert 0<=timeout<=(30. if subject=='run_owned_guard' else 3.)
   if self.waits==1:clock.sleep(timeout);raise ClosingTimeout()
   return -9
 child=Child()
 class Selector:
  def register(self,*a):events.append('register')
  def select(self,t):return [(types.SimpleNamespace(fd=90,data='out'),1)]
  def close(self):events.append('selector-close')
 def read(fd,n):events.append('read');raise original
 def timer(*a):events.append('closing-timer');raise closing_error
 def primary(state,data,stages,error=None):
  primary_calls.append((state,copy.deepcopy(data),error))
 ns['signal'].setitimer=timer
 ns.update(IS_CONTROLLER=True,ENV={},born=lambda pid:55,launched_python=lambda mode:['mock-python',mode],
  os=types.SimpleNamespace(environ={'OHM_BRIDGE_LIFECYCLE_DEADLINE':'100','OHM_BRIDGE_HARD_END':'130'},
   set_blocking=lambda *a:None,read=read),
  subprocess=types.SimpleNamespace(Popen=lambda *a,**kw:child,PIPE=-1,STDOUT=-2,TimeoutExpired=ClosingTimeout),
  primary_event=primary,read_owned_closure=lambda result,deadline:{'confirmed':bool(result['true_reap']),'basis':'mock maintained closure'})
 with patch.dict(sys.modules,{'selectors':types.SimpleNamespace(DefaultSelector=Selector,EVENT_READ=1,EVENT_WRITE=2)}):
  if subject=='run_owned_guard':
   result={};ns[subject](result)
   assert result['true_reap'] and result['exit']==-9
   assert result['runner_error']['message_sha256']==hashlib.sha256(str(original).encode()).hexdigest()
   assert any(error is closing_error for state,data,error in primary_calls)
   assert all(data['pending_controller_error']['message_sha256']==hashlib.sha256(str(original).encode()).hexdigest()
    for state,data,error in primary_calls)
  else:
   try:ns[subject](['mock-git'],b'',32);raise AssertionError('expected original read failure')
   except OSError as caught:
    assert caught is original and caught.owned_capture_status['reaped']
    assert caught.owned_capture_status['cleanup_errors'][0]['message_sha256']==hashlib.sha256(str(closing_error).encode()).hexdigest()
   assert 'stdin-close' in events
 assert events.index('closing-timer')<events.index('TERM')<events.index('KILL')
 assert child.waits==2 and 'selector-close' in events and 'stdout-close' in events
 assert clock.t<=(30. if subject=='run_owned_guard' else 3.)
checks.append('actual_guard_and_capture_timer_entry_failure_preserves_first_error_and_cleanup')
# Successful final stdout write that crosses the deadline is still terminal failure.
ns,clock=fresh();events=[];escaped=bytearray();receipts=[]
def unlock(fd,mode):events.append(('unlock',fd))
def close_fd(fd):events.append(('close',fd))
def output(fd,b):
 events.append(('stdout',len(b)));escaped.extend(b);clock.t=2.01;return len(b)
def write_receipt(name,b):events.append(('receipt',name));receipts.append(json.loads(b))
ns.update(IS_CONTROLLER=True,H={'primary':{'dev':27,'ino':7}},CAPTURE_STATUS=None,
 F={'root_cap':86016,'inclusive_cap':4980736},prior=lambda:4890624,durable_allocated=lambda:8192,
 fcntl=types.SimpleNamespace(LOCK_UN=8,flock=unlock),primary_event=lambda *a,**kw:None,write=write_receipt,
 sys=types.SimpleNamespace(stdout=types.SimpleNamespace(fileno=lambda:1)),
 os=types.SimpleNamespace(environ={'OHM_BRIDGE_LIFECYCLE_DEADLINE':'100','OHM_BRIDGE_HARD_END':'130'},
  close=close_fd,get_blocking=lambda fd:True,set_blocking=lambda *a:None,write=output))
result={'passed':True,'true_reap':True,'descendant_closure':{'confirmed':True},'queue_observation':{'started':0.}}
with patch.dict(sys.modules,{'select':types.SimpleNamespace(select=lambda *a:None)}):
 status=ns['finalize_controller'](result,True,[20,21],[{'acquired':True},{'acquired':True}])
assert escaped and status==1 and result['passed'] is False and result['closing_failed']
assert result['terminal_stdout']['complete'] is False and result['terminal_stdout']['error']['type']=='TimeoutError'
assert len(receipts)==1 and receipts[0]['passed'] is False
assert events[:4]==[('unlock',21),('close',21),('unlock',20),('close',20)]
checks.append('actual_finalizer_refuses_late_successful_stdout_write_even_when_bytes_escaped')
# Future exact Parent stream compatibility check; definition only, never auto-invoked.
def tf_exact_candidate_compatibility(base_source,compressed,full_control,runner_source,detached_trust,*,launcher_source=None):
 import ast,base64,copy,gzip,hashlib,io,json,stat,types,zlib
 def pin(b):return [len(b),hashlib.sha256(b).hexdigest()]
 def dump(v):return json.dumps(v,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
 expected_trust={
  'root':'/workspace/wikidict/.tmp/ohm-ik-heading-bridge14',
  'control':[16069,'ec2b4b51810b978f89e9b057d513c3b09d222e7aab79c676bb957870c61a7b43'],
  'fragments':[[12288,'fdb387ca5dcd1380ec0fe7eece7ef9c763763dd59f96c05c9cf22f9187e3caf5'],
   [3781,'01553d77168090c1ca426b6561b66f23dee4b113ce9e7c5ce21bd0bbe2b11e21']],
  'bundle_raw':[56732,'b70becc73e93ab32f12c2d78c02824e2e95e6822d7a33ba8ffc9185f8383885f'],
  'control_raw':[54460,'a19ff7b866f67d431a77dbd6177109c4aded9872a508539e2efacddf9a9de907'],
  'runner':[2885,'11b2cea025afb04a49afc61d041dfa144a8b8a2d34786ac8b3dd487c77741cfc'],
  'launcher':[4582,'01b4ad7003352168507760a52bf9a4c3af88d2c0b23f5e86d825ba13494577b6'],
  'dictionary':{'path':'/workspace/wikidict/.tmp/ohm-ik-heading-bridge13/operator.py.gz',
   'pin':[7504,'b29664eab33d33b3b033290fc658747af1d260d92148035c41e25e07aa7b7564']},
  'dictionary_raw':[20532,'0fcdc78eb52fe3b343f69f00bb0cd8e90cc70705564bb0c8d49371619ed98284']}
 expected_operator=[56331,'5f88171a8fb1ac195146ec2cf5b861d0f28a747a2f059df6499af457acecb30e']
 assert type(detached_trust) is dict and detached_trust==expected_trust
 assert type(full_control) is dict and type(compressed) is bytes
 base=base_source.encode() if type(base_source) is str else base_source
 runner=runner_source.encode() if type(runner_source) is str else runner_source
 if launcher_source is None:launcher_source=launcher
 assert type(base) is bytes and type(runner) is bytes and type(launcher_source) is str
 trust=copy.deepcopy(detached_trust);control=copy.deepcopy(full_control)
 assert pin(base)==trust['dictionary_raw']
 assert pin(compressed)==trust['control']
 assert [pin(compressed[:12288]),pin(compressed[12288:])]==trust['fragments']
 assert pin(dump(control))==trust['control_raw']
 assert pin(runner)==trust['runner'] and pin(launcher_source.encode())==trust['launcher']
 assert control['borrowed_operator']==trust['dictionary'] and control['old_operator']==trust['dictionary_raw']
 assert control['runner_pin']==trust['runner'] and control['launcher_source']==launcher_source
 assert control['operator']==expected_operator and control['overrides']['operator_pin']==expected_operator
 dictionary=dump(base.decode())[1:-1];marker=object()
 calls={'dictionary_acquisition_mock':0,'dictionary_gzip_decode_mock':0,
  'decoder_construction':0,'bounded_decode':0,'runner_exec_intercept':0}
 observed={}
 # Parent supplies authenticated decoded base bytes. No physical gzip bytes are synthesized.
 def acquire_dictionary(ref):
  calls['dictionary_acquisition_mock']+=1
  assert calls['dictionary_acquisition_mock']==1 and ref==trust['dictionary']
  return marker
 def decode_dictionary(value,wanted):
  calls['dictionary_gzip_decode_mock']+=1
  assert calls['dictionary_gzip_decode_mock']==1 and value is marker
  assert wanted==trust['dictionary_raw'] and pin(base)==wanted
  return base
 class BoundedDecoder:
  def __init__(self,real):self.real=real
  def decompress(self,value,limit):
   calls['bounded_decode']+=1
   assert calls['bounded_decode']==1 and value==compressed
   assert limit==trust['bundle_raw'][0]+1 and limit<=131073
   raw=self.real.decompress(value,limit)
   assert len(raw)<=limit
   observed.update(raw_pin=pin(raw),decode_limit=limit,eof=self.real.eof,
    unused=bool(self.real.unused_data),unconsumed=bool(self.real.unconsumed_tail))
   return raw
  def __getattr__(self,name):return getattr(self.real,name)
 def decoder(*args,**kwargs):
  calls['decoder_construction']+=1
  assert calls['decoder_construction']==1 and args==(-15,) and kwargs=={'zdict':dictionary}
  return BoundedDecoder(zlib.decompressobj(*args,**kwargs))
 filename=trust['root']+'/run.py'
 expected_code=compile(runner,filename,'exec',dont_inherit=True,optimize=0)
 def intercept_runner(code,namespace):
  calls['runner_exec_intercept']+=1
  assert calls['runner_exec_intercept']==1
  assert type(code) is types.CodeType and code.co_filename==filename and code==expected_code
  assert set(namespace)=={'__name__','__file__','TRUST','MODE','CONTROL','COMPRESSED',
   'RUNNER','LAUNCHER','READ_EXACT','UNPACK'}
  assert namespace['__name__']=='ohm_verified_runner' and namespace['__file__']==filename
  assert namespace['MODE']=='--bootstrap' and namespace['TRUST']==trust
  assert namespace['CONTROL']==control and pin(dump(namespace['CONTROL']))==trust['control_raw']
  assert namespace['COMPRESSED']==compressed and namespace['RUNNER']==runner
  assert namespace['LAUNCHER']==launcher_source
  assert namespace['READ_EXACT'] is acquire_dictionary and namespace['UNPACK'] is decode_dictionary
  namespace['STATUS']=0
 # Compile only actual launcher function definitions; exclude its top-level main/exit path.
 tree=ast.parse(launcher_source)
 nodes=[node for node in tree.body if isinstance(node,ast.FunctionDef)]
 scope={'os':types.SimpleNamespace(environ={'OHM_BRIDGE_REVIEW_CONTROL':base64.b64encode(compressed).decode()}),
  'sys':types.SimpleNamespace(argv=['-c',json.dumps(trust),'--bootstrap'],
   flags=types.SimpleNamespace(optimize=0,isolated=1,no_site=1),dont_write_bytecode=True),
  'json':json,'gzip':gzip,'base64':base64,'hashlib':hashlib,'stat':stat,'io':io,
  'zlib':types.SimpleNamespace(decompressobj=decoder)}
 exec(compile(ast.Module(body=nodes,type_ignores=[]),'<exact-parent-launcher-functions>','exec'),scope)
 scope.update(read_exact=acquire_dictionary,unpack=decode_dictionary,exec=intercept_runner)
 assert scope['main']()==0
 assert calls=={'dictionary_acquisition_mock':1,'dictionary_gzip_decode_mock':1,
  'decoder_construction':1,'bounded_decode':1,'runner_exec_intercept':1}
 assert observed=={'raw_pin':trust['bundle_raw'],'decode_limit':56733,
  'eof':True,'unused':False,'unconsumed':False}
 assert detached_trust==expected_trust and full_control==control
 return {'passed':True,'check':'exact_16069_parent_js_stream_decoder_and_binding_compatibility',
  'compressed_pin':pin(compressed),'decoded_pin':observed['raw_pin'],
  'logical_control_pin':pin(dump(control)),'runner_pin':pin(runner),
  'launcher_pin':pin(launcher_source.encode()),'dictionary_source_pin':pin(base),
  'dictionary_physical_acquisition':'MOCKED','dictionary_gzip_decode':'MOCKED',
  'startup_flags':'MOCKED','calls':calls,'target_runner_execution':0,
  'filesystem':0,'processes':0,'native':0,'fit':0,'queue':0}
print(json.dumps({'passed':True,'checks':checks,'scope':'mocked actual operator/loader branches only; no real subprocess, signal, filesystem or fit'}))
