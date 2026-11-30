import os,sys,json,gzip,base64,hashlib,stat,io,zlib
def sig(b):return [len(b),hashlib.sha256(b).hexdigest()]
def read_exact(r):
 expected=r['pin'][0]
 if type(expected) is not int or not 0<=expected<=131072:raise ValueError('operand bound')
 fd=os.open(r['path'],os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK);first=None;out=None
 try:
  a=os.fstat(fd)
  if not stat.S_ISREG(a.st_mode) or a.st_size!=r['pin'][0]:raise ValueError('operand type/size')
  chunks=[];left=a.st_size+1
  while left:
   b=os.read(fd,min(left,65536))
   if not b:break
   chunks.append(b);left-=len(b)
  out=b''.join(chunks);z=os.fstat(fd)
  if (a.st_dev,a.st_ino,a.st_size,a.st_mtime_ns,a.st_ctime_ns)!=(z.st_dev,z.st_ino,z.st_size,z.st_mtime_ns,z.st_ctime_ns) or sig(out)!=r['pin']:raise ValueError('operand changed/pin')
 except BaseException as e:first=e
 finally:
  try:os.close(fd)
  except BaseException as e:
   if first is None:first=e
   else:first.operand_close_error=type(e).__name__
 if first is not None:raise first
 return out
def unpack(b,pin):
 if type(pin[0]) is not int or not 0<=pin[0]<=131072:raise ValueError('decoded operand bound')
 with gzip.GzipFile(fileobj=io.BytesIO(b)) as f:raw=f.read(pin[0]+1)
 if sig(raw)!=pin:raise ValueError('decoded operand pin')
 return raw
def dump(v):return json.dumps(v,sort_keys=True,separators=(',',':'),ensure_ascii=False).encode()
def main():
 if sys.flags.optimize or not sys.flags.isolated or not sys.flags.no_site or not sys.dont_write_bytecode:raise RuntimeError('isolated nonoptimized no-site -B required')
 trust=json.loads(sys.argv[1]);mode=sys.argv[2];root=trust['root']
 if type(trust['control'][0]) is not int or not 0<trust['control'][0]<=16384:raise ValueError('bundle storage bound')
 fragments=trust['fragments']
 if len(fragments)!=2 or any(type(p[0]) is not int or not 0<=p[0]<=cap for p,cap in zip(fragments,(12288,4096))) or sum(p[0] for p in fragments)!=trust['control'][0]:raise ValueError('fragment bounds')
 if mode=='--bootstrap':
  v=os.environ['OHM_BRIDGE_REVIEW_CONTROL']
  if len(v)!=4*((trust['control'][0]+2)//3):raise ValueError('transport size')
  compressed=base64.b64decode(v,validate=True)
 else:
  compressed=b''.join(read_exact({'path':root+'/'+name,'pin':p}) for name,p in zip(('control.json.gz','run.py'),fragments))
 if sig(compressed)!=trust['control'] or sig(compressed[:12288])!=fragments[0] or sig(compressed[12288:])!=fragments[1]:raise ValueError('bundle transport pin')
 base=unpack(read_exact(trust['dictionary']),trust['dictionary_raw'])
 dictionary=dump(base.decode())[1:-1]
 expected=trust['bundle_raw'][0]
 if type(expected) is not int or not 0<=expected<=131072:raise ValueError('bundle decode bound')
 decoder=zlib.decompressobj(-15,zdict=dictionary)
 raw=decoder.decompress(compressed,expected+1)
 if not decoder.eof or decoder.unused_data or decoder.unconsumed_tail or sig(raw)!=trust['bundle_raw']:raise ValueError('bundle decode pin')
 if len(raw)<8:raise ValueError('bundle frame')
 size=int.from_bytes(raw[:4],'little');end=4+size
 if end+4>len(raw) or int.from_bytes(raw[end:end+4],'little')!=len(raw)-end-4:raise ValueError('bundle frame lengths')
 control=json.loads(raw[4:end]);runner=raw[end+4:]
 if control['borrowed_operator']!=trust['dictionary'] or control['old_operator']!=trust['dictionary_raw']:raise ValueError('dictionary binding')
 if not isinstance(control['edits'],list) or len(control['edits'])>128:raise ValueError('edit count')
 for edit in control['edits']:
  if not isinstance(edit,list) or len(edit)!=3:raise ValueError('edit shape')
  offset,length=edit[:2]
  if type(offset) is not int or type(length) is not int or offset<0 or length<0 or offset+length>len(base):raise ValueError('derived preimage bound')
  edit[1]=sig(base[offset:offset+length])
 if sig(dump(control))!=trust['control_raw'] or sig(runner)!=trust['runner']:raise ValueError('logical control/runner pin')
 if control['runner_pin']!=trust['runner'] or sig(control['launcher_source'].encode())!=trust['launcher']:raise ValueError('consumed loader binding')
 ns={'__name__':'ohm_verified_runner','__file__':root+'/run.py','TRUST':trust,'MODE':mode,'CONTROL':control,'COMPRESSED':compressed,'RUNNER':runner,'LAUNCHER':control['launcher_source'],'READ_EXACT':read_exact,'UNPACK':unpack}
 exec(compile(runner,root+'/run.py','exec',dont_inherit=True,optimize=0),ns)
 return int(ns['STATUS'])
status=70
try:status=main()
except BaseException as error:
 try:
  os.set_blocking(2,False);os.write(2,('BOUND_RUNNER_FAILURE '+type(error).__name__+'\n').encode()[:256])
 except BaseException:pass
os._exit(status)
