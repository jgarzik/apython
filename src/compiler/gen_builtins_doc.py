#!/usr/bin/env python3
"""Generate src/builtins_doc.asm -- __text_signature__ and __doc__ for builtins.

Run from the repository root with CPython 3.12:

    python3 src/compiler/gen_builtins_doc.py > src/builtins_doc.asm

Harvests __text_signature__ and __doc__ directly from CPython 3.12's own
builtins, core builtin types, and native stdlib modules into a sorted rodata
table looked up via binary search by (owner_cstr, name_cstr).
"""
import ast
import builtins
import collections
import ctypes
import functools
import _functools
import gc
import importlib
import inspect
import itertools
import operator
import json
import math
import cmath
import mmap
import os
import posix
import re
import signal
import _socket
import sqlite3
import _stat
import _struct
import _thread
import sys
import time
import types
import unicodedata
import zlib
import array
import _bisect
import _csv
import _datetime
import _heapq
import _io
import errno
import _blake2
import _hashlib
import _sre
import _curses
import _pickle
import _contextvars
import _decimal
import _zoneinfo
import _queue
import _random
import grp
import pwd
import resource
import spwd
import weakref

if sys.version_info[:2] != (3, 12):
    sys.exit("must be run under CPython 3.12; got %s" % sys.version.split()[0])

entries = {}  # (owner, name) -> (sig_or_None, doc_or_None, arity, required, spec)

# How CPython words a wrong argument count, which depends on how the function
# parses its arguments: the BAR_* styles builtins/doc.asm defines.
STYLES = (
    (r"takes no arguments \(40 given\)", 1),
    (r"takes exactly one argument \(40 given\)", 2),
    (r"expected at most (\d+) arguments?, got 40", 3),
    (r"takes at most (\d+) arguments? \(40 given\)", 4),
    (r"expected (\d+) arguments?, got 40", 5),
    (r"takes exactly (\d+) arguments? \(40 given\)", 6),
)
# No limit to ask for and an effect instead, or not the same in every 3.12.
NOT_ASKED = {"print", "breakpoint", "getunicodeinternedsize"}
# Crashes, ends or stops the process, or changes how it runs, with none.
NOT_ASKED_WITH_NONE = {
    "_exit", "abort", "exit", "fork", "forkpty", "pause", "input", "setsid",
    "_sigsegv", "_sigabrt", "_sigfpe", "_stack_overflow", "_read_null",
    "_fatal_error_c_thread", "_fatal_error", "interrupt_main", "enable",
    "disable", "dump_traceback",
}


def arity_of(name, call):
    """What calling with far too many arguments says: a style, and above it
    the limit.  The style has BAR_NO_KEYWORDS and BAR_BARE in it where they
    hold."""
    if name in NOT_ASKED or call is None:
        return 0
    refusal = 0
    try:
        call(zzz=1)
    except TypeError as e:
        if str(e).endswith(" takes no keyword arguments"):
            refusal = 64
    except BaseException:
        pass
    # A method bound to its object names itself with less than one that is not.
    if refusal and isinstance(call, functools.partial):
        bound = getattr(call.args[0], name, None)
    else:
        bound = call
    try:
        if refusal:
            bound(zzz=1)
    except TypeError as e:
        if str(e).startswith(name + "()"):
            refusal = 64 | 128
    except BaseException:
        pass
    try:
        call(*[None] * 40)
    except TypeError as e:
        text = str(e)
    except BaseException:
        return refusal if refusal & 128 else 0
    else:
        return refusal if refusal & 128 else 0
    for pattern, style in STYLES:
        # Only the first two say whose method it is; one of the others that
        # does, deque.rotate, words its own.
        m = re.search(r"%s%s(?:\(\))? %s$" % (r"(?:^|\.)" if style < 3 else "^",
                                             re.escape(name), pattern), text)
        if not m and style in (4, 6):
            m = re.search("^function " + pattern + "$", text)
            unnamed = 32
        else:
            unnamed = 0
        if m:
            return unnamed | style | refusal | (int(m.group(1)) if m.groups() else style - 1) << 8
    return refusal if refusal & 128 else 0


def required_of(sig):
    """The positional parameters a text signature has no default for, or
    None when it does not parse."""
    try:
        params = list(inspect.signature(
            eval("lambda %s: 0" % re.sub(r"\$\w+, ?/?,? ?|\$\w+", "", sig[1:-1],
                                         count=1))).parameters.values())
    except (SyntaxError, NameError, ValueError):
        return None
    return [p.name for p in params
            if p.default is p.empty and p.kind in (p.POSITIONAL_ONLY,
                                                   p.POSITIONAL_OR_KEYWORD)]


def fewest_of(name, call, sig, arity):
    """How few arguments it takes, with BAR_AT_LEAST_POS or BAR_EXACTLY_POS
    in the next byte when it words that so, and the names of those when its
    complaint names the one that is missing; None for what is not known."""
    if arity & 31 not in (3, 4) or name in NOT_ASKED:
        return None, None
    names = required_of(sig) if sig else None
    if names == []:
        return 0, None
    if names is None and (name in NOT_ASKED_WITH_NONE
                          or isinstance(call, functools.partial)):
        return None, None
    asked = []
    while True:
        try:
            call(*[object()] * len(asked))
        except TypeError as e:
            text = str(e)
        except BaseException:
            break
        else:
            break
        if not asked:
            m = re.search(r"at least (\d+) arguments?\b", text)
            if m:
                return int(m.group(1)), None
            m = re.search(r"^%s\(\) takes (at least|exactly) (\d+) positional "
                          r"arguments? \(0 given\)$" % re.escape(name), text)
            if m:
                return (int(m.group(2))
                        + (2 if m.group(1) == "exactly" else 1) * 256), None
        m = re.search(r"^%s\(\) missing required argument '(\w+)' \(pos %d\)$"
                      % (re.escape(name), len(asked) + 1), text)
        if not m:
            break
        if names:               # nothing more is asked: it might do something
            return len(names), ",".join(names)
        asked.append(m.group(1))
    return (len(asked), ",".join(asked)) if asked else (None, None)


# Functions with keywords but no text signature.
UNSIGNED = {
    "getsizeof": "(object, default=None)",
}


def spec_of(name, call, sig, arity):
    """What a ClinicSpec says of it, (fname, forname, posonly, minpos, maxpos,
    required, total, names from posonly up), or None unless CPython's own
    refusals of an unknown keyword are what clinic_bind would make of that."""
    sig = sig or UNSIGNED.get(name)
    if not sig or call is None or arity & 64 or name in NOT_ASKED:
        return None
    try:
        args = ast.parse("def f%s: 0" % re.sub(
            r"<[^<>]*>", "0", re.sub(r"\$\w+, ?/?,? ?|\$\w+", "", sig,
                                     count=1))).body[0].args
    except SyntaxError:
        return None
    if args.vararg or args.kwarg:
        return None
    posonly = len(args.posonlyargs)
    maxpos = posonly + len(args.args)
    minpos = maxpos - len(args.defaults)
    total = maxpos + len(args.kwonlyargs)
    required = maxpos + args.kw_defaults.count(None)
    names = [a.arg for a in args.args + args.kwonlyargs]
    if not names or total > 32 or None in args.kw_defaults[required - maxpos:]:
        return None
    for fname, forname in (name + "()",) * 2, ("function", "this function"):
        spec = fname, forname, posonly, minpos, maxpos, required, total, names
        for count in *range(total + 1), 40:
            try:
                call(*[None] * count, zzz=1)
            except TypeError as e:
                # Some convert what they were given before they look further.
                if str(e) != refusal_of(spec, count) and not re.search(
                        r"'NoneType' object|, not None(Type)?$", str(e)):
                    break
            except BaseException:
                break
            else:
                break
        else:
            return spec
    return None


def refusal_of(spec, count):
    """clinic_bind's message for that many arguments and zzz=1."""
    fname, forname, posonly, minpos, maxpos, required, total, names = spec

    def plural(n):
        return "" if n == 1 else "s"
    if count + 1 > total:
        return "%s takes at most %d %sargument%s (%d given)" % (
            fname, total, "" if count else "keyword ", plural(total), count + 1)
    if count > maxpos:
        if not maxpos:
            return "%s takes no positional arguments" % fname
        return "%s takes %s %d positional argument%s (%d given)" % (
            fname, "at most" if minpos < maxpos else "exactly", maxpos,
            plural(maxpos), count)
    fewest = min(posonly, minpos)
    if count < fewest:
        return "%s takes %s %d positional argument%s (%d given)" % (
            fname, "at least" if fewest < maxpos else "exactly", fewest,
            plural(fewest), count)
    for i in range(max(count, posonly), total):
        if i < minpos or maxpos <= i < required:
            return "%s missing required argument '%s' (pos %d)" % (
                fname, names[i - posonly], i + 1)
    return "'zzz' is an invalid keyword argument for %s" % forname


def takes_defining_class(obj):
    """Whether a C method asked for the class that defines it: METH_METHOD in
    the ml_flags of its PyMethodDef, which is the fifth word of the object."""
    if not isinstance(obj, (types.MethodDescriptorType,
                            types.ClassMethodDescriptorType)):
        return False
    method = ctypes.c_void_p.from_address(id(obj) + 40).value
    return bool(ctypes.c_int.from_address(method + 16).value & 0x200)


def record(owner, name, obj, call=None):
    sig = getattr(obj, "__text_signature__", None)
    doc = getattr(obj, "__doc__", None)
    if not isinstance(sig, str):
        sig = None
    if not isinstance(doc, str):
        doc = None
    arity = arity_of(name, call)
    if takes_defining_class(obj):
        arity |= 1 << 48        # BAR_DEFINING_BIT
    if sig is None and doc is None and not arity:
        return
    key = (owner, name)
    if key not in entries:
        fewest, required = fewest_of(name, call, sig, arity)
        if fewest is not None:
            arity |= fewest + 1 << 32
        entries[key] = (sig, doc, arity, required,
                        spec_of(name, call, sig, arity))


# 1. Builtins module (owner = "")
record("", "builtins", builtins)
for name in sorted(dir(builtins)):
    obj = getattr(builtins, name)
    record("", name, obj, obj if isinstance(obj, types.BuiltinFunctionType) else None)

# 2. Core builtin types and their methods/descriptors (owner = tp.__name__)
core_types = [
    *(t for t in vars(itertools).values()
      if isinstance(t, type) and t.__module__ == "itertools"),
    operator.itemgetter, operator.attrgetter, operator.methodcaller,
    _hashlib.HASH, _hashlib.HASHXOF, _hashlib.HMAC,
    _blake2.blake2b, _blake2.blake2s,
    object, type, int, bool, float, complex, str, bytes, bytearray,
    list, tuple, dict, set, frozenset, range, slice, memoryview,
    reversed, enumerate, zip, filter, map,
    types.FunctionType, types.MethodType, types.BuiltinFunctionType,
    types.MethodDescriptorType, types.WrapperDescriptorType,
    types.MethodWrapperType, classmethod, staticmethod, property, super,
    BaseException, Exception, OSError, SyntaxError, ImportError,
    StopIteration, AttributeError, NameError, KeyError, UnicodeError,
    UnicodeDecodeError, UnicodeEncodeError, UnicodeTranslateError,
    BaseExceptionGroup, ExceptionGroup,
    types.CodeType, types.FrameType, types.TracebackType,
    types.GeneratorType, types.CoroutineType, types.AsyncGeneratorType,
    types.ModuleType, types.CellType,
    type({}.keys()), type({}.values()), type({}.items()),
    types.GenericAlias, types.UnionType,
    type(None), type(Ellipsis), type(NotImplemented),
    array.array, collections.deque, _io.FileIO, _io.BytesIO,
    _io._IOBase, _io._RawIOBase, _io._BufferedIOBase, _io._TextIOBase,
    _io.BufferedReader, _io.BufferedWriter, _io.BufferedRandom,
    _io.BufferedRWPair, _io.TextIOWrapper, _io.StringIO,
    _io.IncrementalNewlineDecoder,
    _functools._lru_cache_wrapper, _functools.partial,
    types.MappingProxyType, types.SimpleNamespace,
    types.ClassMethodDescriptorType, types.GetSetDescriptorType,
    types.MemberDescriptorType,
    re.Pattern, re.Match, type(re.compile("").scanner("")),
    _curses.window,
    _pickle.Pickler, _pickle.Unpickler, _pickle.PickleBuffer,
    _csv.Dialect, _csv.Reader, _csv.Writer,
    _datetime.timedelta, _datetime.date, _datetime.time,
    _datetime.datetime, _datetime.tzinfo, _datetime.timezone,
    type(_datetime.date.min.isocalendar()),
    _contextvars.Context, _contextvars.ContextVar, _contextvars.Token,
    _decimal.Decimal, _decimal.Context, type(_decimal.localcontext()),
    type(_decimal.Context().flags).__mro__[1], _zoneinfo.ZoneInfo,
    _random.Random, _queue.SimpleQueue, _struct.Struct, _io._TextIOBase,
    type(zlib.compressobj()), type(zlib.decompressobj()),
    type(_hashlib.openssl_md5()), collections.OrderedDict,
    collections.defaultdict,
]



class _Sequence:
    def __getitem__(self, index):
        raise IndexError


class _Proxied:
    def __call__(self):
        pass


async def _coroutine():
    pass


async def _async_generator():
    yield


_proxied = _Proxied()
_awaited, _agen = _coroutine(), _async_generator()
_helpers = [_awaited.__await__(), _agen.asend(None), _agen.athrow(ValueError),
            anext(_agen, None)]
core_types += [type(obj) for obj in [
    iter([]), reversed([]), iter(()), iter(""), iter("\u0100"), iter(b""),
    iter(bytearray()), iter(memoryview(b"")), iter(range(0)),
    iter(range(1 << 70)), iter(set()), iter({}), iter({}.values()),
    iter({}.items()), reversed({}), reversed({}.values()),
    reversed({}.items()), iter(collections.OrderedDict()), iter(_Sequence()),
    iter(int, 0), iter(list[int]), iter(collections.deque()),
    reversed(collections.deque()), weakref.ref(_proxied),
    weakref.proxy(_proxied), weakref.proxy(set()), *_helpers]]
for obj in (_helpers[3], _helpers[2], _helpers[1], _awaited):
    obj.close()
core_types += [type(_thread.allocate_lock()), _thread.RLock, posix.DirEntry,
               unicodedata.UCD]
# Types that only their modules' functions make.
for mname in "_asyncio", "_curses_panel", "_dbm", "_gdbm", "_lsprof":
    importlib.import_module(mname)
core_types += sorted((tp for tp in object.__subclasses__()
                      if tp.__module__ in ("_asyncio", "_curses_panel", "_dbm",
                                           "_gdbm", "_lsprof")
                      and not issubclass(tp, types.ModuleType)),
                     key=lambda tp: (tp.__module__, tp.__name__))
# The struct sequences, which have no other mark in common.
core_types += sorted((tp for tp in tuple.__subclasses__()
                      if "n_sequence_fields" in tp.__dict__),
                     key=lambda tp: (tp.__module__, tp.__name__))

# An instance of each type whose methods can be asked how many arguments
# they take.
_raw = _io.BytesIO
instances = [
    object(), int, 1, 1.5, 1j, "", b"", bytearray(), [], (), {}, set(),
    frozenset(), range(1), slice(1), memoryview(b""), iter([]), Exception(),
    ImportError(), OSError(), ExceptionGroup("", [ValueError()]),
    (x for x in ()), array.array("i"), collections.deque(), _raw(),
    _io.BufferedReader(_raw()), _io.BufferedWriter(_raw()),
    _io.BufferedRandom(_raw()), _io.BufferedRWPair(_raw(), _raw()),
    _io.TextIOWrapper(_raw()), _io.StringIO(),
    _io.IncrementalNewlineDecoder(None, False), _io.FileIO("/dev/null"),
    functools.lru_cache(len), functools.partial(len),
    types.MappingProxyType({}), re.compile(""), re.match("", ""),
    _pickle.Pickler(_raw()), _pickle.Unpickler(_raw()),
    _pickle.PickleBuffer(b""), _csv.reader([]), _csv.writer(_raw()),
    _datetime.timedelta(), _datetime.date.min, _datetime.time(),
    _datetime.datetime.min, _datetime.timezone.utc, _datetime.tzinfo(),
    {}.keys(), {}.values(), {}.items(),
    _contextvars.Context(), _contextvars.ContextVar("x"),
    _decimal.Decimal(), _decimal.Context(), _decimal.localcontext(),
    _zoneinfo.ZoneInfo("UTC"),
    _random.Random(), _queue.SimpleQueue(), _struct.Struct("i"),
    zlib.compressobj(), zlib.decompressobj(), _hashlib.openssl_md5(),
    _blake2.blake2b(), _blake2.blake2s(),
    collections.OrderedDict(), collections.defaultdict(),
]


def method_call(tp, attr, val):
    """The method `attr` of `tp`, on something it can be called with."""
    if isinstance(val, (classmethod, staticmethod, types.ClassMethodDescriptorType)):
        return getattr(tp, attr)
    if isinstance(val, types.MethodDescriptorType):
        for obj in instances:
            if type(obj) is tp:
                return functools.partial(val, obj)
        for obj in instances:
            if isinstance(obj, tp):
                return functools.partial(val, obj)
    return None


for tp in core_types:
    tname = tp.__name__
    # A module has the plain name, or another type here does.
    if tname in ("time", "array") or tp is _decimal.Context:
        tname = "%s.%s" % (tp.__module__, tname)
    record("", tname, tp)
    for attr in sorted(tp.__dict__.keys()):
        try:
            val = tp.__dict__[attr]
        except Exception:
            continue
        record(tname, attr, val, method_call(tp, attr, val))

# Also record descriptors on all remaining builtin classes (e.g. exception subclasses)
for name in sorted(dir(builtins)):
    obj = getattr(builtins, name)
    if not isinstance(obj, type):
        continue
    tname = obj.__name__
    for attr in sorted(obj.__dict__.keys()):
        try:
            val = obj.__dict__[attr]
        except Exception:
            continue
        record(tname, attr, val)

# 3. Native stdlib modules (owner = module name)
native_mods = [
    ("posix", posix),
    ("os", posix),
    ("sys", sys),
    ("math", math),
    ("cmath", cmath),
    ("time", time),
    ("itertools", itertools),
    ("functools", functools),
    ("_functools", _functools),
    ("_io", _io),
    ("io", _io),
    ("zlib", zlib),
    ("gc", gc),
    ("errno", errno),
    ("_stat", _stat),
    ("_struct", _struct),
    ("_bisect", _bisect),
    ("_csv", _csv),
    ("_datetime", _datetime),
    ("_heapq", _heapq),
    ("_signal", importlib.import_module("_signal")),
    ("signal", signal),
    ("_socket", _socket),
    ("_sre", _sre),
    ("unicodedata", unicodedata),
    ("mmap", mmap),
    ("_hashlib", _hashlib),
    ("array", array),
    ("_sqlite3", sqlite3),
    ("_pickle", _pickle),
    ("decimal", _decimal),
]
for mname in """_json _operator _collections _thread _weakref binascii select
        _codecs _queue _string marshal fcntl resource termios _ssl _asyncio
        pyexpat _bz2 _lzma _elementtree _statistics _blake2 _md5 _sha1 _sha2
        _sha3 _abc _ast _imp _symtable _tracemalloc _warnings _locale
        _posixsubprocess faulthandler atexit _typing grp pwd syslog readline
        _curses _curses_panel _sqlite3 _opcode _contextvars _zoneinfo
        _random _posixshmem _multiprocessing _crypt _dbm _gdbm _uuid spwd
        audioop _lsprof _ctypes _multibytecodec _codecs_cn _codecs_hk
        _codecs_iso2022 _codecs_jp _codecs_kr _codecs_tw
        ossaudiodev""".split():
    try:
        native_mods.append((mname, importlib.import_module(mname)))
    except ImportError:
        pass
for mname, mod in native_mods:
    for attr in sorted(dir(mod)):
        try:
            val = getattr(mod, attr)
        except Exception:
            continue
        if callable(val):
            record(mname, attr, val,
                   val if isinstance(val, types.BuiltinFunctionType) else None)

# Build deduplicated string pool
str_pool = {}
str_list = []


def intern_str(s):
    if s is None:
        return "0"
    b = s.encode("utf-8")
    if b not in str_pool:
        lbl = f"bdoc_s_{len(str_list)}"
        str_pool[b] = lbl
        str_list.append((lbl, b))
    return str_pool[b]


sorted_keys = sorted(entries.keys(), key=lambda kv: (kv[0].encode("utf-8"), kv[1].encode("utf-8")))

rows = []
specs = {}  # a row of words -> its label
for owner, name in sorted_keys:
    sig, doc, arity, required, spec = entries[(owner, name)]
    if spec is not None:
        *words, names = spec
        spec = (intern_str(words[0]), intern_str(words[1]),
                *map(str, words[2:]), *map(intern_str, names))
        spec = specs.setdefault(spec, "bdoc_p_%d" % len(specs))
    rows.append((intern_str(owner), intern_str(name), intern_str(sig), intern_str(doc), arity,
                 intern_str(required), spec or "0"))

out = []
w = out.append

w("; builtins_doc.asm - Generated __text_signature__ and __doc__ table for builtins")
w("; GENERATED by src/compiler/gen_builtins_doc.py from CPython 3.12. Do not edit.")
w("")
w('%include "macros.inc"')
w("")
w("extern ap_strcmp")
w("")
w('%include "builtindoc.inc"')
w("")
w("section .text")
w("")
w(";; ============================================================================")
w(";; builtin_doc_lookup(rdi = owner_cstr, rsi = name_cstr) -> rax = row* or 0")
w(";; Binary search over builtins_doc_table sorted lexicographically by (owner, name).")
w(";; ============================================================================")
w("global builtin_doc_lookup")
w("DEF_FUNC builtin_doc_lookup, 8          ; + 5 pushes = 48, 16-aligned")
w("    push rbx")
w("    push r12")
w("    push r13")
w("    push r14")
w("    push r15")
w("")
w("    mov r12, rdi                        ; target owner")
w("    mov r13, rsi                        ; target name")
w("    xor r14d, r14d                      ; lo = 0")
w("    mov r15, BUILTINS_DOC_COUNT         ; hi = N")
w("")
w(".bdl_loop:")
w("    cmp r14, r15")
w("    jge .bdl_miss")
w("    lea rbx, [r14 + r15]")
w("    shr rbx, 1                          ; mid = (lo + hi) >> 1")
w("    imul rax, rbx, BuiltinDoc_size")
w("    lea rcx, [rel builtins_doc_table]")
w("    add rcx, rax")
w("    mov rdi, [rcx + BuiltinDoc.owner]")
w("    mov rsi, r12")
w("    push rcx")
w("    sub rsp, 8")
w("    call ap_strcmp")
w("    add rsp, 8")
w("    pop rcx")
w("    test eax, eax")
w("    jl .bdl_right")
w("    jg .bdl_left")
w("    mov rdi, [rcx + BuiltinDoc.name]")
w("    mov rsi, r13")
w("    push rcx")
w("    sub rsp, 8")
w("    call ap_strcmp")
w("    add rsp, 8")
w("    pop rcx")
w("    test eax, eax")
w("    jl .bdl_right")
w("    jg .bdl_left")
w("    mov rax, rcx")
w("    jmp .bdl_ret")
w(".bdl_right:")
w("    lea r14, [rbx + 1]")
w("    jmp .bdl_loop")
w(".bdl_left:")
w("    mov r15, rbx")
w("    jmp .bdl_loop")
w(".bdl_miss:")
w("    xor eax, eax")
w(".bdl_ret:")
w("    pop r15")
w("    pop r14")
w("    pop r13")
w("    pop r12")
w("    pop rbx")
w("    leave")
w("    ret")
w("END_FUNC builtin_doc_lookup")
w("")
w("section .rodata")
w("align 8")
w("global builtins_doc_table")
w("builtins_doc_table:")
for row in rows:
    w("    dq " + ", ".join(map(str, row)))
w(f"BUILTINS_DOC_COUNT equ {len(rows)}")
w("")
for spec, lbl in specs.items():         # each a ClinicSpec
    w(f"{lbl}: dq " + ", ".join(spec))
w("")

for lbl, b in str_list:
    # Emit as compact db bytes (16 bytes per line max) with NUL terminator
    data = b + b"\x00"
    w(f"{lbl}:")
    for i in range(0, len(data), 24):
        chunk = data[i:i + 24]
        w("    db " + ",".join(str(x) for x in chunk))

sys.stdout.write("\n".join(out) + "\n")
