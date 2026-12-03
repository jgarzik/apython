"""Regression test: attribute lookup must consult MRO before instance __dict__."""


class EvilAdd:
    def __hash__(self):
        return hash("x")

    def __eq__(self, other):
        cls_ref[0].x = 42
        return False


class EvilDel:
    def __hash__(self):
        return hash("x")

    def __eq__(self, other):
        if hasattr(cls_ref[0], "x"):
            delattr(cls_ref[0], "x")
        return False


class Plain:
    pass


class IntSub(int):
    pass


class StrSub(str):
    pass


class BytesSub(bytes):
    pass


class TupleSub(tuple):
    pass


class FloatSub(float):
    pass


class SetSub(set):
    pass


class ExcSub(Exception):
    pass


for cls in (Plain, IntSub, StrSub, BytesSub, TupleSub, FloatSub, SetSub, ExcSub):
    cls_ref = [cls]

    # 1. getattr() on missing class attr mutated into existence by __dict__ probe
    obj = cls()
    obj.__dict__[EvilAdd()] = 1
    try:
        v = getattr(obj, "x")
        assert False, f"{cls.__name__} getattr add: expected AttributeError, got {v!r}"
    except AttributeError:
        pass
    assert cls.x == 42
    delattr(cls, "x")

    # 2. hasattr() and object.__getattribute__()
    obj_ha = cls()
    obj_ha.__dict__[EvilAdd()] = 1
    assert hasattr(obj_ha, "x") is False
    assert cls.x == 42
    delattr(cls, "x")

    obj_ga = cls()
    obj_ga.__dict__[EvilAdd()] = 1
    try:
        object.__getattribute__(obj_ga, "x")
        assert False, f"{cls.__name__} object.__getattribute__ add: expected AttributeError"
    except AttributeError:
        pass
    assert cls.x == 42
    delattr(cls, "x")

    # 3. Existing class attr deleted during __dict__ probe still returns pre-probe MRO value
    cls.x = 99
    obj2 = cls()
    obj2.__dict__[EvilDel()] = 1
    assert getattr(obj2, "x") == 99, f"{cls.__name__} getattr del: expected 99"
    assert not hasattr(cls, "x")

    cls.x = 123
    obj3 = cls()
    obj3.__dict__[EvilDel()] = 1
    assert obj3.x == 123, f"{cls.__name__} LOAD_ATTR del: expected 123"
    assert not hasattr(cls, "x")

# 4. Direct LOAD_ATTR on a fresh call site (avoids CPython 3.12's adaptive
# specializer probing __dict__ before PyObject_GetAttr on warmed sites)
cls_ref = [Plain]
p = Plain()
p.__dict__[EvilAdd()] = 1
try:
    _ = p.x
    assert False, "Plain LOAD_ATTR add: expected AttributeError"
except AttributeError:
    pass
assert Plain.x == 42
delattr(Plain, "x")

# 5. Data descriptor on an Exception subclass beats instance __dict__
class PropExc(Exception):
    @property
    def tag(self):
        return "from_prop"

pe = PropExc("boom")
pe.__dict__["tag"] = "from_dict"
assert pe.tag == "from_prop"
assert getattr(pe, "tag") == "from_prop"

print("OK")
