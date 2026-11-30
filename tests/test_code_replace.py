"""Differential tests for code.replace() name tuples, CodeType(), and equality."""

import marshal
import types


def sample(a):
    x = a + 1
    return lambda: a + x


co = sample.__code__
print("orig:", co.co_varnames, co.co_cellvars, co.co_freevars, co.co_nlocals)

# 1. Unchanged replace preserves equality and shrinking localsplus (arg+cell overlap)
co_same = co.replace(co_name="sample")
print("eq same:", co == co_same, co != co_same, hash(co) == hash(co_same))
print("same names:", co_same.co_varnames, co_same.co_cellvars, co_same.co_freevars)

# 2. Replace each of the three name tuples
co_v = co.replace(co_varnames=("p",))
print("varnames:", co_v.co_varnames, co_v.co_cellvars, co_v.co_freevars)

co_c = co.replace(co_cellvars=("a", "extra_cell"))
print("cellvars:", co_c.co_varnames, co_c.co_cellvars, co_c.co_freevars)

co_f = co.replace(co_freevars=("f1", "f2"))
print("freevars:", co_f.co_varnames, co_f.co_cellvars, co_f.co_freevars)

co_all = co.replace(co_nlocals=3, co_varnames=("u", "v", "w"), co_cellvars=("u", "c"), co_freevars=("z",))
print("all:", co_all.co_nlocals, co_all.co_varnames, co_all.co_cellvars, co_all.co_freevars)
print("neq:", co == co_all, co != co_all)

# 3. Marshal round-trip
rt = marshal.loads(marshal.dumps(co_all))
print("marshal rt:", rt == co_all, rt.co_varnames, rt.co_cellvars, rt.co_freevars)

# 4. Error validation
for label, kw in [
    ("nlocals mismatch", {"co_nlocals": 99}),
    ("neg argcount", {"co_argcount": -1}),
    ("bad varnames type", {"co_varnames": ["x"]}),
    ("bad varnames elem", {"co_varnames": (1, 2)}),
    ("bad freevars elem", {"co_freevars": (1,)}),
    ("bad cellvars elem", {"co_cellvars": (None,)}),
]:
    try:
        co.replace(**kw)
        print(label, "NO ERROR")
    except Exception as e:
        print(label, type(e).__name__)

# 5. types.CodeType constructor
ct = types.CodeType(
    co.co_argcount,
    co.co_posonlyargcount,
    co.co_kwonlyargcount,
    co.co_nlocals,
    co.co_stacksize,
    co.co_flags,
    co.co_code,
    co.co_consts,
    co.co_names,
    co.co_varnames,
    co.co_filename,
    co.co_name,
    co.co_qualname,
    co.co_firstlineno,
    co.co_linetable,
    co.co_exceptiontable,
    co.co_freevars,
    co.co_cellvars,
)
print("CodeType eq:", ct == co, ct.co_varnames, ct.co_cellvars, ct.co_freevars)

try:
    types.CodeType(
        co.co_argcount, co.co_posonlyargcount, co.co_kwonlyargcount,
        co.co_nlocals + 1, co.co_stacksize, co.co_flags,
        co.co_code, co.co_consts, co.co_names, co.co_varnames,
        co.co_filename, co.co_name, co.co_qualname, co.co_firstlineno,
        co.co_linetable, co.co_exceptiontable, co.co_freevars, co.co_cellvars,
    )
    print("CodeType mismatch: NO ERROR")
except ValueError:
    print("CodeType mismatch: ValueError")
