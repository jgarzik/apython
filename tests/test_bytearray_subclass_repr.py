# repr() of a bytearray subclass names the subclass, as CPython does:
# BA(b'ab'), not bytearray(b'ab').  A bytes subclass keeps the plain b'..'
# form in both.
class BA(bytearray):
    pass


class B(bytes):
    pass


x = BA(b"ab")
print(repr(x), str(x))
x += b"c"
print(type(x).__name__, repr(x))
print(repr(BA()), repr(BA(b"\x00'\"")))
print(repr(B(b"ab")), repr(bytearray(b"ab")))


class Named(bytearray):
    pass


Named.__qualname__ = "Other.Inner"
print(repr(Named(b"q")))
