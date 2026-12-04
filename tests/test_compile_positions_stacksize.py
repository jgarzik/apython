# Differential test for exact co_stacksize, incremental container/call codegen,
# strict code-object constant equality, compact-int folding, and bytecode
# source positions / co_lines.

import ast
import dis
import math
import sys


# 1. Exact co_stacksize and incremental container/call codegen (>32 / >16 items).
for expr in (
    "[" + ", ".join(str(i) for i in range(60)) + "]",
    "(" + ", ".join(str(i) for i in range(60)) + ")",
    "{" + ", ".join(str(i) for i in range(60)) + "}",
    "{" + ", ".join(f"{i}: {i}" for i in range(40)) + "}",
    "f(" + ", ".join(str(i) for i in range(60)) + ")",
):
    c = compile(expr, "<t>", "eval")
    print("STACKSIZE", expr[:10], c.co_stacksize <= 16, eval(c, {"f": lambda *a: len(a)}) if expr.startswith("f(") else len(eval(c)))

# 2. Strict code_richcompare constant equality (int/float/bool/-0.0/tuples).
c_int = compile("0", "<t>", "eval")
c_flt = compile("0.0", "<t>", "eval")
c_nflt = compile("-0.0", "<t>", "eval")
c_bool = compile("False", "<t>", "eval")
c_t1 = compile("(0, 1)", "<t>", "eval")
c_t2 = compile("(False, 1.0)", "<t>", "eval")
print("CODE_EQ", c_int == c_flt, c_int == c_bool, c_flt == c_nflt, c_t1 == c_t2, c_int == compile("0", "<t>", "eval"))

# 3. Constants in conditional branches and compact-int folding (2**62).
src_cond = "def f(x):\n    if x:\n        return 42\n    return 1\n"
co_cond = compile(src_cond, "<t>", "exec").co_consts[0]
print("COND_CONSTS", 42 in co_cond.co_consts, 1 in co_cond.co_consts)

src_big = "def f():\n    e = +4611686018427387904\n    g = -4611686018427387904\n    return (e, g)\n"
co_src = compile(src_big, "<t>", "exec").co_consts[0]
co_ast = compile(ast.parse(src_big), "<t>", "exec").co_consts[0]
print("BIGINT_MATCH", co_src == co_ast, co_src.co_code == co_ast.co_code)

# 4. Bytecode source positions and co_lines.
src_pos = """
def attr_and_method(o, v):
    x = (
        o.
        a
    )
    (
        o.
        b
    ) += (
        v
    )
    return o.m(1, 2)

def doc_only():
    '''just a docstring'''

class CM:
    def __enter__(self): return 1
    def __exit__(self, *a): return False

def ret_in_with():
    with CM():
        return 7

async def async_comp(it):
    a = [x async for x in it]
    b = {x async for x in it}
    c = {x: x async for x in it}
    return (a, b, c)
"""
mod_src = compile(src_pos, "<pos>", "exec")
mod_ast = compile(ast.parse(src_pos), "<pos>", "exec")
print("POS_SRC_AST_EQ", mod_src == mod_ast)

ns = {}
exec(mod_src, ns)
for name in ("attr_and_method", "doc_only", "ret_in_with"):
    fn = ns[name]
    co = fn.__code__
    lines = list(co.co_lines())
    print("LINES", name, [(l - co.co_firstlineno if l is not None else None) for _, _, l in lines])

# Async comprehensions execute with PEP 709 inlining (no nested code object).
co_ac = ns["async_comp"].__code__
print("ASYNC_COMP_INLINED", not any(isinstance(c, type(co_ac)) for c in co_ac.co_consts))
print("ASYNC_COMP_LINES", sorted({l - co_ac.co_firstlineno for _, _, l in co_ac.co_lines() if l is not None}))

# Check attribute / method instruction positions match CPython.
co_am = ns["attr_and_method"].__code__
for ins in dis.get_instructions(co_am):
    if ins.opname in ("LOAD_ATTR", "STORE_ATTR", "BINARY_OP", "CALL"):
        print("POS", ins.opname, ins.argrepr, ins.positions)

# Check detached frame f_lineno on return via sys.settrace.
traced = []
def tracer(frame, event, arg):
    if event in ("line", "return"):
        traced.append((event, frame.f_lineno - frame.f_code.co_firstlineno))
    return tracer

sys.settrace(tracer)
try:
    res = ns["ret_in_with"]()
finally:
    sys.settrace(None)
print("TRACE_WITH", res, traced)
