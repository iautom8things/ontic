import zlib, struct, sys
def png(path, w=64, h=64):
    rows = []
    for y in range(h):
        row = b"\x00"
        for x in range(w):
            inside = 16 <= x < 48 and 16 <= y < 48
            row += bytes((220, 20, 20)) if inside else bytes((255, 255, 255))
        rows.append(row)
    raw = b"".join(rows)
    def chunk(t, d):
        c = struct.pack(">I", len(d)) + t + d
        return c + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    open(path, "wb").write(data)
png(sys.argv[1])
