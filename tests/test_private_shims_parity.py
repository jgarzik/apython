"""Verify private C-accelerator module shims and type contracts vs CPython 3.12."""

import _collections
import _csv
import _hashlib
import _md5
import _operator
import _sha1
import _sha2
import csv
import io
import itertools


# 1. _csv.Reader / _csv.Writer
r = csv.reader([])
w = csv.writer(io.StringIO())
print("csv_types:", isinstance(r, _csv.Reader), isinstance(w, _csv.Writer))
for tp in (_csv.Reader, _csv.Writer):
    try:
        tp()
        print("csv_init:", tp.__name__, "ALLOWED")
    except TypeError:
        print("csv_init:", tp.__name__, "TypeError")

# 2. _operator exports
print("op_call:", _operator.call(lambda x, y=2: x + y, 3, y=4))
print("op_countOf:", _operator.countOf([1, 2, 1, 3, 1], 1))
print("op_indexOf:", _operator.indexOf([10, 20, 30], 20))
print("op_length_hint:", _operator.length_hint([1, 2, 3]), _operator.length_hint(iter([]), 7))
print("op_itemgetter:", _operator.itemgetter(1, 0)("ab"))
class Box:
    def __init__(self, x): self.x = x
    def add(self, y): return self.x + y
print("op_attrgetter:", _operator.attrgetter("x")(Box(9)))
print("op_methodcaller:", _operator.methodcaller("add", 5)(Box(9)))

# 3. _collections._count_elements
d = {}
_collections._count_elements(d, "abracadabra")
print("count_elements:", sorted(d.items()))

# 4. _md5 / _sha1 / _sha2 / _hashlib
print("hash_types:", _md5.MD5Type is type(_md5.md5()),
      _sha1.SHA1Type is type(_sha1.sha1()),
      isinstance(_hashlib._constructors, type(int.__dict__)),
      "sha256" in _hashlib._constructors.values())
for tp in (_md5.MD5Type, _sha1.SHA1Type, _sha2.SHA224Type, _sha2.SHA256Type,
           _sha2.SHA384Type, _sha2.SHA512Type):
    try:
        tp()
        print("hash_init:", tp.__name__, "ALLOWED")
    except TypeError:
        print("hash_init:", tp.__name__, "TypeError")

# 5. itertools immutability (base immutable, subclass mutable)
imm_ok = True
for name in ("accumulate", "batched", "chain", "combinations",
             "combinations_with_replacement", "compress", "count", "cycle",
             "dropwhile", "filterfalse", "groupby", "islice", "pairwise",
             "permutations", "product", "repeat", "starmap", "takewhile",
             "zip_longest"):
    tp = getattr(itertools, name)
    try:
        tp._x = 1
        imm_ok = False
    except TypeError:
        pass
print("itertools_immutable:", imm_ok)

class MyChain(itertools.chain):
    pass
MyChain.tag = "ok"
print("itertools_subclass_mutable:", MyChain.tag)
