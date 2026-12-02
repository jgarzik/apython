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

print("FAILS_CONTRACT_OK")
