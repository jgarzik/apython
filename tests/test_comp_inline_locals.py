"""Regression tests for locals(), vars(), dir(), eval(), exec(), and f_locals in PEP 709 inlined comprehensions."""

import sys

# Module scope
l = [1, 2]
y = 0
assert [locals()["x"] for x in l] == [1, 2]
assert [vars()["x"] for x in l] == [1, 2]
assert [("x" in dir()) for x in l] == [True, True]
assert [eval("x") for x in l] == [1, 2]
[exec("y = x") for x in l]
assert y == 0, f"exec in module comp overwrote y: {y}"
assert [sys._getframe().f_locals for a in [0]][0]["a"] == 0

# Outside comprehension, module locals() is still the real module dict
locals()["mod_mutated"] = 42
assert mod_mutated == 42


# Class scope
class C:
    cl = [10, 20]
    cy = 0
    c_locals = [locals()["cx"] for cx in cl]
    c_vars = [vars()["cx"] for cx in cl]
    c_dir = [("cx" in dir()) for cx in cl]
    c_eval = [eval("cx") for cx in cl]
    [exec("cy = cx") for cx in cl]
    c_flocals = [sys._getframe().f_locals for ca in [7]][0]["ca"]
    locals()["cls_mutated"] = 99


assert C.c_locals == [10, 20]
assert C.c_vars == [10, 20]
assert C.c_dir == [True, True]
assert C.c_eval == [10, 20]
assert C.cy == 0, f"exec in class comp overwrote cy: {C.cy}"
assert C.c_flocals == 7
assert C.cls_mutated == 99


# Function scope
def fn():
    fl = [3, 4]
    fy = 0
    assert [locals()["fx"] for fx in fl] == [3, 4]
    assert [vars()["fx"] for fx in fl] == [3, 4]
    assert [("fx" in dir()) for fx in fl] == [True, True]
    assert [eval("fx") for fx in fl] == [3, 4]
    [exec("fy = fx") for fx in fl]
    assert fy == 0
    assert [sys._getframe().f_locals for fa in [5]][0]["fa"] == 5


fn()
print("COMP_INLINE_LOCALS_OK")
