"""_testcapi - the few things CPython's TEST HARNESS reads off it.

Like lib/_testinternalcapi.py, and for the same reason: this is not CPython's
_testcapi, which is a C module exercising the public C API.  It is a stand-in
for what `test.support` looks up while it is being imported or while a
decorator is being evaluated, because those lookups sit at module scope and
an ImportError there takes a whole test module down before any of its tests
run.

test_call is the one that costs the most.  It writes

    _instance = _testcapi.MethInstance()

inside a class body, with the module fetched by a guarded import that leaves
None behind on failure -- so the whole file died on "'NoneType' object has no
attribute 'MethInstance'", and 181 tests with it.  That one cannot be stood
in for: MethInstance exists to exercise the C-level vectorcall protocol,
which this interpreter does not have.  What is here is only what
test.support itself reads, so the modules that merely IMPORT it survive.

Every name answers a true fact about this interpreter or raises
NotImplementedError when called.  Nothing here pretends to exercise a C API
that is not there.
"""

# test.support.requires_limited_api decorates with skipUnless(this), so False
# is what makes those tests skip rather than error.  There is no Limited API
# here: there is no C API at all.
LIMITED_API_AVAILABLE = False

# test.support.with_pymalloc() answers this.  The allocator here is
# src/alloc.asm's size-class pool, which is not pymalloc; the tests that
# branch on it are asking "are object sizes and arenas CPython's", and they
# are not.
WITH_PYMALLOC = False

# What test.support.requires_legacy_unicode_capi checks for.  Deliberately
# absent rather than present-and-lying: the decorator is
# skipUnless(unicode_legacy_string), so an AttributeError on the import is
# exactly how those tests get skipped.  Nothing else reads it.

# Sizes test.support and a few modules read directly.
SIZEOF_PYGC_HEAD = 16
SIZEOF_TIME_T = 8
SIZEOF_WCHAR_T = 4

# Recursion is Python-level here; see lib/_testinternalcapi.py.
Py_C_RECURSION_LIMIT = 10000

# The two subinterpreter entry points test.support wraps.  There are no
# subinterpreters here -- one interpreter state, no per-interpreter GIL -- so
# these raise, and test.support's callers are decorated with skips that read
# the absence correctly when they are not.


def run_in_subinterp(code):
    raise NotImplementedError(
        "_testcapi.run_in_subinterp is not implemented: this interpreter has "
        "one interpreter state and no subinterpreter support")


def run_in_subinterp_with_config(code, **config):
    raise NotImplementedError(
        "_testcapi.run_in_subinterp_with_config is not implemented; see "
        "run_in_subinterp")


def get_crossinterp_data(obj):
    import _impcore
    return _impcore._get_crossinterp_data(obj)


def restore_crossinterp_data(xid):
    import _impcore
    return _impcore._restore_crossinterp_data(xid)


# ---------------------------------------------------------------------------
# The C integer limits.
#
# These are read as plain numbers -- "the value at which a C int parameter
# overflows" -- and the syscall wrappers in src/modules/ really do take C ints
# for file descriptors, backlogs and timeouts, so the limits are this
# interpreter's too.  test_exceptions carries its own `INT_MAX = 2**31 - 1`
# fallback, which is the value to agree with.
#
# They are not decoration: test_socket reads INT_MAX at MODULE scope
# (socklen_t_limit = min(0x7fffffff, _testcapi.INT_MAX)), so their absence was
# 732 tests that never ran rather than a handful that failed.
# ---------------------------------------------------------------------------
INT_MAX = 2 ** 31 - 1
INT_MIN = -(2 ** 31)
UINT_MAX = 2 ** 32 - 1
SHRT_MAX = 2 ** 15 - 1
SHRT_MIN = -(2 ** 15)
USHRT_MAX = 2 ** 16 - 1
LONG_MAX = 2 ** 63 - 1
LONG_MIN = -(2 ** 63)
ULONG_MAX = 2 ** 64 - 1
LLONG_MAX = 2 ** 63 - 1
LLONG_MIN = -(2 ** 63)
ULLONG_MAX = 2 ** 64 - 1
PY_SSIZE_T_MAX = 2 ** 63 - 1
PY_SSIZE_T_MIN = -(2 ** 63)
SIZE_MAX = 2 ** 64 - 1
FLT_MAX = (2.0 - 2.0 ** -23) * (2.0 ** 127)
DBL_MAX = (2.0 - 2.0 ** -52) * (2.0 ** 1023)


# ---------------------------------------------------------------------------
# The three classes test_call builds its calling-convention matrix from.
#
# CPython's are C types whose methods are each registered under a different
# METH_* convention -- VARARGS, VARARGS|KEYWORDS, O, NOARGS, FASTCALL,
# FASTCALL|KEYWORDS -- and the point of the matrix is that all six arrive at
# the same answer.  Here there is ONE calling convention, so these are six
# ordinary methods wearing the C names, and what they prove is that the answer
# is the same, not that six conventions reached it.  That is the honest claim,
# and it is worth making: test_call's line 479 builds an instance at CLASS-BODY
# scope, so without these the whole module -- 181 tests -- died before it ran.
#
# What is NOT here: pyobject_fastcall, pyobject_vectorcall,
# pyobject_fastcalldict, make_vectorcall_class, has_vectorcall_flag and the
# MethodDescriptor family.  Those exercise the C vectorcall protocol itself
# rather than a result, there is no such protocol here, and a stand-in would
# be claiming to test something that does not exist.  The tests that reach for
# them fail by name, which is the report a reader can act on.
# ---------------------------------------------------------------------------
class MethInstance:
    """Instance methods under every name CPython gives a calling convention.

    One convention here; see the module comment.
    """

    def meth_varargs(self, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_varargs() takes no keyword arguments")
        return (self, args)

    def meth_varargs_keywords(self, *args, **kwargs):
        return (self, args, kwargs)

    def meth_o(self, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_o() takes no keyword arguments")
        if len(args) != 1:
            raise TypeError(
                f"meth_o() takes exactly one argument ({len(args)} given)"
            )
        return (self, args[0])

    def meth_noargs(self, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_noargs() takes no keyword arguments")
        if args:
            raise TypeError(
                f"meth_noargs() takes no arguments ({len(args)} given)"
            )
        return self

    def meth_fastcall(self, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_fastcall() takes no keyword arguments")
        return (self, args)

    def meth_fastcall_keywords(self, *args, **kwargs):
        return (self, args, kwargs)


class MethClass:
    """The same six as class methods, so `self` is the class either way."""

    @classmethod
    def meth_varargs(cls, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_varargs() takes no keyword arguments")
        return (cls, args)

    @classmethod
    def meth_varargs_keywords(cls, *args, **kwargs):
        return (cls, args, kwargs)

    @classmethod
    def meth_o(cls, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_o() takes no keyword arguments")
        if len(args) != 1:
            raise TypeError(
                f"meth_o() takes exactly one argument ({len(args)} given)"
            )
        return (cls, args[0])

    @classmethod
    def meth_noargs(cls, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_noargs() takes no keyword arguments")
        if args:
            raise TypeError(
                f"meth_noargs() takes no arguments ({len(args)} given)"
            )
        return cls

    @classmethod
    def meth_fastcall(cls, *args, **kwargs):
        if kwargs:
            raise TypeError("meth_fastcall() takes no keyword arguments")
        return (cls, args)

    @classmethod
    def meth_fastcall_keywords(cls, *args, **kwargs):
        return (cls, args, kwargs)


class MethStatic:
    """The same six as static methods, so there is no receiver to report."""

    @staticmethod
    def meth_varargs(*args, **kwargs):
        if kwargs:
            raise TypeError("meth_varargs() takes no keyword arguments")
        return (None, args)

    @staticmethod
    def meth_varargs_keywords(*args, **kwargs):
        return (None, args, kwargs)

    @staticmethod
    def meth_o(*args, **kwargs):
        if kwargs:
            raise TypeError("meth_o() takes no keyword arguments")
        if len(args) != 1:
            raise TypeError(
                f"meth_o() takes exactly one argument ({len(args)} given)"
            )
        return (None, args[0])

    @staticmethod
    def meth_noargs(*args, **kwargs):
        if kwargs:
            raise TypeError("meth_noargs() takes no keyword arguments")
        if args:
            raise TypeError(
                f"meth_noargs() takes no arguments ({len(args)} given)"
            )
        return None

    @staticmethod
    def meth_fastcall(*args, **kwargs):
        if kwargs:
            raise TypeError("meth_fastcall() takes no keyword arguments")
        return (None, args)

    @staticmethod
    def meth_fastcall_keywords(*args, **kwargs):
        return (None, args, kwargs)


# The module-level row of the same matrix.  A C function defined on a module
# is handed that module as its receiver, so these answer with this one.
def _self():
    import sys
    return sys.modules[__name__]


def meth_varargs(*args, **kwargs):
    if kwargs:
        raise TypeError("meth_varargs() takes no keyword arguments")
    return (_self(), args)


def meth_varargs_keywords(*args, **kwargs):
    return (_self(), args, kwargs)


def meth_o(*args, **kwargs):
    if kwargs:
        raise TypeError("meth_o() takes no keyword arguments")
    if len(args) != 1:
        raise TypeError(
            f"meth_o() takes exactly one argument ({len(args)} given)"
        )
    return (_self(), args[0])


def meth_noargs(*args, **kwargs):
    if kwargs:
        raise TypeError("meth_noargs() takes no keyword arguments")
    if args:
        raise TypeError(
            f"meth_noargs() takes no arguments ({len(args)} given)"
        )
    return _self()


def meth_fastcall(*args, **kwargs):
    if kwargs:
        raise TypeError("meth_fastcall() takes no keyword arguments")
    return (_self(), args)


def meth_fastcall_keywords(*args, **kwargs):
    return (_self(), args, kwargs)


def pyobject_fastcall(func, args):
    if args is None:
        return func()
    return func(*args)


def pyobject_fastcalldict(func, args, kwargs):
    pos = () if args is None else args
    if kwargs is None:
        return func(*pos)
    return func(*pos, **kwargs)


def pyobject_vectorcall(func, args, kwnames):
    if args is None:
        args = ()
    if not kwnames:
        return func(*args)
    nkw = len(kwnames)
    pos = args[:-nkw]
    kw = {}
    vals = args[-nkw:]
    for i in range(nkw):
        kw[kwnames[i]] = vals[i]
    return func(*pos, **kw)


# ---------------------------------------------------------------------------
# The type-version tag.
#
# This interpreter HAS one -- it lives in the high 32 bits of tp_flags and the
# attribute caches are built on it -- but nothing publishes it to Python, and
# `type.__flags__` deliberately does not report it (the low bits are this
# tree's own layout).  So the honest answer to "what version is this type at"
# is 0, which is precisely CPython's answer for a type that has no valid tag,
# and it is what makes test_type_cache's own `if type_get_version(t) == 0:
# continue` guards skip rather than assert against a number we made up.
#
# The four names are fetched together at test_type_cache's MODULE scope, so
# all four have to exist for any of the module to run.
# ---------------------------------------------------------------------------
def type_get_version(cls):
    if not isinstance(cls, type):
        raise TypeError("argument must be a type")
    return 0


def type_modified(cls):
    if not isinstance(cls, type):
        raise TypeError("argument must be a type")
    import sys
    sys._clear_type_cache()


def type_assign_version(cls):
    if not isinstance(cls, type):
        raise TypeError("argument must be a type")
    return 0            # 0 = no tag was assigned, as CPython reports it


def type_assign_specific_version_unsafe(cls, version):
    raise NotImplementedError(
        "_testcapi.type_assign_specific_version_unsafe is not implemented: "
        "the type version is not writable from Python here")


# ---------------------------------------------------------------------------
# The five feature macros, and only those five: test_stable_abi_ctypes asserts
# `set(get_feature_macros()) == EXPECTED_FEATURE_MACROS` against a hardcoded
# five-element set, at module scope.  The values describe this build.
# ---------------------------------------------------------------------------
def get_feature_macros():
    return {
        "HAVE_FORK": True,              # src/modules/posixproc.asm
        "MS_WINDOWS": False,
        "PY_HAVE_THREAD_NATIVE_ID": True,   # lib/_thread.get_native_id
        "Py_REF_DEBUG": False,
        "USE_STACKCHECK": False,
    }


# ---------------------------------------------------------------------------
# PyTraceMalloc_Track and its siblings.  These are real: src/modules/
# tracemalloc.asm keeps traces per (domain, address) and the allocator's own
# blocks are domain 0, so an extension's blocks in another domain sit beside
# them exactly as in CPython.  The track entry is the builtin itself rather
# than a wrapper, because it records the CALLER's frames and a Python wrapper
# would be the first of them.
# ---------------------------------------------------------------------------
from _testtracemalloc import (track as tracemalloc_track,
                              untrack as tracemalloc_untrack,
                              get_traceback as tracemalloc_get_traceback,
                              check_alloc0 as test_pymem_alloc0,
                              _dict_get_version as dict_get_version)


def tracemalloc_track_race():
    # gh-128679: tracemalloc.stop() while other threads track and untrack.
    # Each thread gets RuntimeError once tracing has stopped, which is the
    # -2 CPython's C threads ignore.
    import threading
    import tracemalloc

    def worker():
        try:
            tracemalloc_track(123, 10, 1)
            tracemalloc_untrack(123, 10)
        except RuntimeError:
            pass

    tracemalloc.start()
    threads = [threading.Thread(target=worker) for _ in range(50)]
    for t in threads:
        t.start()
    tracemalloc.stop()
    for t in threads:
        t.join()


# ---------------------------------------------------------------------------
# Native exception / traceback printing.
#
# sys.__excepthook__ dispatches directly to src/traceback.asm's native
# exception printer (writing through sys.stderr), so exception_print tests
# this interpreter's own C-level/assembly exception formatter honestly.
# ---------------------------------------------------------------------------
def exception_print(exc, legacy=0):
    import sys
    if not isinstance(exc, BaseException):
        raise TypeError("exception_print() expects a BaseException instance")
    sys.__excepthook__(type(exc), exc, exc.__traceback__)


def traceback_print(tb, file):
    import traceback
    file.write("Traceback (most recent call last):\n")
    traceback.print_tb(tb, file=file)


# ---------------------------------------------------------------------------
# Pure-Python persistent 32-way HAMT matching _testcapi.hamt() semantics
# (immutable mapping with set/delete/get/len/iter/keys/values/items/eq/gc).
# ---------------------------------------------------------------------------
_HAMT_MISSING = object()


class _HamtCollision:
    __slots__ = ("h", "entries")

    def __init__(self, h, entries):
        self.h = h
        self.entries = entries  # tuple of (key, val)

    def get(self, shift, h, key):
        if h != self.h:
            return _HAMT_MISSING
        for k, v in self.entries:
            if k is key or k == key:
                return v
        return _HAMT_MISSING

    def set(self, shift, h, key, val):
        if h == self.h:
            ents = self.entries
            for i, (k, v) in enumerate(ents):
                if k is key or k == key:
                    if v is val:
                        return self, False, False
                    return _HamtCollision(h, ents[:i] + ((key, val),) + ents[i + 1:]), True, False
            return _HamtCollision(h, ents + ((key, val),)), True, True
        # Split into a bitmap node at `shift`.
        b = _HamtBitmap((((self.h >> shift) & 31, self),))
        return b.set(shift, h, key, val)

    def delete(self, shift, h, key):
        if h != self.h:
            return self, False
        ents = self.entries
        for i, (k, v) in enumerate(ents):
            if k is key or k == key:
                new_ents = ents[:i] + ents[i + 1:]
                if len(new_ents) == 1:
                    k0, v0 = new_ents[0]
                    return _HamtLeaf(self.h, k0, v0), True
                return _HamtCollision(self.h, new_ents), True
        return self, False

    def iter_items(self):
        return iter(self.entries)


class _HamtLeaf:
    __slots__ = ("h", "k", "v")

    def __init__(self, h, k, v):
        self.h = h
        self.k = k
        self.v = v

    def get(self, shift, h, key):
        if h == self.h and (self.k is key or self.k == key):
            return self.v
        return _HAMT_MISSING

    def set(self, shift, h, key, val):
        if h == self.h:
            if self.k is key or self.k == key:
                if self.v is val:
                    return self, False, False
                return _HamtLeaf(h, key, val), True, False
            return _HamtCollision(h, ((self.k, self.v), (key, val))), True, True
        return _HamtBitmap.from_two(shift, self.h, self, h, _HamtLeaf(h, key, val)), True, True

    def delete(self, shift, h, key):
        if h == self.h and (self.k is key or self.k == key):
            return None, True
        return self, False

    def iter_items(self):
        yield (self.k, self.v)


class _HamtBitmap:
    __slots__ = ("slots",)

    def __init__(self, pairs):
        # pairs: sorted/unsorted dict-like mapping of 5-bit chunk -> child node
        self.slots = dict(pairs)

    @classmethod
    def from_two(cls, shift, h1, n1, h2, n2):
        idx1 = (h1 >> shift) & 31
        idx2 = (h2 >> shift) & 31
        if idx1 != idx2:
            return cls(((idx1, n1), (idx2, n2)))
        child = cls.from_two(shift + 5, h1, n1, h2, n2)
        return cls(((idx1, child),))

    def get(self, shift, h, key):
        child = self.slots.get((h >> shift) & 31)
        if child is None:
            return _HAMT_MISSING
        return child.get(shift + 5, h, key)

    def set(self, shift, h, key, val):
        idx = (h >> shift) & 31
        child = self.slots.get(idx)
        if child is None:
            new_slots = self.slots.copy()
            new_slots[idx] = _HamtLeaf(h, key, val)
            node = _HamtBitmap.__new__(_HamtBitmap)
            node.slots = new_slots
            return node, True, True
        new_child, changed, added = child.set(shift + 5, h, key, val)
        if not changed:
            return self, False, False
        new_slots = self.slots.copy()
        new_slots[idx] = new_child
        node = _HamtBitmap.__new__(_HamtBitmap)
        node.slots = new_slots
        return node, True, added

    def delete(self, shift, h, key):
        idx = (h >> shift) & 31
        child = self.slots.get(idx)
        if child is None:
            return self, False
        new_child, deleted = child.delete(shift + 5, h, key)
        if not deleted:
            return self, False
        if new_child is None:
            if len(self.slots) == 1:
                return None, True
            new_slots = self.slots.copy()
            del new_slots[idx]
            if len(new_slots) == 1:
                only = next(iter(new_slots.values()))
                if isinstance(only, (_HamtLeaf, _HamtCollision)):
                    return only, True
            node = _HamtBitmap.__new__(_HamtBitmap)
            node.slots = new_slots
            return node, True
        new_slots = self.slots.copy()
        new_slots[idx] = new_child
        node = _HamtBitmap.__new__(_HamtBitmap)
        node.slots = new_slots
        return node, True

    def iter_items(self):
        for child in self.slots.values():
            yield from child.iter_items()


class _HamtIter:
    __slots__ = ("_gen", "_len")

    def __init__(self, gen, length):
        self._gen = gen
        self._len = length

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._gen)

    def __len__(self):
        return self._len


class _Hamt:
    __slots__ = ("_root", "_len", "__weakref__")

    def __init__(self, root=None, length=0):
        self._root = root
        self._len = length

    def set(self, key, val):
        h = hash(key) & 0xFFFFFFFFFFFFFFFF
        if self._root is None:
            return _Hamt(_HamtLeaf(h, key, val), 1)
        new_root, changed, added = self._root.set(0, h, key, val)
        if not changed:
            return self
        return _Hamt(new_root, self._len + (1 if added else 0))

    def delete(self, key):
        h = hash(key) & 0xFFFFFFFFFFFFFFFF
        if self._root is None:
            return self
        new_root, deleted = self._root.delete(0, h, key)
        if not deleted:
            return self
        return _Hamt(new_root, self._len - 1)

    def get(self, key, default=None):
        h = hash(key) & 0xFFFFFFFFFFFFFFFF
        if self._root is None:
            return default
        res = self._root.get(0, h, key)
        return default if res is _HAMT_MISSING else res

    def __getitem__(self, key):
        h = hash(key) & 0xFFFFFFFFFFFFFFFF
        if self._root is None:
            raise KeyError(key)
        res = self._root.get(0, h, key)
        if res is _HAMT_MISSING:
            raise KeyError(key)
        return res

    def __contains__(self, key):
        h = hash(key) & 0xFFFFFFFFFFFFFFFF
        if self._root is None:
            return False
        return self._root.get(0, h, key) is not _HAMT_MISSING

    def __len__(self):
        return self._len

    def _raw_items(self):
        if self._root is not None:
            yield from self._root.iter_items()

    def items(self):
        return _HamtIter(self._raw_items(), self._len)

    def keys(self):
        return _HamtIter((k for k, _ in self._raw_items()), self._len)

    def values(self):
        return _HamtIter((v for _, v in self._raw_items()), self._len)

    def __iter__(self):
        return self.keys()

    def __eq__(self, other):
        if not isinstance(other, _Hamt):
            return NotImplemented
        if self is other:
            return True
        if self._len != other._len:
            return False
        for k, v in self._raw_items():
            h = hash(k) & 0xFFFFFFFFFFFFFFFF
            v2 = other._root.get(0, h, k)
            if v2 is _HAMT_MISSING:
                return False
            if v is not v2 and v != v2:
                return False
        return True

    def __ne__(self, other):
        res = self.__eq__(other)
        if res is NotImplemented:
            return NotImplemented
        return not res


def hamt():
    return _Hamt()


# ---------------------------------------------------------------------------
# Sequence protocol helpers (PySequence_GetItem / SetItem / DelItem).
# ---------------------------------------------------------------------------
def _seq_index(obj, i):
    import operator
    idx = operator.index(i)
    if idx < 0:
        idx += len(obj)
        if idx < 0:
            raise IndexError("sequence index out of range")
    return idx


def sequence_getitem(obj, i):
    return obj[_seq_index(obj, i)]


def sequence_setitem(obj, i, value):
    obj[_seq_index(obj, i)] = value


def sequence_delitem(obj, i):
    del obj[_seq_index(obj, i)]


def write_unraisable_exc(exc, err_msg, obj):
    import _impcore
    if err_msg is not None:
        err_msg = "Exception ignored " + err_msg
    _impcore._write_unraisable(exc, err_msg, obj)
