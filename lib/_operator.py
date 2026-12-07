"""_operator - the C accelerator behind operator.py.

operator.py falls back to its own pure-Python definitions when this is
missing, so what belongs here is the names whose fallback is WRONG rather
than merely slower: `_compare_digest`, which hmac imports directly and which
is what kept hmac and everything behind it from loading, and `index`, whose
fallback reports a float as an AttributeError.
"""


def index(a, /):
    """a.__index__(), with PyNumber_Index's refusals rather than __index__'s.

    operator.py's fallback is `return a.__index__()`, so a float arrives as
    an AttributeError -- and `random.randrange(0, 42, 0.0)`, which calls this
    on each of its arguments, then raised AttributeError where CPython raises
    TypeError.  PyNumber_Index also insists the result really is an int.
    """
    if type(a) is int:
        return a
    if isinstance(a, int):
        return int.__int__(a)
    try:
        method = type(a).__index__
    except AttributeError:
        raise TypeError("'%s' object cannot be interpreted as an integer"
                        % (type(a).__name__,)) from None
    result = method(a)
    if type(result) is int:
        return result
    if not isinstance(result, int):
        raise TypeError("__index__ returned non-int (type %s)"
                        % (type(result).__name__,))
    # A STRICT subclass of int is accepted, deprecated, and converted --
    # PyNumber_Index returns an exact int, so `operator.index(x)` whose
    # __index__ answered a subclass instance handed the subclass straight
    # back, and the deprecation a test suite turns into an error never fired.
    import warnings

    warnings.warn(
        "__index__ returned non-int (type %s).  The ability to return an "
        "instance of a strict subclass of int is deprecated, and may be "
        "removed in a future version of Python." % (type(result).__name__,),
        DeprecationWarning, stacklevel=2)
    return int(result)


def _compare_digest(a, b, /):
    """A comparison whose running time does not depend on where the first
    difference is.

    CPython's is C, and the point of it is the same there: an attacker timing
    a digest comparison learns nothing about the prefix that matched.  Both
    arguments must be the same kind -- str against bytes is a TypeError, and
    a str is accepted only if it is ASCII, exactly as CPython has it.
    """
    if isinstance(a, str) and isinstance(b, str):
        try:
            a = a.encode("ascii")
            b = b.encode("ascii")
        except UnicodeEncodeError:
            raise TypeError("comparing strings with non-ASCII characters is "
                            "not supported") from None
    elif isinstance(a, (bytes, bytearray)) and \
            isinstance(b, (bytes, bytearray)):
        pass
    else:
        # CPython has two wordings here.  When ONE side is buffer-like the
        # complaint is about the other, in the buffer protocol's words; when
        # neither is, it names both types.
        if isinstance(a, (bytes, bytearray)):
            raise TypeError("a bytes-like object is required, not '%s'"
                            % (type(b).__name__,))
        if isinstance(b, (bytes, bytearray)):
            raise TypeError("a bytes-like object is required, not '%s'"
                            % (type(a).__name__,))
        raise TypeError("unsupported operand types(s) or combination of "
                        "types: '%s' and '%s'"
                        % (type(a).__name__, type(b).__name__))

    # The lengths are compared without short-circuiting too: the loop runs
    # over the longer of the two either way.
    result = len(a) ^ len(b)
    if len(a) == 0 or len(b) == 0:
        return result == 0
    for i in range(max(len(a), len(b))):
        result |= a[i % len(a)] ^ b[i % len(b)]
    return result == 0


# Positional-only operator functions matching CPython's C _operator module.
def lt(a, b, /): return a < b
def le(a, b, /): return a <= b
def eq(a, b, /): return a == b
def ne(a, b, /): return a != b
def ge(a, b, /): return a >= b
def gt(a, b, /): return a > b
def not_(a, /): return not a
def truth(a, /): return True if a else False
def is_(a, b, /): return a is b
def is_not(a, b, /): return a is not b
def abs(a, /): return __import__("builtins").abs(a)
def add(a, b, /): return a + b
def and_(a, b, /): return a & b
def floordiv(a, b, /): return a // b
def inv(a, /): return ~a
def invert(a, /): return ~a
def lshift(a, b, /): return a << b
def mod(a, b, /): return a % b
def mul(a, b, /): return a * b
def matmul(a, b, /): return a @ b
def neg(a, /): return -a
def or_(a, b, /): return a | b
def pos(a, /): return +a
def pow(a, b, /): return a ** b
def rshift(a, b, /): return a >> b
def sub(a, b, /): return a - b
def truediv(a, b, /): return a / b
def xor(a, b, /): return a ^ b
def concat(a, b, /):
    if not hasattr(a, "__getitem__"):
        raise TypeError("'%s' object can't be concatenated" % type(a).__name__)
    return a + b
def contains(a, b, /): return b in a
def delitem(a, b, /): del a[b]
def getitem(a, b, /): return a[b]
def setitem(a, b, c, /): a[b] = c
def iadd(a, b, /): a += b; return a
def iand(a, b, /): a &= b; return a
def iconcat(a, b, /):
    if not hasattr(a, "__getitem__"):
        raise TypeError("'%s' object can't be concatenated" % type(a).__name__)
    a += b
    return a
def ifloordiv(a, b, /): a //= b; return a
def ilshift(a, b, /): a <<= b; return a
def imod(a, b, /): a %= b; return a
def imul(a, b, /): a *= b; return a
def imatmul(a, b, /): a @= b; return a
def ior(a, b, /): a |= b; return a
def ipow(a, b, /): a **= b; return a
def irshift(a, b, /): a >>= b; return a
def isub(a, b, /): a -= b; return a
def itruediv(a, b, /): a /= b; return a
def ixor(a, b, /): a ^= b; return a
