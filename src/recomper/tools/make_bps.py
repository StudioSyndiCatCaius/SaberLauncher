"""make_bps.py <source> <target> <out.bps>

Creates a BPS patch (source -> target). Game packs use it so a pack never ships ROM-derived files:
the user's own ROM is the source and SaberRecomper rebuilds the target from it (src/bps.odin).
Greedy encoder: SourceRead when the bytes line up, SourceCopy from an 8-byte hash index of the
source, TargetCopy from an index of the target so far, otherwise literal TargetRead.
"""
import sys, zlib

K = 8

def num(out, n):
    while True:
        x = n & 0x7F
        n >>= 7
        if n == 0:
            out.append(0x80 | x)
            return
        out.append(x)
        n -= 1

def signed(out, n):
    num(out, (abs(n) << 1) | (1 if n < 0 else 0))

def index(data):
    idx = {}
    for i in range(0, len(data) - K + 1):
        idx.setdefault(data[i:i + K], i)
    return idx

def match_len(a, ai, b, bi):
    n = 0
    while ai + n < len(a) and bi + n < len(b) and a[ai + n] == b[bi + n]:
        n += 1
    return n

def encode(src, tgt):
    out = bytearray(b"BPS1")
    num(out, len(src)); num(out, len(tgt)); num(out, 0)
    sidx = index(src)
    tidx = {}
    src_rel = tgt_rel = 0
    lit = bytearray()
    stats = {"sread": 0, "scopy": 0, "tcopy": 0, "lit": 0}

    def flush():
        nonlocal lit
        if lit:
            num(out, ((len(lit) - 1) << 2) | 1)
            out.extend(lit)
            stats["lit"] += len(lit)
            lit = bytearray()

    t = 0
    while t < len(tgt):
        best = (0, None, 0)
        n = match_len(src, t, tgt, t) if t < len(src) else 0
        if n >= 4:
            best = (n, "sread", t)
        key = tgt[t:t + K]
        if len(key) == K:
            s = sidx.get(key)
            if s is not None:
                n = match_len(src, s, tgt, t)
                if n > best[0]:
                    best = (n, "scopy", s)
            s = tidx.get(key)
            if s is not None:
                n = match_len(tgt[:t], s, tgt, t)  # only fully written bytes
                if n > best[0]:
                    best = (n, "tcopy", s)
        n, kind, off = best
        if n < K and kind != "sread":
            kind = None
        if kind is None:
            if len(key) == K:
                tidx.setdefault(key, t)
            lit.append(tgt[t])
            t += 1
            continue
        flush()
        if kind == "sread":
            num(out, ((n - 1) << 2) | 0)
        elif kind == "scopy":
            num(out, ((n - 1) << 2) | 2)
            signed(out, off - src_rel)
            src_rel = off + n
        else:
            num(out, ((n - 1) << 2) | 3)
            signed(out, off - tgt_rel)
            tgt_rel = off + n
        stats[kind] += n
        for i in range(t, min(t + n, len(tgt) - K + 1)):
            tidx.setdefault(tgt[i:i + K], i)
        t += n
    flush()
    for crc in (zlib.crc32(src), zlib.crc32(tgt)):
        out += crc.to_bytes(4, "little")
    out += zlib.crc32(out).to_bytes(4, "little")
    return bytes(out), stats

if __name__ == "__main__":
    src = open(sys.argv[1], "rb").read()
    tgt = open(sys.argv[2], "rb").read()
    patch, stats = encode(src, tgt)
    open(sys.argv[3], "wb").write(patch)
    print(f"{sys.argv[3]}: {len(patch)} bytes for a {len(tgt)} byte target; {stats}")
