# Differential tests for class-body free-variable lookups, class locals()
# isolation from closure cells, and eval() rejecting code objects with freevars.

# 1. Class namespace overrides closure variable on load; del deletes class entry
def test_class_ns_override():
    x = 42

    class X:
        locals()["x"] = 43
        y = x

    class Y:
        locals()["x"] = 43
        del x

    return X.y, hasattr(Y, "x"), x


print("override", test_class_ns_override())


# 2. Class locals() does not include free variables or __class__ cell
def test_class_locals(x):
    class C:
        y = x

        def m(self):
            return x

        z = sorted(locals().keys())

    return C.z


print("class_locals", test_class_locals(1))


# 3. Inlined comprehension inside a class body still reads enclosing closure
def test_class_comp_closure(x):
    class C:
        locals()["x"] = 999
        vals = [x for _ in range(2)]

    return C.vals


print("class_comp", test_class_comp_closure(7))


# 4. eval() rejects code objects containing free variables
def make_closure(x):
    return lambda: x + 1


g = make_closure(3)
try:
    eval(g.__code__)
    print("eval_freevars", "NO_ERROR")
except TypeError as e:
    print("eval_freevars", type(e).__name__, str(e))
