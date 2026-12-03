import array
import io
import marshal
import sys

# 1. Incremental marshal.load() (ROADMAP Open Defect #1)
buf = io.BytesIO()
items = (1, "abc", b"def", 1.5, (2, "a", ["b", b"c"]))
positions = []
for item in items:
    marshal.dump(item, buf)
    buf.write(b"0123")
    positions.append(buf.tell())

buf.seek(0)
for item, pos in zip(items, positions):
    got = marshal.load(buf)
    assert got == item, (got, item)
    assert buf.read(4) == b"0123"
    assert buf.tell() == pos, (buf.tell(), pos)

# Custom stream with read(0) + readinto(buf)
class CustomStream:
    def __init__(self, data):
        self._data = data
        self._pos = 0
    def read(self, n=-1):
        if n < 0:
            chunk = self._data[self._pos:]
            self._pos = len(self._data)
            return chunk
        chunk = self._data[self._pos:self._pos + n]
        self._pos += len(chunk)
        return chunk
    def readinto(self, b):
        n = min(len(b), len(self._data) - self._pos)
        b[:n] = self._data[self._pos:self._pos + n]
        self._pos += n
        return n

raw = marshal.dumps("first") + marshal.dumps([1, 2, 3])
cs = CustomStream(raw)
assert marshal.load(cs) == "first"
assert marshal.load(cs) == [1, 2, 3]
assert cs._pos == len(raw)

# 2. BadReader whose readinto returns too much data -> ValueError
class BadReader(io.BytesIO):
    def readinto(self, b):
        n = super().readinto(b)
        if n is not None and n > 4:
            n += 10**6
        return n

for val in (1.0, 1j, b"0123456789", "0123456789"):
    try:
        marshal.load(BadReader(marshal.dumps(val)))
        assert False, f"expected ValueError for {val!r}"
    except ValueError:
        pass

# 3. Buffer objects: bytearray, memoryview, array.array
for obj, expected in (
    (bytearray(b"hello"), b"hello"),
    (memoryview(b"world"), b"world"),
    (array.array("B", [1, 2, 3, 4]), b"\x01\x02\x03\x04"),
):
    assert marshal.loads(marshal.dumps(obj)) == expected

# 4. StopIteration round-trip
assert marshal.loads(marshal.dumps(StopIteration)) is StopIteration

# 5. Unnormalized TYPE_LONG -> ValueError
for bad in (
    b"l\x02\x00\x00\x00\x00\x00\x00\x00",
    b"l\xfe\xff\xff\xff\x00\x00\x00\x00",
    b"l\x01\x00\x00\x00\x00\x80",
):
    try:
        marshal.loads(bad)
        assert False, f"expected ValueError for {bad!r}"
    except ValueError:
        pass

# 6. Recursion limit (MAX_MARSHAL_STACK_DEPTH = 2000)
head = last = []
for _ in range(2000 - 2):
    last.append([0])
    last = last[-1]
data = marshal.dumps(head)
new_head = marshal.loads(data)
assert len(new_head) == 1
last.append([0])
try:
    marshal.dumps(head)
    assert False, "expected ValueError for excessive recursion"
except ValueError:
    pass

# 7. Version < 3 disables FLAG_REF and string interning
s = sys.intern("this is a unique interned test string 98765")
s_v4 = marshal.loads(marshal.dumps(s, 4))
assert s_v4 == s and s_v4 is s
s_v2 = marshal.loads(marshal.dumps(s, 2))
assert s_v2 == s and s_v2 is not s

obj = b"abcde" * 3
pair = (obj, obj)
d4 = marshal.dumps(pair, 4)
d2 = marshal.dumps(pair, 2)
assert len(d2) > len(d4)
p4 = marshal.loads(d4)
p2 = marshal.loads(d2)
assert p4[0] is p4[1]
assert p2[0] is not p2[1]

# 8. Deterministic set / frozenset marshalling
s1 = {("Spam", 0), ("Spam", 1), ("Spam", 2), ("Spam", 3)}
s2 = {("Spam", 3), ("Spam", 2), ("Spam", 1), ("Spam", 0)}
assert marshal.dumps(s1) == marshal.dumps(s2)
assert marshal.dumps(frozenset(s1)) == marshal.dumps(frozenset(s2))

print("PASS")
