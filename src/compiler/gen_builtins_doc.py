#!/usr/bin/env python3
"""Generate src/builtins_doc.asm -- __text_signature__ and __doc__ for builtins.

Run from the repository root with CPython 3.12:

    python3 src/compiler/gen_builtins_doc.py > src/builtins_doc.asm

Harvests __text_signature__ and __doc__ directly from CPython 3.12's own
builtins, core builtin types, and native stdlib modules into a sorted rodata
table looked up via binary search by (owner_cstr, name_cstr).
"""
import builtins
import collections
import functools
import _functools
import gc
import importlib
import itertools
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
import _hashlib
import _sre
import _curses
import _pickle

if sys.version_info[:2] != (3, 12):
    sys.exit("must be run under CPython 3.12; got %s" % sys.version.split()[0])

entries = {}  # (owner, name) -> (sig_or_None, doc_or_None)


def record(owner, name, obj):
    sig = getattr(obj, "__text_signature__", None)
    doc = getattr(obj, "__doc__", None)
    if not isinstance(sig, str):
        sig = None
    if not isinstance(doc, str):
        doc = None
    if sig is None and doc is None:
        return
    key = (owner, name)
    if key not in entries:
        entries[key] = (sig, doc)


# 1. Builtins module (owner = "")
record("", "builtins", builtins)
for name in sorted(dir(builtins)):
    obj = getattr(builtins, name)
    record("", name, obj)

# 2. Core builtin types and their methods/descriptors (owner = tp.__name__)
core_types = [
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
    re.Pattern, re.Match,
    _curses.window,
    _pickle.Pickler, _pickle.Unpickler, _pickle.PickleBuffer,
    _csv.Dialect, _csv.Reader, _csv.Writer,
    _datetime.timedelta, _datetime.date, _datetime.time,
    _datetime.datetime, _datetime.tzinfo, _datetime.timezone,
    type(_datetime.date.min.isocalendar()),
]
for tp in core_types:
    tname = tp.__name__
    record("", tname, tp)
    for attr in sorted(tp.__dict__.keys()):
        try:
            val = tp.__dict__[attr]
        except Exception:
            continue
        record(tname, attr, val)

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
    ("_signal", signal),
    ("signal", signal),
    ("_socket", _socket),
    ("_sre", _sre),
    ("unicodedata", unicodedata),
    ("mmap", mmap),
    ("_hashlib", _hashlib),
    ("array", array),
    ("_sqlite3", sqlite3),
    ("_pickle", _pickle),
]
for mname, mod in native_mods:
    for attr in sorted(dir(mod)):
        try:
            val = getattr(mod, attr)
        except Exception:
            continue
        if callable(val):
            record(mname, attr, val)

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
for owner, name in sorted_keys:
    sig, doc = entries[(owner, name)]
    rows.append((intern_str(owner), intern_str(name), intern_str(sig), intern_str(doc)))

out = []
w = out.append

w("; builtins_doc.asm - Generated __text_signature__ and __doc__ table for builtins")
w("; GENERATED by src/compiler/gen_builtins_doc.py from CPython 3.12. Do not edit.")
w("")
w('%include "macros.inc"')
w("")
w("extern ap_strcmp")
w("")
w("BDOC_OWNER equ 0")
w("BDOC_NAME  equ 8")
w("BDOC_SIG   equ 16")
w("BDOC_DOC   equ 24")
w("BDOC_SIZE  equ 32")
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
w("    mov rax, rbx")
w("    shl rax, 5                          ; mid * 32")
w("    lea rcx, [rel builtins_doc_table]")
w("    add rcx, rax")
w("    mov rdi, [rcx + BDOC_OWNER]")
w("    mov rsi, r12")
w("    push rcx")
w("    sub rsp, 8")
w("    call ap_strcmp")
w("    add rsp, 8")
w("    pop rcx")
w("    test eax, eax")
w("    jl .bdl_right")
w("    jg .bdl_left")
w("    mov rdi, [rcx + BDOC_NAME]")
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
w("builtins_doc_table:")
for o_lbl, n_lbl, s_lbl, d_lbl in rows:
    w(f"    dq {o_lbl}, {n_lbl}, {s_lbl}, {d_lbl}")
w(f"BUILTINS_DOC_COUNT equ {len(rows)}")
w("")

for lbl, b in str_list:
    # Emit as compact db bytes (16 bytes per line max) with NUL terminator
    data = b + b"\x00"
    w(f"{lbl}:")
    for i in range(0, len(data), 24):
        chunk = data[i:i + 24]
        w("    db " + ",".join(str(x) for x in chunk))

sys.stdout.write("\n".join(out) + "\n")
