
import struct, zlib, sys
W=H=int(sys.argv[2]) if len(sys.argv)>2 else 64
rows=[]
for y in range(H):
    row=b"\x00"
    for x in range(W):
        row += bytes((220,20,20)) if y < H//2 else bytes((20,40,220))
    rows.append(row)
raw=b"".join(rows)
def chunk(t,d): return struct.pack(">I",len(d))+t+d+struct.pack(">I",zlib.crc32(t+d)&0xffffffff)
png=b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",W,H,8,2,0,0,0))+chunk(b"IDAT",zlib.compress(raw))+chunk(b"IEND",b"")
open(sys.argv[1],"wb").write(png)
