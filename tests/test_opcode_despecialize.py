"""Differential tests for code despecialization, hashing, equality, and f_lineno."""

import sys

MOD_G = 10


class Box:
    def __init__(self, x):
        self.x = x

    @property
    def prop(self):
        return self.x + 1

    def meth(self, y):
        return self.x + y


class Slotted:
    __slots__ = ("v",)

    def __init__(self, v):
        self.v = v


def helper(a, b):
    return a + b


def exercise_all(box, slot, lst, tup):
    # BINARY_OP specializations (int, float, unicode inplace)
    a = 10 + 3
    b = a - 2
    c = b * 4
    d = c / 5
    e = c // 3
    f = (c & 7) | (a ^ 2)
    g = (c % 5) + (1 << 3) + (16 >> 2) + (2 ** 4)
    x = 1.5 + 2.5
    y = x - 0.5
    z = y * 3.0
    w = z / 2.0
    s = "ab"
    s += "cd"

    # BINARY_SUBSCR / STORE_SUBSCR / UNPACK_SEQUENCE
    lst[0] = lst[1] + tup[0]
    u0, u1 = tup
    l0, l1 = lst

    # COMPARE_OP (int, float, standalone and fused jump true/false)
    ci = a < c
    cf = x < z
    if a < c:
        ci = not ci
    if not (a > c):
        ci = not ci
    if x < z:
        cf = not cf
    if not (x > z):
        cf = not cf

    # FOR_ITER_LIST and FOR_ITER_RANGE
    total = 0
    for item in lst:
        total += item
    for idx in range(3):
        total += idx

    # LOAD_ATTR (instance, property, method), STORE_ATTR (instance, slot)
    box.x = box.x + 1
    slot.v = slot.v + 1
    p = box.prop
    m = box.meth(2)

    # LOAD_GLOBAL (module, builtin) and CALL_PY_EXACT_ARGS
    gv = MOD_G + len(s)
    cv = helper(u0, l0)

    return (a, b, c, d, e, f, g, x, y, z, w, s, u0, u1, l0, l1, ci, cf, total, p, m, gv, cv)


co = exercise_all.__code__
h0 = hash(co)
c0 = co.co_code
clone0 = co.replace()
assert clone0 == co
assert hash(clone0) == h0
assert clone0.co_code == c0

box = Box(5)
slot = Slotted(7)
lst = [1, 2]
tup = (3, 4)

# Run several times so every site specializes and runs specialized handlers
res = [exercise_all(box, slot, lst, tup) for _ in range(4)]

h1 = hash(co)
c1 = co.co_code
clone1 = co.replace()

print("hash stable:", h0 == h1)
print("co_code stable:", c0 == c1)
print("eq clone0:", co == clone0, clone0 == co)
print("eq clone1:", co == clone1, hash(clone1) == h0, clone1.co_code == c0)
print("results ok:", len(res), res[-1])

# f_lineno jump validation into specialized FOR_ITER_LIST and FOR_ITER_RANGE loops
def for_list_fn():
    xs = [10, 20, 30]
    acc = 0
    before = 1  # target jump starts here
    for v in xs:
        acc += v
    return acc + before


def for_range_fn():
    r = range(3)
    acc = 0
    before = 1  # target jump starts here
    for i in r:
        acc += i
    return acc + before


# Warm up both functions so FOR_ITER specializes to FOR_ITER_LIST / FOR_ITER_RANGE
for _ in range(4):
    assert for_list_fn() == 61
    assert for_range_fn() == 4


def check_jump_into_for(fn):
    first = fn.__code__.co_firstlineno
    # Jump from the line before `for` into the loop body (first + 5)
    src_line = first + 3
    body_line = first + 5
    outcome = []

    def tracer(frame, event, arg):
        if frame.f_code is fn.__code__ and event == "line" and frame.f_lineno == src_line:
            try:
                frame.f_lineno = body_line
                outcome.append("ALLOWED")
            except ValueError:
                outcome.append("ValueError")
        return tracer

    sys.settrace(tracer)
    try:
        fn()
    finally:
        sys.settrace(None)
    return outcome


print("for_list jump:", check_jump_into_for(for_list_fn))
print("for_range jump:", check_jump_into_for(for_range_fn))
