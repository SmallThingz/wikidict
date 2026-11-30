# Pinned namespace supervisor: normal cleanup evidence covers stage and child.
# All files below are private, charged inside existing hard RAM/durable limits.
import os,sys,json,gzip,hashlib,pathlib,tarfile,signal,time
O=pathlib.Path(sys.argv[1]);RAM=O/'ram'
P=json.loads(gzip.decompress((O/'plan.json.gz').read_bytes()))
B=P['namespace_supervision'];END=B['receipt_deadline_monotonic']
def expired(sig,frame):raise TimeoutError('namespace supervisor evidence deadline')
signal.signal(signal.SIGALRM,expired)
def arm():
 left=END-time.monotonic()
 if left<=0:raise TimeoutError('namespace supervisor evidence deadline')
 signal.setitimer(signal.ITIMER_REAL,left)
arm();os.environ['PYTHONDONTWRITEBYTECODE']='1'
def pin_bytes(b):return {'bytes':len(b),'sha256':hashlib.sha256(b).hexdigest()}
def read(p,limit):
 with p.open('rb') as f:
  before=os.fstat(f.fileno());b=f.read(limit+1);after=os.fstat(f.fileno())
 assert len(b)<=limit
 identity=lambda s:(s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
 assert identity(before)==identity(after)==identity(p.stat())
 return b
def allocated():
 total=O.stat().st_blocks*512
 for p in O.rglob('*'):
  if p==RAM or p.is_relative_to(RAM) or p==O/'source' or p.is_relative_to(O/'source') or p==O/'source.tar':continue
  total+=p.lstat().st_blocks*512
 return total
def put(name,b):
 arm()
 if allocated()+((len(b)+4095)//4096)*4096+65536>P['profile']['persistent_max']:
  raise RuntimeError('inclusive2MiB namespace evidence retention refusal')
 v=os.statvfs(O)
 assert v.f_bavail*v.f_frsize>=P['profile']['floor']+P['profile']['peer']+((len(b)+4095)//4096)*4096+65536
 p=O/name
 with p.open('xb') as f:f.write(b);f.flush();os.fsync(f.fileno())
 assert read(p,len(b))==b
 if time.monotonic()>END:raise TimeoutError('namespace evidence write exceeded deadline')
 return {'path':str(p),**pin_bytes(b)}
def birth_self():
 raw=pathlib.Path('/proc/self/stat').read_text()
 return int(raw[raw.rfind(')')+2:].split()[19])
expected=B['helper_pins']
assert set(expected)=={'build_resource_limits.py','build_disk_limits.py','build_watchdog_guardian.py'}
assert expected['build_resource_limits.py']['bytes']==66948
assert expected['build_resource_limits.py']['sha256']=='7e5f28987eb31ab030eed0eff1c89012fcb88ab12b0741457849dc2a82e1f5a4'
assert expected['build_watchdog_guardian.py']['bytes']==8044
assert expected['build_watchdog_guardian.py']['sha256']=='1bf22d16f74f42f71f176a5c02a7842ff8afe2b9a5db604d9b0483d521fea1f0'
root=RAM/'namespace-guard-helpers';reports=RAM/'namespace-guard-reports'
root.mkdir();reports.mkdir()
receipt={'schema':'ln.namespace-normal-supervision.v1','passed':False,
         'cleanup_complete':False,'retention_complete':False,'source_posts':False,
         'receipt_status':'PROVISIONAL_REQUIRES_SUPERVISOR_EXIT0','aggregate_pass_candidate':False,
         'supervisor':{'pid':os.getpid(),'birth':birth_self()},
         'helper_pins':expected,'errors':[],'guard_call_completed':False}
rc=None
try:
 assert pin_bytes(read(pathlib.Path(__file__),131072))==B['supervisor_source_pin']
 receipt['supervisor_source_pin']=B['supervisor_source_pin']
 # Full sealed-source digest before any helper import. Import dependencies use
 # only this new private directory; the unchanged Guardian resolves beside it.
 with (O/'source.tar').open('rb') as f:
  assert os.fstat(f.fileno()).st_size==P['source_tar']['bytes']
  assert hashlib.file_digest(f,'sha256').hexdigest()==P['source_tar']['sha256']
  f.seek(0);seen=set()
  with tarfile.open(fileobj=f,mode='r|') as arc:
   for m in arc:
    prefix='compiler/tools/'
    if not m.name.startswith(prefix):continue
    name=m.name[len(prefix):]
    if name not in expected:continue
    assert name not in seen and m.isfile() and not m.pax_headers
    entry=expected[name];assert m.size==entry['bytes']
    b=arc.extractfile(m).read(entry['bytes']+1)
    assert pin_bytes(b)=={k:entry[k] for k in ('bytes','sha256')}
    with (root/name).open('xb') as out:out.write(b)
    (root/name).chmod(0o444);seen.add(name)
  assert seen==set(expected)
 root.chmod(0o555)
 sys.path.insert(0,str(root))
 import build_resource_limits as limits
 assert pathlib.Path(limits.__file__).resolve()==(root/'build_resource_limits.py').resolve()
 # The thirty-second Guardian cleanup allowance is inside the existing
 # total lifecycle. No resource limit, affinity, priority or floor is raised.
 wall=B['guard_work_deadline_monotonic']-time.monotonic()
 if wall<=0:raise TimeoutError('namespace guard work budget exhausted')
 try:
  rc=limits.supervise_watchdog(
   argv=['-B',str(O/'source-stage.py'),str(O)],
   report_path=reports/'namespace-guard.json',wall_seconds=wall,
   memory_limit_bytes=P['profile']['process_memory'],
   address_space_limit_bytes=P['profile']['address_space'],
   max_tasks=P['profile']['tasks'],max_cpus=P['profile']['cpu_count'],
   max_open_files=512,disk_paths=[O],disk_floor_bytes=P['profile']['floor'])
 except BaseException as e:receipt['errors'].append({'stage':'namespace guard','error':repr(e)[:2048]})
 finally:receipt['guard_call_completed']=True
except BaseException as e:receipt['errors'].append({'stage':'namespace bootstrap','error':repr(e)[:2048]})
finally:
 # Failures are independent: retain complete reports when available, and
 # retain a bounded refusal receipt even if a prior report or postcheck fails.
 try:
  receipt['source_posts']=all(pin_bytes(read(root/n,entry['bytes']))=={k:entry[k] for k in ('bytes','sha256')} for n,entry in expected.items()) and pin_bytes(read(pathlib.Path(__file__),131072))==B['supervisor_source_pin']
 except BaseException as e:receipt['errors'].append({'stage':'helper posts','error':repr(e)[:2048]})
 guard=guardian=None
 for name in ('namespace-guard.json','namespace-guard-guardian.json','namespace-guard-guardian.log'):
  try:
   raw=read(reports/name,131072)
   if name.endswith('.json'):
    value=json.loads(raw)
    if name=='namespace-guard.json':guard=value
    else:guardian=value
   receipt[name]=put(name,raw)
  except BaseException as e:receipt['errors'].append({'stage':name,'error':repr(e)[:2048]})
 try:
  assert isinstance(guard,dict) and isinstance(guardian,dict)
  assert guard['mode']=='watchdog' and guard['runtime_started'] is True
  assert guard['cleanup_scope']=='watchdog_owned_processes'
  assert guard['cleanup_complete'] is True and guard['guardian_exit_status']==0
  assert guardian['reason']=='normal_done' and guardian['status'] in ('disarmed','owned_session_gone')
  assert not guardian.get('remaining')
  assert guardian['root_pid']==guard['child_pid']
  assert guardian['root_start']==guard['child_start_time_ticks']
  assert guardian['guardian_pid']==guard['guardian_pid']
  assert guardian['supervisor_pid']==receipt['supervisor']['pid']
  assert guardian['supervisor_start']==receipt['supervisor']['birth']
  assert guard['memory_limit_bytes']==P['profile']['process_memory']
  assert guard['address_space_limit_bytes']==P['profile']['address_space']
  assert guard['max_tasks']==P['profile']['tasks'] and guard['max_cpus']==P['profile']['cpu_count']
  assert guard['disk_floor_bytes']==P['profile']['floor']
  receipt['cleanup_complete']=bool(receipt['guard_call_completed'] and receipt['source_posts'])
 except BaseException as e:receipt['errors'].append({'stage':'normal cleanup join','error':repr(e)[:2048]})
 receipt['guard_returncode']=rc
 receipt['retention_complete']=all(n in receipt for n in ('namespace-guard.json','namespace-guard-guardian.json','namespace-guard-guardian.log'))
 receipt['aggregate_pass_candidate']=bool(rc==0 and guard and guard.get('termination_reason')=='child_exit' and guard.get('child_exit_status')==0 and receipt['cleanup_complete'] and receipt['retention_complete'] and not receipt['errors'])
 try:
  put('namespace-supervision.json',(json.dumps(receipt,sort_keys=True,separators=(',',':'))+'\n').encode())
 except BaseException:receipt['aggregate_pass_candidate']=False
 signal.setitimer(signal.ITIMER_REAL,0)
 # Reports carry the outcome. No buffered terminal output is required here.
 os._exit(0 if receipt['aggregate_pass_candidate'] else 1)
