import pickle
import zlib

# 1. Invalid init options raise ValueError (not zlib.error)
for fn in (lambda: zlib.compressobj(1, zlib.DEFLATED, 0),
           lambda: zlib.decompressobj(-1),
           lambda: zlib.decompressobj().flush(0),
           lambda: zlib.decompressobj().decompress(b"", -1)):
    try:
        fn()
    except ValueError:
        pass
    else:
        raise AssertionError("expected ValueError")

# 2. Compress / Decompress / _ZlibDecompressor are not picklable
for obj in (zlib.compressobj(), zlib.decompressobj(), zlib._ZlibDecompressor()):
    try:
        pickle.dumps(obj)
    except TypeError:
        pass
    else:
        raise AssertionError(f"expected TypeError pickling {type(obj)}")

# 3. zdict compression & decompression (zlib header and raw)
zdict = b"the quick brown fox jumps over the lazy dog"
text = b"the quick brown fox " * 50
co = zlib.compressobj(zdict=zdict)
comp = co.compress(text) + co.flush()
do = zlib.decompressobj(zdict=zdict)
assert do.decompress(comp) + do.flush() == text

co_raw = zlib.compressobj(wbits=-15, zdict=zdict)
comp_raw = co_raw.compress(text) + co_raw.flush()
do_raw = zlib.decompressobj(wbits=-15, zdict=zdict)
assert do_raw.decompress(comp_raw) + do_raw.flush() == text

try:
    zlib._ZlibDecompressor(-15, "notbytes")
except TypeError:
    pass
else:
    raise AssertionError("expected TypeError for non-bytes zdict")

# 4. Compress.copy() and Decompress.copy()
c1 = zlib.compressobj()
p1 = c1.compress(b"hello ")
c2 = c1.copy()
out1 = p1 + c1.compress(b"world") + c1.flush()
out2 = p1 + c2.compress(b"there") + c2.flush()
assert zlib.decompress(out1) == b"hello world"
assert zlib.decompress(out2) == b"hello there"

d1 = zlib.decompressobj()
head = d1.decompress(out1[:8])
d2 = d1.copy()
assert head + d1.decompress(out1[8:]) + d1.flush() == b"hello world"
assert head + d2.decompress(out1[8:]) + d2.flush() == b"hello world"

# 5. Decompress.flush() with large unconsumed_tail (>16 KiB)
big = (b"0123456789abcdef" * 2048)
big_c = zlib.compress(big)
d3 = zlib.decompressobj()
first = d3.decompress(big_c, 100)
rest = d3.flush()
assert first + rest == big, (len(first), len(rest), len(big))

# 6. _ZlibDecompressor max_length=0 and EOFError
zd = zlib._ZlibDecompressor()
assert zd.decompress(big_c[:50], max_length=0) == b""
part = zd.decompress(b"", 10)
assert len(part) == 10
all_out = part + zd.decompress(big_c[50:])
assert all_out == big
assert zd.eof
try:
    zd.decompress(b"more")
except EOFError:
    pass
else:
    raise AssertionError("expected EOFError after stream end")

print("OK")
