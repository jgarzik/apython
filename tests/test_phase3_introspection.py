"""Differential tests for Phase 3 introspection: builtin __text_signature__/__doc__, structseq, slot attrs, func/type attrs."""
import copy
import inspect
import io
import os
import pickle
import re
import time
import types

# 1. Builtin __text_signature__ and __doc__
assert isinstance(len.__text_signature__, str) and "obj" in len.__text_signature__
assert isinstance(len.__doc__, str) and len(len.__doc__) > 10
assert isinstance(str.split.__text_signature__, str)
assert isinstance("".split.__text_signature__, str)
assert isinstance(str.upper.__doc__, str) and len(str.upper.__doc__) > 10
assert object.__text_signature__ == "()"
assert isinstance(object.__doc__, str) and len(object.__doc__) > 10

sig_len = inspect.signature(len)
assert list(sig_len.parameters.keys()) == ["obj"]
sig_split = inspect.signature("abc".split)
assert "sep" in sig_split.parameters and "maxsplit" in sig_split.parameters
sig_obj = inspect.signature(object)
assert len(sig_obj.parameters) == 0
sig_open = inspect.signature(io.open)
assert "file" in sig_open.parameters and "mode" in sig_open.parameters
print("signatures_docs_ok")

# 2. structseq metadata, dir(), copy, pickle
assert time.struct_time.n_fields == 11
assert time.struct_time.n_sequence_fields == 9
assert time.struct_time.n_unnamed_fields == 0
assert time.struct_time.__match_args__ == (
    "tm_year", "tm_mon", "tm_mday", "tm_hour", "tm_min", "tm_sec",
    "tm_wday", "tm_yday", "tm_isdst",
)
assert hasattr(time.struct_time, "tm_year")
assert "tm_year" in dir(time.struct_time)

assert os.stat_result.n_fields == 19
assert os.stat_result.n_sequence_fields == 10
assert os.stat_result.n_unnamed_fields == 3
assert os.stat_result.__match_args__ == (
    "st_mode", "st_ino", "st_dev", "st_nlink", "st_uid", "st_gid", "st_size",
)
assert hasattr(os.stat_result, "st_size")
assert "st_size" in dir(os.stat_result)

st = time.gmtime(0)
assert copy.copy(st) == st
assert pickle.loads(pickle.dumps(st)) == st

sr = os.stat("/")
assert copy.copy(sr) == sr
sr2 = pickle.loads(pickle.dumps(sr))
assert sr2 == sr and sr2.st_size == sr.st_size and sr2.st_atime_ns == sr.st_atime_ns
print("structseq_ok")

# 3. Slot-only attributes visible on types via dir() and hasattr()
for tp, attrs in [
    (types.MethodType, ("__func__", "__self__")),
    (types.TracebackType, ("tb_frame", "tb_lasti", "tb_lineno", "tb_next")),
    (types.CodeType, ("co_lines", "co_positions")),
    (re.Match, ("group", "groups", "groupdict", "start", "end", "span", "pos", "endpos", "re", "string")),
    (re.Pattern, ("search", "match", "fullmatch", "split", "findall", "finditer", "sub", "subn", "flags", "pattern")),
    (SyntaxError, ("msg", "filename", "lineno", "offset", "text", "end_lineno", "end_offset")),
    (OSError, ("errno", "strerror", "filename", "filename2")),
    (StopIteration, ("value",)),
    (ImportError, ("name", "path")),
    (AttributeError, ("name", "obj")),
    (NameError, ("name",)),
    (slice, ("start", "stop", "step")),
    (property, ("fget", "fset", "fdel", "__doc__")),
    (classmethod, ("__func__", "__wrapped__")),
    (staticmethod, ("__func__", "__wrapped__")),
    (complex, ("real", "imag")),
    (super, ("__thisclass__", "__self__", "__self_class__")),
    (types.CellType, ("cell_contents",)),
]:
    d = dir(tp)
    for a in attrs:
        assert hasattr(tp, a), f"{tp.__name__} missing hasattr({a})"
        assert a in d, f"{tp.__name__} missing {a} in dir()"

# Verify accessing those attributes on actual instances never recurses or returns descriptors
assert OSError(2, "no such file").errno == 2
assert OSError(2, "no such file").filename is None
assert NameError("boom").name is None
assert AttributeError("boom").name is None
assert AttributeError("boom").obj is None
assert ImportError("boom").name is None
assert ImportError("boom").path is None
assert SyntaxError("bad").msg == "bad"
assert StopIteration(7).value == 7
assert slice(1, 2, 3).start == 1
assert property(lambda self: 1).fget is not None
assert classmethod(lambda cls: 1).__func__ is not None
assert staticmethod(lambda: 1).__func__ is not None
assert (3 + 4j).real == 3.0 and (3 + 4j).imag == 4.0
print("slot_attrs_ok")

# 4. Function and type attributes
def _fn(x):
    return x

assert isinstance(_fn.__builtins__, dict) and "len" in _fn.__builtins__
assert _fn.__type_params__ == ()
assert "__annotations__" in type.__dict__
assert "__abstractmethods__" in type.__dict__
assert "__text_signature__" in type.__dict__
assert "__or__" in type.__dict__
assert hasattr(type, "__text_signature__")
assert hasattr(type, "__or__")
assert type.__or__(int, str) == (int | str)

# 5. Metaclass + typing.Protocol regression for type.__dict__ getsets
import typing
from abc import ABC, abstractmethod

class _MyMeta(type):
    pass

class _WithMeta(metaclass=_MyMeta):
    pass

assert _WithMeta.__annotations__ == {}
assert _WithMeta.__type_params__ == ()

class _MetaWithAnn(type):
    m_attr: int = 1

class _WithMetaAnn(metaclass=_MetaWithAnn):
    pass

assert _WithMetaAnn.__annotations__ == {"m_attr": int}

for _static_cls in (type, object, int):
    assert not hasattr(_static_cls, "__annotations__")
    assert getattr(_static_cls, "__annotations__", None) is None
    assert not hasattr(_static_cls, "__abstractmethods__")
    assert getattr(_static_cls, "__abstractmethods__", None) is None
    try:
        _static_cls.__annotations__
        assert False, f"{_static_cls}.__annotations__ should raise AttributeError"
    except AttributeError:
        pass
    try:
        _static_cls.__abstractmethods__
        assert False, f"{_static_cls}.__abstractmethods__ should raise AttributeError"
    except AttributeError:
        pass

try:
    _WithMeta.__abstractmethods__
    assert False, "_WithMeta.__abstractmethods__ should raise AttributeError"
except AttributeError:
    pass

class _MyProto(typing.Protocol):
    def foo(self) -> int: ...

assert isinstance(typing._get_protocol_attrs(_MyProto), set)
assert "foo" in typing._get_protocol_attrs(_MyProto)

class _MyABC(ABC):
    @abstractmethod
    def bar(self):
        pass

class _MySubABC(_MyABC):
    pass

assert _MyABC.__abstractmethods__ == frozenset({"bar"})
assert _MySubABC.__abstractmethods__ == frozenset({"bar"})
assert type.__dict__["__annotations__"].__get__(_WithMeta) == {}
try:
    type.__dict__["__annotations__"].__get__(int)
    assert False
except AttributeError:
    pass
try:
    type.__dict__["__abstractmethods__"].__get__(int)
    assert False
except AttributeError:
    pass
print("func_type_attrs_ok")
