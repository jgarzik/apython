# Differential tests for all 10 native Phase 1 C-accelerator modules:
# _uuid, _functools, _queue, _heapq, _bisect, _stat, _statistics,
# _opcode, _json, _elementtree.
import _bisect
import _elementtree
import _functools
import _heapq
import _json
import _opcode
import _queue
import _stat
import _statistics
import bisect
import copy
import dis
import functools
import heapq
import io
import json
import math
import pickle
import queue
import stat
import statistics
import sys
import uuid
import weakref
import xml.etree.ElementTree as ET

try:
    import _uuid
except ImportError:
    _uuid = None


# ============================================================================
# 1. _uuid
# ============================================================================
if sys.implementation.name == "apython":
    assert _uuid is not None
if _uuid is not None:
    raw, safe = _uuid.generate_time_safe()
    assert len(raw) == 16 and isinstance(raw, bytes)
    assert safe in (0, 1, None)
    assert isinstance(_uuid.has_uuid_generate_time_safe, int)
u1 = uuid.uuid1()
print("uuid1 version:", u1.version, len(u1.bytes))


# ============================================================================
# 2. _functools
# ============================================================================
def add3(a, b, c=10):
    return a + b * 10 + c * 100

p = _functools.partial(add3, 1, c=3)
print("partial:", p(2), p.func is add3, p.args, p.keywords)
p2 = _functools.partial(p, 2, c=4)
print("partial nested:", p2(), p2.args, p2.keywords)
p_copy = copy.copy(p)
p_deep = copy.deepcopy(p)
print("partial copy:", p_copy(2), p_deep(2))
p_wr = weakref.ref(p)
print("partial weakref:", p_wr() is p)
try:
    p.func = len
except AttributeError:
    print("partial unwritable: ok")

print("reduce:", _functools.reduce(lambda x, y: x + y, [1, 2, 3, 4]),
      _functools.reduce(lambda x, y: x + y, [], 99))

k = _functools.cmp_to_key(lambda a, b: (a > b) - (a < b))
print("cmp_to_key:", sorted([3, 1, 4, 1, 5], key=k))
try:
    hash(k(1))
except TypeError:
    print("cmp_to_key unhashable: ok")

calls = 0
@functools.lru_cache(maxsize=2, typed=True)
def sq(x):
    global calls
    calls += 1
    return x * x

print("lru:", sq(3), sq(3), sq(3.0), sq(4), sq(5), calls)
ci = sq.cache_info()
print("lru info:", ci.hits, ci.misses, ci.maxsize, ci.currsize, sq.cache_parameters())
sq.cache_clear()
print("lru cleared:", sq.cache_info().currsize)


# ============================================================================
# 3. _queue
# ============================================================================
sq_q = _queue.SimpleQueue()
print("squeue empty:", sq_q.empty(), sq_q.qsize())
try:
    sq_q.get_nowait()
except _queue.Empty:
    print("squeue Empty: ok")
sq_q.put(10)
sq_q.put_nowait(20)
print("squeue items:", sq_q.qsize(), sq_q.get(), sq_q.get(timeout=0.1), sq_q.empty())
sq_wr = weakref.ref(sq_q)
print("squeue weakref:", sq_wr() is sq_q)
print("queue uses native:", queue.SimpleQueue is _queue.SimpleQueue)


# ============================================================================
# 4. _heapq
# ============================================================================
h = [5, 3, 8, 1, 2]
_heapq.heapify(h)
print("heapq pop:", _heapq.heappop(h), _heapq.heapreplace(h, 4),
      _heapq.heappushpop(h, 0), _heapq.heappushpop(h, 9))
_heapq.heappush(h, -1)
print("heapq drain:", [_heapq.heappop(h) for _ in range(len(h))])
hmax = [3, 1, 4, 1, 5, 9]
_heapq._heapify_max(hmax)
print("heapq max:", _heapq._heappop_max(hmax), _heapq._heapreplace_max(hmax, 2))
print("heapq uses native:", heapq.heappush is _heapq.heappush)


# ============================================================================
# 5. _bisect
# ============================================================================
arr = [1, 2, 2, 2, 3, 5]
print("bisect:", _bisect.bisect_left(arr, 2), _bisect.bisect_right(arr, 2),
      _bisect.bisect_left(arr, 2, 2, 5), _bisect.bisect_right(arr, 2, 0, 3))
_bisect.insort_left(arr, 4)
_bisect.insort_right(arr, 2)
print("bisect insort:", arr)
pairs = [(1, "a"), (2, "b"), (4, "d")]
_bisect.insort_right(pairs, (3, "c"), key=lambda x: x[0])
print("bisect key:", pairs, _bisect.bisect_left(pairs, 3, key=lambda x: x[0]))
print("bisect uses native:", bisect.bisect_left is _bisect.bisect_left)


# ============================================================================
# 6. _stat
# ============================================================================
m = _stat.S_IFREG | 0o755
print("stat:", _stat.S_ISREG(m), _stat.S_ISDIR(m), oct(_stat.S_IMODE(m)),
      oct(_stat.S_IFMT(m)), _stat.filemode(m), _stat.filemode(_stat.S_IFDIR | 0o1777),
      _stat.filemode(_stat.S_IFLNK | 0o777))
print("stat uses native:", stat.filemode is _stat.filemode)


# ============================================================================
# 7. _statistics
# ============================================================================
vals = [0.001, 0.1, 0.25, 0.5, 0.75, 0.9, 0.999]
print("statistics:", [round(_statistics._normal_dist_inv_cdf(p, 0.0, 1.0), 8) for p in vals])
print("statistics shifted:", round(_statistics._normal_dist_inv_cdf(0.8413447460685429, 10.0, 2.0), 6))
print("statistics nan:", math.isnan(_statistics._normal_dist_inv_cdf(float("nan"), 0.0, 1.0)))
for bad_p in (0.0, 1.0, -0.5, 1.5):
    try:
        _statistics._normal_dist_inv_cdf(bad_p, 0.0, 1.0)
    except ValueError:
        pass
    else:
        print("statistics bad_p FAIL:", bad_p)
print("statistics inv_cdf:", round(statistics.NormalDist(100, 15).inv_cdf(0.95), 6))


# ============================================================================
# 8. _opcode
# ============================================================================
print("opcode:",
      _opcode.stack_effect(dis.opmap["LOAD_CONST"], 0),
      _opcode.stack_effect(dis.opmap["BINARY_OP"], 0),
      _opcode.stack_effect(dis.opmap["CALL"], 3),
      _opcode.stack_effect(dis.opmap["POP_JUMP_IF_FALSE"], 10, jump=True),
      _opcode.stack_effect(dis.opmap["POP_JUMP_IF_FALSE"], 10, jump=False),
      _opcode.stack_effect(dis.opmap["FOR_ITER"], 10, jump=True),
      _opcode.stack_effect(dis.opmap["FOR_ITER"], 10, jump=False),
      _opcode.stack_effect(dis.opmap["FOR_ITER"], 10),
      _opcode.get_specialization_stats())


# ============================================================================
# 9. _json
# ============================================================================
print("json funcs:",
      _json.encode_basestring('a"b\\c\n\u20ac\U0001f40d'),
      _json.encode_basestring_ascii('a"b\\c\n\u20ac\U0001f40d'),
      _json.scanstring('"hi\\n\\u20ac\\ud83d\\udc0d"rest', 1))
obj = {"b": [1, 2.5, True, False, None, "\U0001f40d"], "a": {"nested": "ok"}}
s = json.dumps(obj, sort_keys=True)
print("json roundtrip:", s, json.loads(s) == obj)
print("json speedups:",
      json.decoder.scanstring is _json.scanstring,
      json.encoder.c_encode_basestring is _json.encode_basestring,
      json.encoder.c_encode_basestring_ascii is _json.encode_basestring_ascii,
      json.encoder.c_make_encoder is _json.make_encoder,
      json.scanner.c_make_scanner is _json.make_scanner)
try:
    json.dumps([float("nan")], allow_nan=False)
except ValueError:
    print("json allow_nan=False: ok")


# ============================================================================
# 10. _elementtree
# ============================================================================
print("et uses native:", ET.Element is _elementtree.Element,
      ET.SubElement is _elementtree.SubElement,
      ET.TreeBuilder is _elementtree.TreeBuilder,
      ET.XMLParser is _elementtree.XMLParser,
      ET.ParseError is _elementtree.ParseError)

root = ET.Element("root", {"id": "1"}, extra="yes")
c1 = ET.SubElement(root, "item", attrib={"k": "v"})
c1.text = "hello "
c1.tail = "tail1"
c2 = ET.SubElement(root, "item")
c2.text = "world"
print("et basic:", root.tag, len(root), root.get("id"), root.get("extra"),
      sorted(root.keys()), list(root.itertext()),
      [e.tag for e in root.findall("item")], root.findtext("item"))
print("et tostring:", ET.tostring(root, encoding="unicode"))

# Deepcopy, pickle, weakref
rc = copy.deepcopy(root)
rp = pickle.loads(pickle.dumps(root))
print("et copy/pickle:", ET.tostring(rc, encoding="unicode") == ET.tostring(root, encoding="unicode"),
      ET.tostring(rp, encoding="unicode") == ET.tostring(root, encoding="unicode"))
e_wr = weakref.ref(root)
print("et weakref:", e_wr() is root)

# XMLParser + namespaces + pull parser flush
xml_doc = '<ns:doc xmlns:ns="urn:x"><ns:a k="1">hi</ns:a></ns:doc>'
pp = ET.XMLPullParser(("start", "end", "start-ns", "end-ns"))
for ch in xml_doc:
    pp.feed(ch)
pp.flush()
pp.close()
evs = [(ev, val.tag if isinstance(val, ET.Element) else val) for ev, val in pp.read_events()]
print("et pull:", evs)

# ParseError attributes
try:
    ET.fromstring("<bad><unclosed></bad>")
except ET.ParseError as err:
    print("et parseerror:", isinstance(err, SyntaxError), err.code > 0, err.position)
