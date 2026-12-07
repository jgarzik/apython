import abc
import binascii
import configparser
import functools
import hashlib
import json.decoder
import pkgutil
import quopri
import re
import struct
import sys
import threading
import warnings

# 1. sre Unicode \w / \b across Hiragana, Katakana, CJK, Arabic digits, fractions
for s in ("さよなら", "ありがとう", "漢字123", "٠١٢٣", "½"):
    print("uni_word:", bool(re.match(r"^\w+$", s)), bool(re.search(r"\b\w+\b", s)))
print("comb not word:", bool(re.match(r"\w", "\u0300")))

# 2. sre Pattern.sub with functools.partial (and configparser legacy interpolation)
p = re.compile(r"%\(([^)]+)\)s")
def _rep(mapping, m):
    return mapping[m.group(1)]
print("re.sub partial:", p.sub(functools.partial(_rep, {"x": "OK"}), "val=%(x)s"))

# 3. sre Pattern.match pos overflow raises OverflowError (before str/bytes check)
try:
    json.decoder.py_scanstring(b"xxx", sys.maxsize + 1)
    print("sre pos overflow: NO ERROR")
except OverflowError:
    print("sre pos overflow: OverflowError")
except TypeError as e:
    print("sre pos overflow: TypeError", e)

# 4. hashlib thread safety under concurrent updates
h = hashlib.sha1()
chunk_unit = b"swineflu"
data = chunk_unit * 20000
expected = hashlib.sha1(data * 4).hexdigest()
def _worker(step):
    i = 0
    while i < len(data):
        h.update(data[i:i + step])
        i += step
threads = [threading.Thread(target=_worker, args=(len(data) // (10 ** k),)) for k in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()
print("hashlib threaded eq:", h.hexdigest() == expected)

# 5. binascii / quopri double-equals and 76-col line boundary
print("qp ==:", binascii.a2b_qp(b"123==four"), binascii.a2b_qp(b"123==3Dfour"), binascii.a2b_qp(b"123===four"))
line76 = b"y" * 76
print("qp 76 exact:", quopri.encodestring(line76) == line76)
line77 = b"y" * 77
print("qp 77 wraps:", quopri.encodestring(line77) == b"y" * 75 + b"=\nyy")

# 6. struct pack_into / unpack_from negative offset out-of-range error messages
buf = bytearray(10)
for label, fn, want in [
    ("pack -2", lambda: struct.pack_into("<I", buf, -2, 123), "no space to pack 4 bytes at offset -2"),
    ("pack -11", lambda: struct.pack_into("<B", buf, -11, 123), "offset -11 out of range for 10-byte buffer"),
    ("unpack -2", lambda: struct.unpack_from("<I", buf, -2), "not enough data to unpack 4 bytes at offset -2"),
    ("unpack -11", lambda: struct.unpack_from("<B", buf, -11), "offset -11 out of range for 10-byte buffer"),
]:
    try:
        fn()
        print("struct:", label, "NO ERROR")
    except struct.error as e:
        print("struct:", label, want in str(e))

# 7. abc.__spec__ and warnings.__spec__ are populated (needed by pyclbr)
print("abc spec ok:", abc.__spec__ is not None)
print("warnings spec ok:", warnings.__spec__ is not None)
