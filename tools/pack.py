"""Pack sorted KAI1 records into seekable blocks."""
from struct import pack
import zlib

def indexed(raw):
    if not raw.startswith(b'WIKBLB08\1'):
        raise ValueError('Expected a language WikiBlob')
    p = raw.index(0,raw.index(0,9)+1)+1
    header = b'WIKBLB09' + raw[8:p]
    rows, names, block, payload = (bytearray() for _ in range(4))
    offsets = []
    def flush():
        offsets.append(len(payload))
        payload.extend(zlib.compress(block,6))
        block.clear()
    while p < len(raw):
        q = raw.index(0,p)+1
        title = raw[p:q]
        p = q
        size = 0
        for shift in range(0,28,7):
            b = raw[p]
            p += 1
            size |= (b&127)<<shift
            if b < 128: break
        if not raw.startswith(b'KAI1',p) or size>64<<20 or p+size>len(raw):
            raise ValueError('Invalid Kaikki record')
        if block and len(block)+size>65536: flush()
        rows.extend(pack('<III',len(names),len(offsets),len(block)))
        names.extend(title)
        block.extend(raw[p:p+size])
        p += size
    if block: flush()
    prefix = header + pack('<II',len(rows)//12,len(offsets))
    start = len(prefix) + len(rows) + 4*(len(offsets)+1) + len(names)
    offsets.append(len(payload))
    table = b''.join(pack('<I',start+x) for x in offsets)
    return b''.join((prefix,rows,table,names,payload))

if __name__=='__main__':
    import sys
    sys.stdout.buffer.write(indexed(sys.stdin.buffer.read()))
