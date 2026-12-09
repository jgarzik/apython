# Specialized STORE_ATTR_PROPERTY (polymorphic inline @property setter) and deopt paths.
import sys


class Base:
    def __init__(self, v):
        self._v = v

    @property
    def val(self):
        return self._v

    @val.setter
    def val(self, x):
        if x < 0:
            raise ValueError("negative")
        self._v = x
        return "ignored-return-value"


class SubA(Base):
    pass


class SubB(Base):
    @property
    def val(self):
        return self._v * 2

    @val.setter
    def val(self, x):
        self._v = x + 100


class Plain:
    def __init__(self, v):
        self.val = v


class CustomSetattr(Base):
    def __setattr__(self, name, value):
        object.__setattr__(self, "_custom", (name, value))
        super().__setattr__(name, value)


class ReadOnly:
    @property
    def val(self):
        return 1


def set_val(obj, v):
    obj.val = v


# Polymorphic property setter across Base, SubA (inherited), and SubB (overridden).
objs = [Base(0), SubA(0), SubB(0)]
for i in range(5):
    for o in objs:
        set_val(o, i)
print("poly:", [o.val for o in objs])

# Setter raises: exception propagates and operands are not leaked or double-freed.
try:
    set_val(objs[0], -1)
except ValueError as e:
    print("raised:", e, objs[0].val)


# Setter deletes itself off the class while running (pinned func_obj test).
class SelfDelete:
    def __init__(self):
        self._x = 0

    @property
    def x(self):
        return self._x

    @x.setter
    def x(self, v):
        if v == 2:
            del SelfDelete.x
        self._x = v


def set_x(o, v):
    o.x = v


sd = SelfDelete()
set_x(sd, 1)
set_x(sd, 2)
set_x(sd, 3)  # property gone; must deopt and set instance dict entry
print("self_delete:", sd._x, sd.x)

# Deopt to custom __setattr__, plain instance attribute, and read-only property.
cs = CustomSetattr(0)
set_val(cs, 7)
print("custom_setattr:", cs._custom, cs.val)

p = Plain(0)
set_val(p, 42)
print("plain:", p.val)

try:
    set_val(ReadOnly(), 5)
except AttributeError:
    print("readonly: AttributeError")

# Tracing observes call/return of inline property setter.
seen = []


def tracer(frame, event, arg):
    if frame.f_code.co_name == "val":
        seen.append(event)
    return tracer


sys.settrace(tracer)
set_val(objs[0], 99)
sys.settrace(None)
print("traced:", objs[0].val, seen)
