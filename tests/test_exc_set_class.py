# Exception instances support __class__ assignment between compatible heaptype
# subclasses (used by h11's _reraise_as_remote_protocol_error) and reject
# incompatible or immutable targets with TypeError.


class ProtocolError(Exception):
    pass


class LocalProtocolError(ProtocolError):
    pass


class RemoteProtocolError(ProtocolError):
    pass


class V(ValueError):
    pass


class K(KeyError):
    pass


class O1(OSError):
    pass


class O2(OSError):
    pass


class Plain:
    pass


# Compatible re-typing and re-raising (h11 pattern)
try:
    try:
        raise LocalProtocolError("bad frame")
    except LocalProtocolError as exc:
        exc.__class__ = RemoteProtocolError
        raise exc
except RemoteProtocolError as caught:
    print("reraised:", type(caught).__name__, str(caught), caught.__dict__)

# OSError subclasses with same solid base
o = O1(2, "no file")
o.__class__ = O2
print("oserror:", type(o).__name__, o.errno, o.strerror)

# Incompatible & immutable targets must raise TypeError
cases = [
    ("Local->V", LocalProtocolError("x"), V),
    ("V->K", V("x"), K),
    ("Local->O1", LocalProtocolError("x"), O1),
    ("Local->Plain", LocalProtocolError("x"), Plain),
    ("Local->Exception", LocalProtocolError("x"), Exception),
    ("ValueError->V", ValueError("x"), V),
    ("Local->int", LocalProtocolError("x"), int),
    ("Local->nonclass", LocalProtocolError("x"), 123),
]
for label, obj, target in cases:
    try:
        obj.__class__ = target
        print(label, "UNEXPECTED_OK")
    except TypeError:
        print(label, "TypeError")

# del e.__class__ must raise TypeError
e = LocalProtocolError("x")
try:
    del e.__class__
    print("del_class", "UNEXPECTED_OK")
except TypeError:
    print("del_class", "TypeError")
