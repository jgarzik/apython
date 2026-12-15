"""Differential test: sequence & int subclass binary and in-place ops.

Covers heap types inheriting from builtin sequence types (str, tuple, bytes,
list) that override __add__, __mul__, __rmul__, __iadd__, or __imul__, as well
as int subclasses overriding __mul__/__rmul__ interacting with sequences.
"""


class S(str):
    def __add__(self, other):
        return S(super().__add__(other))

    def __radd__(self, other):
        return S("radd:" + str.__add__(other, self))

    def __mul__(self, n):
        return S(super().__mul__(n))

    def __rmul__(self, n):
        return S("rmul:" + super().__mul__(n))


class T(tuple):
    def __add__(self, other):
        return T(super().__add__(other))

    def __mul__(self, n):
        return T(super().__mul__(n))


class B(bytes):
    def __add__(self, other):
        return B(super().__add__(other))

    def __mul__(self, n):
        return B(super().__mul__(n))


sni_calls = []


class SNI(str):
    def __add__(self, other):
        sni_calls.append("add")
        return NotImplemented

    def __mul__(self, n):
        sni_calls.append("mul")
        return NotImplemented


class LAdd(list):
    def __add__(self, other):
        return ("LAdd.__add__", other)


class LIAdd(list):
    def __iadd__(self, other):
        return ("LIAdd.__iadd__", other)


class LIAddNI(list):
    def __iadd__(self, other):
        return NotImplemented


class LIAddNIAdd(list):
    def __iadd__(self, other):
        return NotImplemented

    def __add__(self, other):
        return ("LIAddNIAdd.__add__", other)


class LMul(list):
    def __mul__(self, n):
        return ("LMul.__mul__", n)


class LRMul(list):
    def __rmul__(self, n):
        return ("LRMul.__rmul__", n)


class I(int):
    def __mul__(self, other):
        return ("I.__mul__", other)

    def __rmul__(self, other):
        return ("I.__rmul__", other)


# str subclass += and *=
x = S("a")
x += S("b")
print("S+=S:", type(x).__name__, repr(x))

x = S("a")
x += "b"
print("S+=str:", type(x).__name__, repr(x))

x = "a"
x += S("b")
print("str+=S:", type(x).__name__, repr(x))

x = S("a")
x *= 3
print("S*=3:", type(x).__name__, repr(x))

print("3*S:", type(3 * S("a")).__name__, repr(3 * S("a")))
x = 3
x *= S("a")
print("3*=S:", type(x).__name__, repr(x))

# tuple & bytes subclasses += and *=
x = T((1,))
x += T((2,))
print("T+=T:", type(x).__name__, x)

x = T((1,))
x += (2,)
print("T+=tup:", type(x).__name__, x)

x = T((1,))
x *= 2
print("T*=2:", type(x).__name__, x)

x = B(b"a")
x += B(b"b")
print("B+=B:", type(x).__name__, x)

x = B(b"a")
x *= 2
print("B*=2:", type(x).__name__, x)

# Returning NotImplemented must not fall back to base str sq_concat / sq_repeat
try:
    x = SNI("a")
    x += "b"
    print("SNI+=str: UNEXPECTED", repr(x))
except TypeError:
    print("SNI+=str: TypeError", sni_calls)

sni_calls.clear()
try:
    x = SNI("a")
    x *= 2
    print("SNI*=2: UNEXPECTED", repr(x))
except TypeError:
    print("SNI*=2: TypeError", sni_calls)

# list subclasses
x = LAdd([1])
x += [2]
print("LAdd+=:", type(x).__name__, x)

x = LIAdd([1])
x += [2]
print("LIAdd+=:", x)

x = LIAddNI([1])
x += [2]
print("LIAddNI+=:", type(x).__name__, x)

x = LIAddNIAdd([1])
x += [2]
print("LIAddNIAdd+=:", x)

x = LMul([1])
x *= 2
print("LMul*=:", x)

print("2*LRMul:", 2 * LRMul([1]))
x = 2
x *= LRMul([1])
print("2*=LRMul:", x)

# int subclass * and *= with sequences
print("I*str:", I(2) * "a")
x = I(2)
x *= "a"
print("I*=str:", x)

print("str*I:", "a" * I(2))
x = "a"
x *= I(2)
print("str*=I:", x)

print("list*I:", [1] * I(2))
x = [1]
x *= I(2)
print("list*=I:", x)

print("bytes*I:", b"a" * I(2))
x = b"a"
x *= I(2)
print("bytes*=I:", x)

# Dynamic deletion restores inherited builtin sequence slots
class SDyn(str):
    def __add__(self, other):
        return SDyn("dyn:" + super().__add__(other))


x = SDyn("a")
x += "b"
print("SDyn+=before:", type(x).__name__, repr(x))
del SDyn.__add__
x = SDyn("a")
x += "b"
print("SDyn+=after:", type(x).__name__, repr(x))


class LDyn(list):
    def __iadd__(self, other):
        return ("dyn", other)


x = LDyn([1])
x += [2]
print("LDyn+=before:", x)
del LDyn.__iadd__
x = LDyn([1])
x += [2]
print("LDyn+=after:", type(x).__name__, x)
