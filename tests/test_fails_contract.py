# Regression tests for error propagation on core helpers (Fails: contract)
import abc
import io


class BadRepr:
    def m(self):
        pass

    def __repr__(self):
        raise RuntimeError("repr_boom")


# 1. exc_repr must propagate __repr__ error immediately (not return string + stale exc)
ok = False
try:
    x = repr(ValueError(BadRepr()))
    ok = True
except RuntimeError as e:
    assert str(e) == "repr_boom"
assert not ok, "exc_repr swallowed error"

# 2. method_repr must propagate __repr__ error immediately
ok = False
try:
    x = repr(BadRepr().m)
    ok = True
except RuntimeError as e:
    assert str(e) == "repr_boom"
assert not ok, "method_repr swallowed error"

# 3. generic_alias_repr must propagate __repr__ error immediately
ok = False
try:
    x = repr(list[BadRepr()])
    ok = True
except RuntimeError as e:
    assert str(e) == "repr_boom"
assert not ok, "generic_alias_repr swallowed error"

ok = False
try:
    x = repr(list[[BadRepr()]])
    ok = True
except RuntimeError as e:
    assert str(e) == "repr_boom"
assert not ok, "nested generic_alias_repr swallowed error"


# 4. op_dict_merge must propagate non-AttributeError from .keys property
class BadKeys:
    @property
    def keys(self):
        raise RuntimeError("keys_boom")


def kwfn(**kw):
    return kw


ok = False
try:
    kwfn(**BadKeys())
    ok = True
except RuntimeError as e:
    assert str(e) == "keys_boom"
assert not ok, "op_dict_merge swallowed .keys RuntimeError"


# 5. abc_instancecheck must propagate non-AttributeError from __class__ property
class MyABC(abc.ABC):
    pass


class BadCls:
    @property
    def __class__(self):
        raise RuntimeError("cls_boom")


ok = False
try:
    r = isinstance(BadCls(), MyABC)
    ok = True
except RuntimeError as e:
    assert str(e) == "cls_boom"
assert not ok, "abc_instancecheck swallowed __class__ RuntimeError"


# 6. descr_is_abstract must propagate non-AttributeError from __isabstractmethod__
class BadAbs:
    @property
    def __isabstractmethod__(self):
        raise RuntimeError("abs_boom")


ok = False
try:
    r = staticmethod(BadAbs()).__isabstractmethod__
    ok = True
except RuntimeError as e:
    assert str(e) == "abs_boom"
assert not ok, "descr_is_abstract swallowed __isabstractmethod__ RuntimeError"


# 7. str.format attribute lookup must propagate non-AttributeError
class BadAttr:
    @property
    def x(self):
        raise RuntimeError("attr_boom")


ok = False
try:
    r = "{0.x}".format(BadAttr())
    ok = True
except RuntimeError as e:
    assert str(e) == "attr_boom"
assert not ok, "str.format swallowed property RuntimeError"


# 8. IOBase.__enter__ must propagate non-AttributeError from .closed property
class BadIO(io.IOBase):
    @property
    def closed(self):
        raise RuntimeError("closed_boom")


ok = False
try:
    with BadIO():
        pass
    ok = True
except RuntimeError as e:
    assert str(e) == "closed_boom"
assert not ok, "IOBase.__enter__ swallowed .closed RuntimeError"


# 9. Instance __getattribute__ raising non-AttributeError must propagate
# through LOAD_ATTR, getattr, hasattr, DICT_MERGE (**), and isinstance(ABC).
class BoomGA:
    def __getattribute__(self, name):
        raise RuntimeError("inst_ga_boom")


for label, fn in [
    ("LOAD_ATTR", lambda: BoomGA().x),
    ("getattr", lambda: getattr(BoomGA(), "x")),
    ("getattr_default", lambda: getattr(BoomGA(), "x", 99)),
    ("hasattr", lambda: hasattr(BoomGA(), "x")),
    ("DICT_MERGE", lambda: kwfn(**BoomGA())),
    ("isinstance_ABC", lambda: isinstance(BoomGA(), MyABC)),
]:
    ok = False
    try:
        fn()
        ok = True
    except RuntimeError as e:
        assert str(e) == "inst_ga_boom", f"{label}: wrong msg {e}"
    assert not ok, f"{label} swallowed __getattribute__ RuntimeError"

# 10. Handler error paths (BUILD_MAP, DICT_MERGE, MATCH_KEYS, CHECK_EXC_MATCH,
# and C-nested obj_getattr_raw) must not leak partial containers or operands.
import gc
import sys
import types


class BadMatchKey:
    def __hash__(self):
        return 1

    def __eq__(self, other):
        raise RuntimeError("eq_boom")


def check_no_leak(label, fn):
    N = 500
    was_enabled = gc.isenabled()
    gc.disable()
    try:
        for _ in range(50):
            try:
                fn()
            except Exception:
                pass
        sys._clear_type_cache()
        gc.collect()
        b0 = sys.getallocatedblocks()
        for _ in range(N):
            try:
                fn()
            except Exception:
                pass
        sys._clear_type_cache()
        gc.collect()
        b1 = sys.getallocatedblocks()
        per_iter = (b1 - b0) // N
        assert per_iter <= 0, f"{label} leaked {per_iter} blocks/iter ({b1 - b0} over {N})"
    finally:
        if was_enabled:
            gc.enable()


check_no_leak("BUILD_MAP", lambda: {"a": 1, []: 2})


def bad_exc_match():
    try:
        raise ValueError("v")
    except (1,):
        pass


check_no_leak("CHECK_EXC_MATCH", bad_exc_match)


class BadMap:
    def keys(self):
        return ["a", "a"]

    def __getitem__(self, k):
        return 1


check_no_leak("DICT_MERGE dup", lambda: kwfn(a=1, **BadMap()))


def bad_match_keys():
    d = {BadMatchKey(): 1}
    match d:
        case {1: x}:
            pass


check_no_leak("MATCH_KEYS", bad_match_keys)

_boom_mod = types.ModuleType("_boom_mod")
_boom_mod.__getattr__ = lambda name: (_ for _ in ()).throw(RuntimeError("mod_boom"))
check_no_leak("map(getattr, mod)", lambda: list(map(getattr, [_boom_mod], ["foo"])))
check_no_leak("map(getattr, inst)", lambda: list(map(getattr, [BoomGA()], ["foo"])))

print("FAILS_CONTRACT_OK")
