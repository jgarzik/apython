# object.__str__ and object.__repr__ assigned in a class body are overrides
# like any other: a subclass of a builtin that writes `__str__ =
# object.__str__` gets object's str -- which is repr(self) -- and not its
# builtin base's.  xmlrpc.client.Error does exactly that, so str() of every
# Fault and ProtocolError is its __repr__.  Reached by inheritance from
# object itself, the same methods are the defaults they always were: a str
# subclass still prints as its text, a list subclass as the list.
import re


def addr(text):
    return re.sub(r"0x[0-9a-f]+", "ADDR", text)


class Error(Exception):
    __str__ = object.__str__


class Fault(Error):
    def __init__(self, code, text):
        Error.__init__(self)
        self.code = code
        self.text = text

    def __repr__(self):
        return "<Fault %s: %r>" % (self.code, self.text)


f = Fault(42, "Test Fault")
print(repr(str(f)), repr(f), repr("%s" % f), repr(f"{f}"), repr(format(f)))
print(repr(str(Error("ignored"))) == repr(repr(Error("ignored"))))


class ProtocolLike(Error):
    def __init__(self, errcode):
        Error.__init__(self)
        self.errcode = errcode

    def __repr__(self):
        return "<ProtocolError %d>" % self.errcode


try:
    raise ProtocolLike(400)
except Error as e:
    print("caught:", e)


# __repr__ = object.__repr__ on a builtin subclass: object's repr.
class ObjReprList(list):
    __repr__ = object.__repr__


print(addr(repr(ObjReprList([1, 2]))))


class ObjReprExc(ValueError):
    __repr__ = object.__repr__


print(addr(repr(ObjReprExc("x"))), str(ObjReprExc("x")))


# An intermediate class that restores the default one level down.
class Base(Exception):
    def __str__(self):
        return "base str"


class Restored(Base):
    __str__ = object.__str__

    def __repr__(self):
        return "<restored>"


print(str(Restored()), str(Base()))


# The defaults, reached through object, change nothing.
class S(str):
    pass


class L(list):
    pass


class I(int):
    pass


class E(Exception):
    pass


print(str(S("text")), repr(L([1])), str(I(5)), repr(str(E("m"))), repr(E("m")))
