# Specialized exact-str equality COMPARE_OP and fused compare-and-branch paths.
import sys


def eq_val(a, b):
    return a == b


def ne_val(a, b):
    return a != b


def eq_jf(a, b):
    if a == b:
        return 1
    return 0


def ne_jf(a, b):
    if a != b:
        return 1
    return 0


def eq_jt(a, b):
    return 1 if not (a == b) else 2


def ne_jt(a, b):
    return 1 if not (a != b) else 2


pairs = [
    ("", ""),
    ("", "a"),
    ("a", "a"),
    ("a", "b"),
    ("ab", "ab"),
    ("ab", "ac"),
    ("abc", "abc"),
    ("abc", "abd"),
    ("abcd", "abcd"),
    ("abcd", "abce"),
    ("abcde", "abcde"),
    ("abcde", "abcdf"),
    ("abcdefg", "abcdefg"),
    ("abcdefgh", "abcdefgh"),
    ("abcdefgh", "abcdefgi"),
    ("0123456789abcdef", "0123456789abcdef"),
    ("0123456789abcdef", "0123456789abcdeg"),
    ("x" * 64 + "a", "x" * 64 + "a"),
    ("x" * 64 + "a", "x" * 64 + "b"),
    ("αβγδε", "αβγδε"),
    ("αβγδε", "αβγδζ"),
]

# Non-interned dynamic copies exercise content compare rather than pointer identity.
dyn_pairs = [(a + "", b + "") for a, b in pairs]

for fn in (eq_val, ne_val, eq_jf, ne_jf, eq_jt, ne_jt):
    out = []
    for a, b in pairs + dyn_pairs:
        # Warm and test cached hashes too
        hash(a)
        out.append(fn(a, b))
    print(fn.__name__, out)


# Deopt: exact str -> str subclass with custom __eq__, and non-str operands.
class AlwaysEq(str):
    def __eq__(self, other):
        return True

    def __ne__(self, other):
        return False


for fn in (eq_val, ne_val, eq_jf, ne_jf):
    # Warm specialization on exact str
    r1 = fn("alpha", "alpha")
    r2 = fn("alpha", "beta")
    # Deopt on subclass (left and right)
    r3 = fn(AlwaysEq("alpha"), "beta")
    r4 = fn("beta", AlwaysEq("alpha"))
    # Deopt on non-str
    r5 = fn("alpha", 1)
    r6 = fn(1, "alpha")
    # Re-specialize on exact str
    r7 = fn("gamma", "gamma")
    print("deopt", fn.__name__, r1, r2, r3, r4, r5, r6, r7)


# Verify sys.settrace un-fuses cleanly without losing events or miscomputing.
events = []


def tracer(frame, event, arg):
    if frame.f_code.co_name == "eq_jf":
        events.append(event)
    return tracer


sys.settrace(tracer)
t1 = eq_jf("hello", "hello")
t2 = eq_jf("hello", "world")
sys.settrace(None)
print("traced", t1, t2, events)
