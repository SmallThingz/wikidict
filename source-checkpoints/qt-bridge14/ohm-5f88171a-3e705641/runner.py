from pathlib import Path
import os,sys,json,hashlib
def dump(v):return json.dumps(v,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
def sig(b):return [len(b),hashlib.sha256(b).hexdigest()]
if sys.flags.optimize or not sys.flags.isolated or not sys.flags.no_site or not sys.dont_write_bytecode:raise RuntimeError('startup contract')
control=CONTROL
if sig(RUNNER)!=control['runner_pin']:raise ValueError('consumed runner pin')
base=UNPACK(READ_EXACT(control['borrowed_operator']),control['old_operator'])
if control['edit_encoding']!='base-copy-segments.v1':raise ValueError('edit encoding')
edits=[];previous=0
for offset,before,parts in control['edits']:
 if type(offset) is not int or offset<previous or before[0]<0 or offset+before[0]>len(base) or sig(base[offset:offset+before[0]])!=before:raise ValueError('source preimage')
 previous=offset+before[0];pieces=[]
 for part in parts:
  if isinstance(part,str):pieces.append(part.encode())
  else:
   if not isinstance(part,list) or len(part)!=2 or not all(type(v) is int for v in part):raise ValueError('copy range')
   at,length=part
   if at<0 or length<=0 or at+length>len(base):raise ValueError('copy bounds')
   pieces.append(base[at:at+length])
 edits.append((offset,before,b''.join(pieces)))
code=base
for offset,before,after in reversed(edits):code=code[:offset]+after+code[offset+before[0]:]
if sig(code)!=control['operator']:raise ValueError('operator pin')
shift=0;inverse=[]
for offset,before,after in edits:
 position=offset+shift
 if code[position:position+len(after)]!=after:raise ValueError('source postimage')
 inverse.append((position,len(after),base[offset:offset+before[0]]));shift+=len(after)-before[0]
restored=code
for position,length,old in reversed(inverse):restored=restored[:position]+old+restored[position+length:]
if restored!=base:raise ValueError('source inverse')
raw=UNPACK(READ_EXACT(control['borrowed_plan']),control['old_logical_plan'])
binding={'schema':'ohm.logical-plan.exact-base-top-level-overrides.v1','base':control['old_logical_plan'],'overrides':control['overrides']}
if sig(dump(binding))!=control['logical_plan_derivation']:raise ValueError('plan derivation')
P=json.loads(raw);P.update(control['overrides'])
if P['operator_pin']!=control['operator'] or P['root']!=TRUST['root']:raise ValueError('plan binding')
ns={'__name__':'ohm_distinct_borrowed_operator','__file__':__file__}
exec(compile(code,'ohm-distinct-heading-operator','exec',dont_inherit=True,optimize=0),ns)
ns.update(P=P,F=P['profile'],OUT=Path(P['root']),RUNNER=RUNNER,LAUNCHER=LAUNCHER,TRUST=TRUST,READ_EXACT=READ_EXACT,BORROWED_PLAN=control['old_logical_plan'],BORROW_REFS=[{'path':control[k]['path'],'bytes':control[k]['pin'][0],'sha256':control[k]['pin'][1]} for k in ('borrowed_operator','borrowed_plan')])
STATUS=ns['controller'](code,COMPRESSED) if MODE=='--bootstrap' else ns['dispatch'](MODE)
