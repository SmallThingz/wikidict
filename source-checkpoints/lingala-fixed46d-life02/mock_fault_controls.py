# Source-only fault controls: execute selected helper definitions against fakes.
# No controller/child/stage top-level code, process, filesystem or signal runs.
import ast,hashlib,json,types
def run_mock_fault_controls(controller,child,stage):
 results=[]
 def defs(source,names,env):
  tree=ast.parse(source)
  nodes=[n for n in tree.body if isinstance(n,(ast.FunctionDef,ast.ClassDef)) and n.name in names]
  assert {n.name for n in nodes}==set(names)
  exec(compile(ast.Module(body=nodes,type_ignores=[]),'<mocked-lifecycle-definitions>','exec'),env)
  return env
 class Clock:
  now=0.
  def monotonic(self):return self.now
 class Sig:
  ITIMER_REAL=0
  def __init__(self):self.calls=[]
  def setitimer(self,*args):self.calls.append(args)
 class Timeout(Exception):pass
 class Pipe:
  def __init__(self,n):self.n=n;self.closed=False
  def fileno(self):return self.n
  def close(self):self.closed=True
 class Process:
  def __init__(self,clock,mode='exit'):
   self.pid=17;self.clock=clock;self.mode=mode;self.rc=0 if mode=='exit' else None;self.calls=[]
   self.stdin=None;self.stdout=Pipe(1);self.stderr=Pipe(2)
  def poll(self):self.calls.append(('poll',));return self.rc
  def terminate(self):self.calls.append(('terminate',))
  def kill(self):
   self.calls.append(('kill',))
   if self.mode!='unreapable':self.rc=-9
  def wait(self,timeout):
   assert 0<timeout<=100
   self.calls.append(('wait',timeout))
   if self.rc is not None:return self.rc
   self.clock.now+=timeout
   raise Timeout()
 def env():
  clock=Clock();sig=Sig()
  e={'time':clock,'signal':sig,'subprocess':types.SimpleNamespace(TimeoutExpired=Timeout),
     'st':{'passed':True,'failure_latched':False,'secondary_failures':[]},
     'owned':[],'root_owned':False,'hashlib':hashlib,'json':json,'proc':None}
  defs(controller,['LifecycleDeadline','remaining','arm','disarm','failure','attempt','cleanup_handles','pump','retain_streams','put','provisional_receipt'],e)
  return e
 e=env();e['failure']('after child pass',KeyError('compiler_invocations'))
 assert not e['st']['passed'] and e['st']['failure_latched']
 results.append('late_exception_latches_failure')
 for admitted in (False,True):
  e=env();e['st']['admitted']=admitted;e['allocated']=lambda:(_ for _ in ()).throw(AssertionError('must not inspect pre-existing root'))
  try:e['put'](None,b'x')
  except RuntimeError:pass
  else:raise AssertionError('unowned write admitted')
 results.append('unowned_root_zero_mutations_even_admitted')
 e=env();events=[]
 e['attempt']('first failure',lambda:(_ for _ in ()).throw(OSError('close fault')),10)
 e['attempt']('later cleanup',lambda:events.append('later'),10)
 e['attempt']('lock return',lambda:events.append('unlock'),10)
 assert events==['later','unlock'] and e['st']['primary_failure']['stage']=='first failure'
 results.append('cleanup_fault_does_not_skip_later_attempts')
 e=env();p=Process(e['time'],'ignore_term');e['owned']=[('namespace',p)]
 assert e['cleanup_handles'](20)
 assert ('kill',) in p.calls and e['time'].now<=20
 results.append('owned_term_kill_reap_shared_deadline')
 e=env();p=Process(e['time'],'unreapable');e['owned']=[('namespace',p)]
 assert not e['cleanup_handles'](20) and e['time'].now<=20
 assert e['st']['failure_latched']
 results.append('unreapable_handle_is_failed_unknown')
 class Selector:
  def __init__(self,e):self.e=e;self.entries={}
  def register(self,p,event,label):self.entries[p.n]=types.SimpleNamespace(fileobj=p,data=label)
  def get_map(self):return self.entries
  def unregister(self,p):del self.entries[p.n]
  def select(self,timeout):
   self.e['time'].now+=timeout
   if self.e.get('stall'):return []
   return [(v,1) for v in list(self.entries.values())]
  def close(self):pass
 def pipeenv(mode):
  e=env();e['stall']=mode=='stall'
  data={1:[b'abc',b''],2:[b'def',b'']}
  def read(fd,n):
   if mode=='error' and fd==1:raise OSError('read fault')
   return data[fd].pop(0)
  e['os']=types.SimpleNamespace(set_blocking=lambda *a:None,read=read)
  e['selectors_io']=types.SimpleNamespace(DefaultSelector=lambda:Selector(e),EVENT_READ=1)
  e['proc']=Process(e['time'])
  return e
 e=pipeenv('ok');assert e['pump'](e['proc'],3)==0
 assert all(r['eof'] for r in e['st']['_streams'].values())
 e['retain_streams'](3);assert not e['st']['failure_latched']
 results.append('pipe_pump_requires_both_eof_and_preserves_hashes')
 for mode in ('stall','error'):
  e=pipeenv(mode)
  ok,_=e['attempt']('pump',lambda:e['pump'](e['proc'],3),3)
  assert not ok
  e['retain_streams'](4)
  assert e['st']['failure_latched'] and e['time'].now<=3
 results.append('pipe_error_or_missing_eof_fails_finitely')
 class Path:
  def __init__(self,name,files):self.name=name;self.files=files
  def __truediv__(self,name):return Path(self.name+'/'+name,self.files)
  def exists(self):return self.name in self.files
  def open(self,*a,**kw):raise AssertionError('mock must not touch filesystem')
 e=env();files={};e['OUT']=Path('out',files);e['profile']={'persistent_max':2097152}
 def putmock(p,b,close_reserve=65536):files[p.name]=b
 e['put']=putmock;e['allocated']=lambda:2097152
 e['sha']=lambda p:{'bytes':len(files[p.name]),'sha256':hashlib.sha256(files[p.name]).hexdigest()}
 ok,_=e['attempt']('receipt',e['provisional_receipt'],10)
 assert not ok and json.loads(files['out/controller-result.json'])['passed'] is False
 assert json.loads(files['out/controller-result.json'])['receipt_status']=='PROVISIONAL_BEFORE_LOCK_RETURN'
 results.append('post_write_cap_failure_cannot_persist_authoritative_pass')
 ce={'time':Clock(),'signal':Sig(),'P':{'work_deadline_monotonic':10},
     'res':{'passed':True,'failure_latched':False,'secondary_failures':[]},'hashlib':hashlib,'json':json}
 defs(child,['ChildDeadline','child_remaining','child_arm','child_disarm','remember','final_attempt','payload_put_once','payload_json_once'],ce)
 calls=[]
 ce['remember']('native first',RuntimeError('original native failure'))
 ce['final_attempt']('RAM report',lambda:(_ for _ in ()).throw(OSError(28,'ENOSPC')))
 ce['final_attempt']('durable fallback',lambda:calls.append('fallback'))
 assert calls==['fallback'] and ce['res']['primary_failure']['stage']=='native first'
 results.append('RAM_ENOSPC_preserves_primary_and_attempts_durable_fallback')
 files={};writes=[];p=Path('payload',files)
 ce['put']=lambda p,b:(files.__setitem__(p.name,b),writes.append(p.name))
 ce['sha']=lambda p:{'bytes':len(files[p.name]),'sha256':hashlib.sha256(files[p.name]).hexdigest()}
 ce['payload_put_once'](p,b'DPRx')
 ce['remember']('metadata',OSError(28,'ENOSPC'))
 ce['payload_put_once'](p,b'DPRx')
 assert writes==['payload'] and files['payload']==b'DPRx'
 try:ce['payload_put_once'](p,b'DPRy')
 except RuntimeError:pass
 else:raise AssertionError('mismatched payload accepted')
 assert files['payload']==b'DPRx'
 results.append('payload_retry_idempotent_partial_metadata_failure')
 # Structural constraints complement mocks; no target definitions run here.
 ct=ast.parse(controller);st=ast.parse(stage);ch=ast.parse(child)
 for node in ast.walk(ct):
  if isinstance(node,ast.Call) and isinstance(node.func,ast.Attribute):
   assert node.func.attr not in ('join','killpg','killpgid')
   if node.func.attr=='wait':assert any(k.arg=='timeout' for k in node.keywords)
 assert 'import threading' not in controller and 'subprocess.check_output' not in controller
 assert "OUT.mkdir();root_owned=True" in controller and "if root_owned:" in controller
 assert "namespace_descendant_closure" in controller and "'UNPROVED' if namespace_started" in controller
 assert "normal_namespace_join" in controller and "outside_future=0 if clean else None" in controller
 assert "if not st['admitted']:cleanup_end=deadline-5" in controller
 assert "P['deadline_monotonic']-time.monotonic()" in stage
 results.append('source_structure_deadlines_mutation_gates_unknown_closure')
 return results

import ast,json,types
def run_terminal_boundary_controls(source):
 tree=ast.parse(source)
 names={'LifecycleDeadline','remaining','disarm','failure','release_full_available',
        'terminal_projection','emit_terminal_nonblocking','release_and_terminal'}
 defs=[n for n in tree.body if isinstance(n,(ast.FunctionDef,ast.ClassDef)) and n.name in names]
 assert {n.name for n in defs}==names
 outer=next(n for n in tree.body if isinstance(n,ast.Try) and
            any(isinstance(x,ast.Call) and isinstance(x.func,ast.Name) and x.func.id=='pump'
                for x in ast.walk(ast.Module(body=n.body,type_ignores=[]))))
 cleanup=next(n for n in outer.finalbody if isinstance(n,ast.Try))
 branch=cleanup.finalbody
 assert any(isinstance(n,ast.Call) and isinstance(n.func,ast.Name) and n.func.id=='release_and_terminal'
            for n in ast.walk(ast.Module(body=branch,type_ignores=[])))
 assert any(isinstance(n,ast.Call) and isinstance(n.func,ast.Attribute) and n.func.attr=='_exit'
            for n in ast.walk(ast.Module(body=branch,type_ignores=[])))
 for n in ast.walk(ast.Module(body=branch,type_ignores=[])):
  assert not (isinstance(n,ast.Call) and isinstance(n.func,ast.Name) and n.func.id=='attempt')
 definition_code=compile(ast.Module(body=defs,type_ignores=[]),'<actual-terminal-helpers>','exec')
 branch_code=compile(ast.Module(body=branch,type_ignores=[]),'<actual-outermost-finally>','exec')
 class Exit(BaseException):
  def __init__(self,code):self.code=code
 def case(mode='ok',deadline=101,prior=False,unlock_error=False,close_error=False,disarm_error=False):
  calls=[];output=bytearray();clock=types.SimpleNamespace(now=100.)
  class OS:
   writes=0
   def close(self,fd):
    calls.append(('close',fd))
    if close_error:raise OSError('close fault')
   def set_blocking(self,fd,on):
    calls.append(('set_blocking',fd,on))
    if mode=='nonblock_fault':raise OSError('nonblock fault')
   def write(self,fd,data):
    self.writes+=1;calls.append(('write',fd,len(data)))
    if mode=='epipe':raise BrokenPipeError('closed receiver')
    if mode=='zero':return 0
    if mode=='stall' or (mode=='partial' and self.writes>1):raise BlockingIOError()
    if mode=='partial':
     output.extend(data[:10]);return 10
    output.extend(data);return len(data)
   def _exit(self,code):calls.append(('exit',code));raise Exit(code)
  def unlock(fd,op):
   calls.append(('unlock',fd,op))
   if unlock_error:raise OSError('unlock fault')
  def timer(*args):
   calls.append(('timer',)+args)
   if disarm_error:raise OSError('timer fault')
  def select(r,w,e,timeout):
   assert timeout>0 and timeout<=max(0,deadline-clock.now)
   calls.append(('select',timeout));clock.now+=timeout;return [],[],[]
  state={'pid':1,'admitted':True,'passed':True,'execution_passed':True,
         'failure_latched':prior,'secondary_failures':[],'compiler_invocations':1,
         'runtime_stable':True,'resource_cleanup_observed':True,'owned_handles_reaped':True,
         'namespace_descendant_closure':'JOINED_NORMAL_GUARD','lock_returned':False}
  if prior:state['primary_failure']={'stage':'earlier failure','error':'preserved'}
  env={'st':state,'lock':123,'locked':True,'lifecycle_end':deadline,
       'time':types.SimpleNamespace(monotonic=lambda:clock.now),
       'signal':types.SimpleNamespace(ITIMER_REAL=0,setitimer=timer),
       'fcntl':types.SimpleNamespace(LOCK_UN=8,flock=unlock),'os':OS(),
       'sys':types.SimpleNamespace(stdout=types.SimpleNamespace(fileno=lambda:1)),
       'select_io':types.SimpleNamespace(select=select),'json':json}
  exec(definition_code,env)
  try:exec(branch_code,env)
  except Exit as e:status=e.code
  else:raise AssertionError('actual branch did not _exit')
  assert calls.count(('unlock',123,8))==1
  assert calls.count(('close',123))==1
  assert calls.index(('unlock',123,8))<calls.index(('close',123))
  assert calls[-1]==('exit',status)
  assert not any(c[0]=='set_blocking' and c[2] is True for c in calls)
  return state,status,calls,bytes(output),clock.now
 results=[]
 s,rc,c,b,t=case()
 assert rc==0 and s['passed'] and s['lock_returned'] and s['lock_fd_closed']
 assert json.loads(b)['passed'] is True
 results.append('actual_outer_finally_future_budget_release_then_complete_emit')
 s,rc,c,b,t=case(deadline=99)
 assert rc==1 and not s['passed'] and s['lock_returned'] and s['lock_fd_closed']
 assert not any(x[0] in ('write','select') for x in c) and b==b'' and t==100
 assert s['primary_failure']['stage']=='terminal stdout'
 results.append('actual_outer_finally_expired_budget_still_unlocks_and_closes')
 for fault in ('unlock_error','close_error','disarm_error'):
  s,rc,c,b,t=case(**{fault:True})
  assert rc==1 and not s['passed'] and s['failure_latched']
  assert json.loads(b)['passed'] is False
 results.append('actual_release_faults_still_attempt_close_and_do_not_restore_pass')
 s,rc,c,b,t=case(unlock_error=True,close_error=True)
 assert rc==1 and not s['lock_returned'] and not s['passed']
 results.append('both_release_failures_remain_unknown_and_failed')
 for mode in ('stall','partial'):
  s,rc,c,b,t=case(mode=mode)
  assert rc==1 and not s['passed'] and s['lock_returned'] and t==101
  assert not b.endswith(b'\n')
 results.append('actual_terminal_EAGAIN_partial_write_bounded_after_release')
 for mode in ('epipe','zero','nonblock_fault'):
  s,rc,c,b,t=case(mode=mode)
  assert rc==1 and s['failure_latched'] and s['lock_returned']
 results.append('actual_terminal_EPIPE_zero_progress_nonblock_failure_fail_closed')
 s,rc,c,b,t=case(prior=True)
 assert rc==1 and not s['passed'] and json.loads(b)['passed'] is False
 assert s['primary_failure']['stage']=='earlier failure'
 results.append('actual_terminal_success_cannot_restore_prior_failure')
 return {'controls':results,'count':len(results),'target_top_level_executed':False,
         'actual_outer_finally_ast':True,'real_signals':0,'real_fds':0,'real_processes':0,'filesystem_mutations':0}

import ast,hashlib,types
def run_pump_fault_controls(source):
 t=ast.parse(source)
 names={'LifecycleDeadline','remaining','failure','pump'}
 nodes=[n for n in t.body if isinstance(n,(ast.FunctionDef,ast.ClassDef)) and n.name in names]
 assert {n.name for n in nodes}==names
 code=compile(ast.Module(body=nodes,type_ignores=[]),'<actual-pump-helpers>','exec')
 def case(read_error=False,close_error=False,wait_error=False):
  calls=[];s={'passed':True,'failure_latched':False,'secondary_failures':[]}
  class Pipe:
   def __init__(self,n):self.n=n
   def fileno(self):return self.n
  class Mux:
   def __init__(self):self.entries={}
   def register(self,p,event,label):self.entries[p.n]=types.SimpleNamespace(fileobj=p,data=label)
   def unregister(self,p):del self.entries[p.n]
   def get_map(self):return self.entries
   def select(self,timeout):return [(x,1) for x in list(self.entries.values())]
   def close(self):
    calls.append('selector_close')
    if close_error:raise OSError('SECONDARY_MUX_CLOSE_FAILURE')
  def read(fd,n):
   calls.append('read')
   if read_error:raise OSError('PRIMARY_PIPE_READ_FAILURE')
   return b''
  def wait(timeout):
   calls.append('wait')
   if wait_error:raise TimeoutError('PRIMARY_WAIT_FAILURE')
   return 0
  p=types.SimpleNamespace(stdout=Pipe(1),stderr=Pipe(2),wait=wait)
  env={'st':s,'time':types.SimpleNamespace(monotonic=lambda:0),
       'hashlib':hashlib,'selectors_io':types.SimpleNamespace(DefaultSelector=Mux,EVENT_READ=1),
       'os':types.SimpleNamespace(set_blocking=lambda *a:None,read=read)}
  exec(code,env);error=None;result=None
  try:result=env['pump'](p,10)
  except BaseException as e:error=e
  assert calls.count('selector_close')==1
  return s,result,error
 results=[]
 s,result,error=case(read_error=True,close_error=True)
 assert str(error)=='PRIMARY_PIPE_READ_FAILURE'
 assert 'PRIMARY_PIPE_READ_FAILURE' in s['primary_failure']['error']
 assert 'SECONDARY_MUX_CLOSE_FAILURE' in s['secondary_failures'][0]['error']
 assert 'PRIMARY_PIPE_READ_FAILURE' in s['_streams']['namespace.stdout']['error']
 assert not s['passed']
 results.append('actual_read_plus_selector_close_double_fault_preserves_primary')
 s,result,error=case(wait_error=True,close_error=True)
 assert str(error)=='PRIMARY_WAIT_FAILURE' and 'PRIMARY_WAIT_FAILURE' in s['primary_failure']['error']
 assert 'SECONDARY_MUX_CLOSE_FAILURE' in s['secondary_failures'][0]['error']
 results.append('actual_wait_plus_selector_close_double_fault_preserves_primary')
 s,result,error=case(close_error=True)
 assert str(error)=='SECONDARY_MUX_CLOSE_FAILURE' and s['failure_latched'] and not s['passed']
 results.append('selector_close_only_failure_cannot_return_success')
 s,result,error=case()
 assert error is None and result==0 and not s['failure_latched']
 results.append('normal_pump_requires_clean_selector_close')
 return {'groups':results,'actual_helper_ast':True,'target_top_level_executed':False,'real_processes':0,'filesystem_mutations':0}

import ast,types,json,hashlib,copy
def run_namespace_join_controls(source,driver):
 ast.parse(driver)
 tree=ast.parse(source);assert len(tree.body)==1 and isinstance(tree.body[0],ast.FunctionDef)
 class Path:
  def __init__(self,s):self.s=s
  def __truediv__(self,n):return Path(self.s+'/'+n)
  def __str__(self):return self.s
 ns={'OUT':Path('owned'),'hashlib':hashlib,'json':json}
 exec(compile(tree,'<actual-normal-namespace-join>','exec'),ns)
 join=ns['normal_namespace_join']
 profile={'process_memory':2560<<20,'address_space':8<<30,'tasks':160,'cpu_count':1,'floor':512<<20}
 helpers={'build_resource_limits.py':{'bytes':66948,'sha256':'7e5f28987eb31ab030eed0eff1c89012fcb88ab12b0741457849dc2a82e1f5a4'},'build_disk_limits.py':{'bytes':1,'sha256':'mock-disk'},'build_watchdog_guardian.py':{'bytes':1,'sha256':'mock-guardian'}}
 source_pin={'bytes':1,'sha256':'mock-supervisor'}
 plan={'namespace_supervision':{'helper_pins':helpers,'supervisor_source_pin':source_pin},'profile':profile}
 guard={'mode':'watchdog','runtime_started':True,'cleanup_scope':'watchdog_owned_processes','cleanup_complete':True,'guardian_exit_status':0,'child_pid':20,'child_start_time_ticks':200,'guardian_pid':30,'termination_reason':'child_exit','child_exit_status':0,'memory_limit_bytes':profile['process_memory'],'address_space_limit_bytes':profile['address_space'],'max_tasks':160,'max_cpus':1,'disk_floor_bytes':profile['floor']}
 guardian={'root_pid':20,'root_start':200,'guardian_pid':30,'supervisor_pid':10,'supervisor_start':100,'reason':'normal_done','status':'disarmed','tracked_processes':1}
 receipt={'schema':'ln.namespace-normal-supervision.v1','guard_call_completed':True,'source_posts':True,'retention_complete':True,'cleanup_complete':True,'helper_pins':helpers,'supervisor_source_pin':source_pin,'supervisor':{'pid':10,'birth':100},'guard_returncode':0,'passed':False,'aggregate_pass_candidate':True,'receipt_status':'PROVISIONAL_REQUIRES_SUPERVISOR_EXIT0','errors':[]}
 def encoded(r,g,gg):
  roles={'namespace-guard.json':json.dumps(g,sort_keys=True).encode(),'namespace-guard-guardian.json':json.dumps(gg,sort_keys=True).encode(),'namespace-guard-guardian.log':b''}
  for name,raw in roles.items():r[name]={'path':'owned/'+name,'bytes':len(raw),'sha256':hashlib.sha256(raw).hexdigest()}
  return roles
 base_roles=encoded(receipt,guard,guardian)
 out=join(plan,receipt,base_roles,True,0)
 assert out['cleanup_complete'] and out['operational_pass']
 results=['synthetic_join_supports_normal_owned_cleanup_only']
 mutations=[
  ('receipt source post false',lambda r,g,gg:r.update(source_posts=False)),
  ('receipt cleanup false',lambda r,g,gg:r.update(cleanup_complete=False)),
  ('guard cleanup false',lambda r,g,gg:g.update(cleanup_complete=False)),
  ('guardian nonzero',lambda r,g,gg:g.update(guardian_exit_status=1)),
  ('guardian wrong birth',lambda r,g,gg:gg.update(root_start=201)),
  ('guardian bool identity',lambda r,g,gg:gg.update(root_pid=True)),
  ('supervisor mismatch',lambda r,g,gg:gg.update(supervisor_start=101)),
  ('guardian abnormal reason',lambda r,g,gg:gg.update(reason='supervisor_lost')),
  ('guardian incomplete',lambda r,g,gg:gg.update(status='cleanup_incomplete')),
  ('guardian remaining',lambda r,g,gg:gg.update(remaining={'77':701})),
  ('memory cap mismatch',lambda r,g,gg:g.update(memory_limit_bytes=profile['process_memory']+1)),
  ('scope mismatch',lambda r,g,gg:g.update(cleanup_scope='no_child_or_guardian_launched')),
  ('helper source mismatch',lambda r,g,gg:r['helper_pins']['build_resource_limits.py'].update(sha256='wrong')),
  ('supervisor source mismatch',lambda r,g,gg:r.update(supervisor_source_pin={'bytes':1,'sha256':'wrong'})),
 ]
 for name,mutate in mutations:
  r,g,gg=copy.deepcopy((receipt,guard,guardian));mutate(r,g,gg);roles=encoded(r,g,gg)
  try:join(plan,r,roles,True,0)
  except ValueError:pass
  else:raise AssertionError(name)
 results.append('fourteen_identity_source_scope_cleanup_profile_refusals')
 for reason in ('unreaped','missing_role','pin_mismatch','foreign_locator'):
  r,g,gg=copy.deepcopy((receipt,guard,guardian));roles=encoded(r,g,gg)
  if reason=='missing_role':roles.pop('namespace-guard-guardian.log')
  if reason=='pin_mismatch':roles['namespace-guard.json']+=b' '
  if reason=='foreign_locator':r['namespace-guard.json']['path']='foreign/file'
  try:join(plan,r,roles,reason!='unreaped',0)
  except ValueError:pass
  else:raise AssertionError(reason)
 results.append('missing_reap_role_pin_or_owned_path_refused')
 r,g,gg=copy.deepcopy((receipt,guard,guardian));r.update(guard_returncode=1,aggregate_pass_candidate=False);g['child_exit_status']=1
 out=join(plan,r,encoded(r,g,gg),True,1)
 assert out['cleanup_complete'] and not out['operational_pass']
 results.append('clean_operational_failure_is_not_success')
 return {'groups':results,'cases':20,'actual_native_receipt':False,'target_top_level_executed':False,'filesystem_mutations':0}

import ast,json,hashlib,types,io,copy
def extracted(source,names,env):
 tree=ast.parse(source)
 nodes=[n for n in tree.body if isinstance(n,(ast.FunctionDef,ast.ClassDef)) and n.name in names]
 assert {n.name for n in nodes}==set(names)
 exec(compile(ast.Module(body=nodes,type_ignores=[]),'<integrated-lifecycle-helpers>','exec'),env)
 return env
class FakeClock:
 def __init__(self):self.now=0.
 def monotonic(self):return self.now
class FakeSignal:
 ITIMER_REAL=0
 def __init__(self):self.calls=[]
 def setitimer(self,*args):self.calls.append(args)
def run_added_controls(controller,child,stage,driver):
 results=[]
 # Actual nested controller attempt/arm/disarm definitions, not a timer model.
 clock=FakeClock();sig=FakeSignal()
 e={'time':clock,'signal':sig,'st':{'passed':True,'failure_latched':False,'secondary_failures':[]}}
 extracted(controller,{'LifecycleDeadline','remaining','arm','disarm','failure','attempt'},e)
 e['arm'](20)
 def inner_scope():
  ok,v=e['attempt']('nested later deadline',lambda:7,50)
  assert ok and v==7 and e['_timer_deadline']==20 and sig.calls[-1]==(0,20.)
  return v
 ok,v=e['attempt']('outer',inner_scope,30)
 assert ok and v==7 and e['_timer_deadline']==20
 e['attempt']('inner error',lambda:(_ for _ in ()).throw(OSError('PRIMARY_NESTED_FAULT')),10)
 assert e['_timer_deadline']==20 and 'PRIMARY_NESTED_FAULT' in e['st']['primary_failure']['error']
 clock.now=21
 try:e['attempt']('expired parent',lambda:1,40)
 except e['LifecycleDeadline']:pass
 else:raise AssertionError('expired enclosing budget silently cancelled')
 assert 'PRIMARY_NESTED_FAULT' in e['st']['primary_failure']['error']
 results.append('actual_nested_attempt_restores_outer_clips_later_and_preserves_primary')
 class Path:
  def __init__(self,s,probe_error=False):self.s=s;self.probe_error=probe_error
  def __truediv__(self,n):return Path(self.s+'/'+n,self.probe_error)
  def __str__(self):return self.s
  def exists(self):
   if self.probe_error and self.s.endswith('case1.stderr'):raise OSError('PRIMARY_CASE1_PROBE_FAILURE')
   return False
 def child_case(probe=False,ram=False,archive=False,manifest=False,durable=False):
  clock=FakeClock();sig=FakeSignal();files={};events=[]
  r={'passed':False,'failure_latched':False,'secondary_failures':[],'execution_passed':True,'source_after':False,'evidence_complete':False}
  p={'work_deadline_monotonic':100,'head':'fixed46d','source_manifest':[]}
  if manifest:p.pop('source_manifest')
  env={'time':clock,'signal':sig,'res':r,'P':p,'json':json,'hashlib':hashlib,
       'W':Path('ram/reports',probe),'OUT':Path('owned'),'RAM':Path('ram'),
       'os':types.SimpleNamespace(statvfs=lambda _:types.SimpleNamespace(f_frsize=1,f_blocks=1,f_bfree=1)),
       'posts':lambda:[],'capture_payload':lambda _:events.append('capture')}
  def save(path,value):
   name=str(path);events.append(('save',name))
   if ram and name=='ram/reports/child-result.json':raise OSError(28,'RAM ENOSPC')
   files[name]=(json.dumps(value,sort_keys=True,separators=(',',':'))+'\n').encode()
  def put(path,value):
   name=str(path);events.append(('put',name))
   if durable and name=='owned/child-result.json':raise OSError(28,'DURABLE ENOSPC')
   files[name]=value
  def arc():
   events.append('archive')
   if archive:raise ValueError('PRIMARY_ARCHIVE_CONSTRUCTION_FAILURE')
   return {'path':'owned/archive','bytes':1,'sha256':'fake','members':1,'reopened_all':True}
  env.update(save=save,put=put,collect_child_archive=arc,sha=lambda path:{'bytes':len(files[str(path)]),'sha256':hashlib.sha256(files[str(path)]).hexdigest()})
  extracted(child,{'ChildDeadline','child_remaining','child_arm','child_disarm','remember','final_attempt','retain_child_result','retain_child_diagnostic','finalize_child'},env)
  code=env['finalize_child']()
  return env,code,events,files
 e,code,events,files=child_case()
 assert code==0 and e['res']['passed'] is False
 archived=json.loads(files['ram/reports/child-result.json'])
 final=json.loads(files['owned/child-result.json'])
 assert archived['receipt_status']=='PROVISIONAL_BEFORE_ARCHIVE_AND_AGGREGATE' and archived['passed'] is False
 assert final['receipt_status']=='PROVISIONAL_REQUIRES_GUARDED_CHILD_EXIT0' and final['aggregate_pass_candidate'] is True and final['passed'] is False
 results.append('actual_child_archived_and_durable_receipts_are_provisional')
 e,code,events,files=child_case(probe=True)
 assert code==1 and e['res']['primary_failure']['stage']=='case1 stderr probe'
 assert 'archive' in events and ('put','owned/archive-failure.json') in events and 'owned/child-result.json' in files
 results.append('actual_child_probe_failure_still_archives_and_retains_durable_diagnostic')
 for field in ('ram','archive','manifest','durable'):
  e,code,events,files=child_case(**{field:True})
  assert code==1 and e['res']['failure_latched'] and not e['res']['passed']
  assert 'archive' in events
  if field!='durable':assert 'owned/child-result.json' in files
 results.append('actual_child_RAM_archive_manifest_receipt_faults_fail_aggregate')
 e,code,events,files=child_case()
 e['res'].update(failure_latched=False,secondary_failures=[])
 e['child_arm'](50)
 def nested_child():
  ok,v=e['final_attempt']('inner child',lambda:3)
  assert ok and e['_child_timer_deadline']==50
  return v
 assert e['final_attempt']('outer child',nested_child)==(True,3)
 assert e['_child_timer_deadline']==50
 results.append('actual_child_nested_final_attempt_preserves_enclosing_alarm')
 # Actual controller cleanup-outcome statements, with the joined evidence call
 # mocked; its strict report verifier is exercised separately.
 ct=ast.parse(controller)
 outer=next(n for n in ct.body if isinstance(n,ast.Try) and any(isinstance(x,ast.Call) and isinstance(x.func,ast.Name) and x.func.id=='pump' for x in ast.walk(ast.Module(body=n.body,type_ignores=[]))))
 cleanup=next(n for n in outer.finalbody if isinstance(n,ast.Try))
 seq=cleanup.body
 start=next(i for i,n in enumerate(seq) if isinstance(n,ast.Assign) and any(isinstance(t,ast.Name) and t.id=='namespace_started' for t in n.targets))
 end=next(i for i,n in enumerate(seq[start:],start) if isinstance(n,ast.Expr) and isinstance(n.value,ast.Call) and isinstance(n.value.func,ast.Attribute) and n.value.func.attr=='update' and any(k.arg=='future_writers' for k in n.value.keywords))
 block=compile(ast.Module(body=seq[start:end+1],type_ignores=[]),'<actual-namespace-closure-branch>','exec')
 for available,operational in ((False,False),(True,False),(True,True)):
  clock=FakeClock();sig=FakeSignal()
  s={'passed':False,'failure_latched':False,'secondary_failures':[],'owned_handles_reaped':True,'execution_passed':True}
  def joined():
   if not available:raise ValueError('UNCONFIRMED_WRITERS')
   return {'cleanup_complete':True,'operational_pass':operational}
  ee={'st':s,'owned':[('namespace',object())],'root_owned':True,'receipt_end':20,'fds':[],'tarstream':None,
      'time':clock,'signal':sig,'join_namespace_evidence':joined}
  extracted(controller,{'LifecycleDeadline','remaining','arm','disarm','failure','attempt'},ee)
  exec(block,ee)
  if not available:assert s['outside_future'] is None and s['future_writers'] is None and not s['resource_cleanup_observed']
  else:assert s['outside_future']==0 and s['future_writers']==0 and s['resource_cleanup_observed'] and s['execution_passed']==operational
 results.append('actual_closure_branch_unknown_writers_vs_joined_clean_failure_success')
 # Real source-stage opened-path statements with in-memory file objects.
 # Outer bwrap copies the tar before the provider; its only inherited FDs may
 # be the three private watchdog descriptors.
 st=ast.parse(stage)
 ix=next(i for i,n in enumerate(st.body) if isinstance(n,ast.Assign) and any(isinstance(t,ast.Name) and t.id=='f' for t in n.targets))
 stop=next(i for i in range(ix+1,len(st.body)) if isinstance(st.body[i],ast.Assign) and any(isinstance(t,ast.Name) and t.id=='rows' for t in st.body[i].targets))
 stage_open=compile(ast.Module(body=st.body[ix:stop],type_ignores=[]),'<actual-source-stage-opened-path>','exec')
 raw=b'pinned-source-tar';expected={'fd':73,'bytes':len(raw),'sha256':hashlib.sha256(raw).hexdigest()}
 class MemoryFile(io.BytesIO):
  def fileno(self):return 501
 class SourcePath:
  def __init__(self,files,name='owned'):self.files=files;self.name=name
  def __truediv__(self,name):return SourcePath(self.files,self.name+'/'+name)
  def open(self,mode):
   assert mode=='rb'
   if self.name not in self.files:raise FileNotFoundError(self.name)
   return MemoryFile(self.files[self.name])
 for variant in ('copied_then_original_fd_closed','missing_copy','wrong_copy'):
  mapped={} if variant=='missing_copy' else {'owned/source.tar':raw if variant!='wrong_copy' else b'X'*len(raw)}
  ee={'O':SourcePath(mapped),'t':expected,'P':{'source_tar_cap':256<<20},'hashlib':hashlib,
      'os':types.SimpleNamespace(fstat=lambda fd:types.SimpleNamespace(st_size=len(mapped.get('owned/source.tar',b''))))}
  try:exec(stage_open,ee)
  except (FileNotFoundError,AssertionError):
   assert variant!='copied_then_original_fd_closed'
  else:
   assert variant=='copied_then_original_fd_closed' and ee['f'].read()==raw
 assert "'--ro-bind-data',str(tarfd),str(OUT/'source.tar')" in controller
 assert "str(OUT/'namespace-supervisor.py')" in controller and "pass_fds=[tarfd]" in controller
 dt=ast.parse(driver)
 call=next(n for n in ast.walk(dt) if isinstance(n,ast.Call) and isinstance(n.func,ast.Attribute) and n.func.attr=='supervise_watchdog')
 assert not any(k.arg=='pass_fds' for k in call.keywords)
 assert "'-B',str(O/'source-stage.py'),str(O)" in driver
 results.append('actual_stage_reopens_copied_path_with_no_inherited_tar_FD')
 # Actual provisional child aggregate gate requires guarded-exit candidate.
 env={'selectors':['a','b']};extracted(controller,{'child_aggregate_candidate'},env)
 good={'receipt_status':'PROVISIONAL_REQUIRES_GUARDED_CHILD_EXIT0','passed':False,'aggregate_pass_candidate':True,'failure_latched':False,'source_after':True,'evidence_complete':True,
       'outcomes':[{'selector':v,'exit':0,'passed':True} for v in env['selectors']]}
 assert env['child_aggregate_candidate'](good)
 for field,value in [('passed',True),('failure_latched',True),('receipt_status','old'),('evidence_complete',False)]:
  bad=copy.deepcopy(good);bad[field]=value;assert not env['child_aggregate_candidate'](bad)
 results.append('actual_provisional_child_gate_refuses_old_or_failed_receipts')
 return {'groups':results,'count':len(results),'actual_helpers_and_branches':True,'target_top_level_executed':False,'real_processes':0,'filesystem_mutations':0,'native_namespace_exercised':False}


def run_integrated_fake_controls(controller,child,stage,driver):
 tree=ast.parse(controller)
 join_nodes=[n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='normal_namespace_join']
 assert len(join_nodes)==1
 join_source=ast.unparse(join_nodes[0])+'\n'
 return {
  'legacy':run_mock_fault_controls(controller,child,stage),
  'terminal':run_terminal_boundary_controls(controller),
  'pump':run_pump_fault_controls(controller),
  'namespace_join':run_namespace_join_controls(join_source,driver),
  'added':run_added_controls(controller,child,stage,driver)}

import ast,json,types,traceback
def run_outer_finalization_entry_controls(baseline,corrected):
 def parts(source):
  tree=ast.parse(source)
  names={'LifecycleDeadline','remaining','arm','disarm','failure','attempt',
         'cleanup_handles','retain_streams','release_full_available',
         'terminal_projection','emit_terminal_nonblocking','release_and_terminal'}
  defs=[n for n in tree.body if isinstance(n,(ast.FunctionDef,ast.ClassDef)) and n.name in names]
  assert {n.name for n in defs}==names
  outer=next(n for n in tree.body if isinstance(n,ast.Try) and any(
   isinstance(z,ast.Call) and isinstance(z.func,ast.Name) and z.func.id=='pump'
   for z in ast.walk(ast.Module(body=n.body,type_ignores=[]))))
  return defs,outer
 class Exited(BaseException):
  def __init__(self,status):self.status=status
 def run(source,fault_calls,*,execution_error=False,expired=False,admitted=True):
  defs,outer=parts(source);calls=[];output=bytearray();disarms=0
  injected={i:OSError('DISARM_FAULT_'+str(i)) for i in fault_calls}
  original=ValueError('ORIGINAL_EXECUTION_FAILURE')
  class FakeOS:
   def close(self,fd):calls.append(('close',fd))
   def set_blocking(self,fd,on):calls.append(('set_blocking',fd,on));assert on is False
   def write(self,fd,data):calls.append(('write',fd,len(data)));output.extend(data);return len(data)
   def _exit(self,status):calls.append(('exit',status));raise Exited(status)
  def timer(which,delay):
   nonlocal disarms
   calls.append(('timer',delay))
   if delay==0:
    disarms+=1
    if disarms in injected:raise injected[disarms]
  def unlock(fd,mode):calls.append(('unlock',fd,mode))
  s={'pid':1,'admitted':admitted,'passed':True,'execution_passed':True,
     'failure_latched':False,'secondary_failures':[],'compiler_invocations':1,
     'runtime_stable':True,'resource_cleanup_observed':True,'lock_returned':False}
  end=99. if expired else 200.
  env={'st':s,'lock':123,'locked':True,'lifecycle_end':end,'deadline':end,
       'cleanup_end':end-30,'receipt_end':end-10,'root_owned':False,
       'owned':[],'fds':[],'tarstream':None,'proc':None,'json':json,
       'time':types.SimpleNamespace(monotonic=lambda:100.),
       'signal':types.SimpleNamespace(ITIMER_REAL=0,setitimer=timer),
       'fcntl':types.SimpleNamespace(LOCK_UN=8,flock=unlock),'os':FakeOS(),
       'sys':types.SimpleNamespace(stdout=types.SimpleNamespace(fileno=lambda:1)),
       'select_io':types.SimpleNamespace(select=lambda *a:(_ for _ in ()).throw(AssertionError('unexpected blocked fake write'))),
       'traceback':traceback,'injected_execution_error':original}
  exec(compile(ast.Module(body=defs,type_ignores=[]),'<actual-release-entry-definitions>','exec'),env)
  # Trace wrappers delegate to the actual implementations without replacing
  # release, emission, failure, timer, or cleanup decisions.
  actual_release=env['release_and_terminal'];actual_emit=env['emit_terminal_nonblocking']
  def release():
   calls.append(('release_and_terminal',))
   return actual_release()
  def emit(payload,until):
   calls.append(('emit_terminal_nonblocking',))
   return actual_emit(payload,until)
  env.update(release_and_terminal=release,emit_terminal_nonblocking=emit)
  if execution_error:
   # Synthetic trigger only; actual execution handler and COMPLETE finalbody.
   trigger=ast.Raise(exc=ast.Name(id='injected_execution_error',ctx=ast.Load()),cause=None)
   node=ast.Try(body=[trigger],handlers=outer.handlers,orelse=outer.orelse,finalbody=outer.finalbody)
   module=ast.fix_missing_locations(ast.Module(body=[node],type_ignores=[]))
  else:module=ast.Module(body=outer.finalbody,type_ignores=[])
  status=None;escaped=None
  try:exec(compile(module,'<actual-outer-finalization-entry>','exec'),env)
  except Exited as e:status=e.status
  except BaseException as e:escaped=e
  return {'state':s,'status':status,'escaped':escaped,'calls':calls,'output':bytes(output),'injected':injected}
 red=run(baseline,{1})
 assert red['escaped'] is red['injected'][1] and red['status'] is None
 assert not any(c[0] in ('release_and_terminal','unlock','close','emit_terminal_nonblocking','exit') for c in red['calls'])
 cases=[]
 scenarios=[
  ('initial_disarm',{1},False,False,True),
  ('initial_and_handler_disarm',{1,2},False,False,True),
  ('execution_then_disarm',{1},True,False,True),
  ('execution_and_three_disarm_faults',{1,2,3},True,False,True),
  ('expired_initial_and_handler_disarm',{1,2},False,True,True),
  ('unadmitted_initial_and_handler_disarm',{1,2},False,False,False)]
 for name,faults,execution_error,expired,admitted in scenarios:
  r=run(corrected,faults,execution_error=execution_error,expired=expired,admitted=admitted)
  s=r['state'];calls=r['calls']
  assert r['escaped'] is None and r['status']==1,(name,r)
  assert s['failure_latched'] and not s['passed']
  for op in ('release_and_terminal','unlock','close','emit_terminal_nonblocking','exit'):
   assert sum(c[0]==op for c in calls)==1,(name,op,calls)
  positions=[next(i for i,c in enumerate(calls) if c[0]==op) for op in ('release_and_terminal','unlock','close','emit_terminal_nonblocking','exit')]
  assert positions==sorted(positions) and calls[-1]==('exit',1)
  primary=s['primary_failure']
  if execution_error:
   assert primary['stage']=='execution' and 'ORIGINAL_EXECUTION_FAILURE' in primary['error']
   assert any(e['stage']=='execution timer disarm' and 'DISARM_FAULT_1' in e['error'] for e in s['secondary_failures'])
  else:
   assert primary['stage']=='finalization' and 'DISARM_FAULT_1' in primary['error']
  if 2 in faults and not execution_error:
   assert any(e['stage']=='finalization timer disarm' and 'DISARM_FAULT_2' in e['error'] for e in s['secondary_failures'])
  if execution_error and 3 in faults:
   assert any(e['stage']=='finalization' and 'DISARM_FAULT_2' in e['error'] for e in s['secondary_failures'])
   assert any(e['stage']=='finalization timer disarm' and 'DISARM_FAULT_3' in e['error'] for e in s['secondary_failures'])
  if expired:assert not r['output'] and not any(c[0]=='write' for c in calls)
  else:assert json.loads(r['output'])['passed'] is False
  cases.append({'name':name,'exit':1,'primary':primary,'secondary':s['secondary_failures'],
                'release_unlock_close_emit_exit_attempted':True,'passed':False})
 return {'baseline':'EXPECTED_RELEASE_BYPASS_REPRODUCED','corrected_cases':cases,
         'count':len(cases),'extraction':'complete actual outer.finalbody; actual handlers for execution trigger',
         'real_locks_signals_processes_files':0,'target_top_level_executed':False}
