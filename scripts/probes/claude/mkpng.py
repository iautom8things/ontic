import zlib, struct, sys
def png(path, w, h, pix):
    raw = b''.join(b'\x00' + b''.join(pix(x, y) for x in range(w)) for y in range(h))
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    data = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 9)) + chunk(b'IEND', b'')
    open(path, 'wb').write(data)
# 64x64: white background, red square in the middle, blue bar on top
def p(x, y):
    if y < 8: return b'\x00\x00\xff'
    if 16 <= x < 48 and 20 <= y < 52: return b'\xff\x00\x00'
    return b'\xff\xff\xff'
png(sys.argv[1] + '/probe.png', 64, 64, p)
# oversized: 9000x16 grey strip, to find Claude Code's dimension cap
png(sys.argv[1] + '/wide.png', 9000, 16, lambda x, y: b'\x80\x80\x80')
