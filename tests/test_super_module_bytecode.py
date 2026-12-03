"""Regression test: super(...).attr at module level must not emit LOAD_SUPER_ATTR."""
import dis


def has_load_super_attr(code):
    return any(i.opname == "LOAD_SUPER_ATTR" for i in dis.get_instructions(code))


# Module level: neither 2-arg nor 0-arg super().attr uses LOAD_SUPER_ATTR
c_mod2 = compile("super(C, x).foo", "<t>", "exec")
assert not has_load_super_attr(c_mod2), list(dis.get_instructions(c_mod2))

c_mod0 = compile("super().foo", "<t>", "exec")
assert not has_load_super_attr(c_mod0), list(dis.get_instructions(c_mod0))

# Function / method scope: still uses LOAD_SUPER_ATTR
c_fn = compile("def f():\n    return super(C, x).foo\n", "<t>", "exec")
fn_code = [k for k in c_fn.co_consts if hasattr(k, "co_code")][0]
assert has_load_super_attr(fn_code)

c_meth = compile("class C:\n    def m(self):\n        return super().foo\n", "<t>", "exec")
cls_code = [k for k in c_meth.co_consts if hasattr(k, "co_code")][0]
meth_code = [k for k in cls_code.co_consts if hasattr(k, "co_code")][0]
assert has_load_super_attr(meth_code)

# Runtime semantics at module level
class Base:
    def f(self):
        return 42


class Sub(Base):
    def f(self):
        return 99


x = Sub()
assert super(Sub, x).f() == 42

try:
    super().f()
    assert False
except RuntimeError:
    pass

print("OK")
