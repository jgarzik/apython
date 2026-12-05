# Differential regression tests for external review findings (/tmp/review-updates-vs-main.md).
import collections
import inspect
import locale


# 1. Duck-typed SEND StopIteration.value (and StopIteration.value mutation)
e = StopIteration("argval")
e.value = "realval"
print("1a", e.value, e.args)


class Duck:
    def __iter__(self):
        return self

    def __next__(self):
        return 1

    def send(self, x):
        exc = StopIteration("argval")
        exc.value = "realval"
        raise exc


def delegator():
    return (yield from Duck())


g = delegator()
print("1b", next(g))
try:
    g.send(0)
    print("1c", "NO_EXC")
except StopIteration as se:
    print("1c", se.value)


# 2. type_stamp_methods must not overwrite __doc__ descriptors in tp_dict
def sample_fn():
    """fn doc"""
    pass


print("2a", not isinstance(type(sample_fn).__dict__["__doc__"], str))
print("2b", not isinstance(property.__dict__["__doc__"], str))
print("2c", inspect.isdatadescriptor(inspect.getattr_static(sample_fn, "__doc__")))
print("2d", sample_fn.__doc__)


# 3. Heap-type __text_signature__ requires Name(...) and full ")\n--\n\n" marker
class S1:
    """S1(a, b)\n--\n\ndoc"""


class S2:
    """(a, b)\n--\n\ndoc"""


class S3:
    """S3(a, b)\n--"""


class S4:
    """Other(a, b)\n--\n\ndoc"""


print("3", S1.__text_signature__, S2.__text_signature__, S3.__text_signature__, S4.__text_signature__)
print("3sig", str(inspect.signature(S1)), str(inspect.signature(S2)))


# 4. MATCH_CLASS keyword & positional patterns on immediate int/float subjects
match 5:
    case int(real=r, imag=im):
        print("4a", r, im)
    case _:
        print("4a", "NOMATCH")

match 1.5:
    case float(real=r, imag=im):
        print("4b", r, im)
    case _:
        print("4b", "NOMATCH")

match 7:
    case int(val, real=r):
        print("4c", val, r)
    case _:
        print("4c", "NOMATCH")


# 5. instance_repr_default must ignore non-str __module__ / __qualname__
r = object.__repr__(sample_fn)
print("5", r.startswith("<function object at 0x") and r.endswith(">"))


# 6. dict.fromkeys on dict subclasses must dispatch through __setitem__
class SubDict(dict):
    def __setitem__(self, k, v):
        super().__setitem__(k, v + 1)


print("6a", sorted(SubDict.fromkeys("ab", 1).items()))
od = dict.__dict__["fromkeys"](collections.OrderedDict, "ab", 5)
print("6b", list(od.items()))
od2 = dict.__dict__["fromkeys"].__get__(None, collections.OrderedDict)("xy", 9)
print("6c", list(od2.items()))


# 7. Duplicate base classes raise "duplicate base class <name>"
try:
    type("X", (int, object, int), {})
    print("7", "NO_EXC")
except TypeError as exc:
    print("7", str(exc))


# 8. Complex 'n' locale grouping
old_loc = locale.setlocale(locale.LC_NUMERIC)
try:
    for loc in ("en_US.UTF-8", "C"):
        try:
            locale.setlocale(locale.LC_NUMERIC, loc)
        except locale.Error:
            continue
        print("8", loc, format(1234 + 5678j, "n"), format(-1234 - 5678j, "n"))
finally:
    locale.setlocale(locale.LC_NUMERIC, old_loc)


# 9. Unknown conversion specifier includes the offending character
for expr in [lambda: "{!x}".format(1), lambda: "{a!z}".format_map({"a": 1})]:
    try:
        expr()
        print("9", "NO_EXC")
    except ValueError as exc:
        print("9", str(exc))


# 10. classmethod_descriptor error messages include name, owner, and received type
d = dict.__dict__["fromkeys"]
for fn in [
    lambda: d(),
    lambda: d(1),
    lambda: d(int),
    lambda: d.__get__(None, int),
    lambda: d.__get__(None, 1),
]:
    try:
        fn()
        print("10", "NO_EXC")
    except TypeError as exc:
        print("10", str(exc))
