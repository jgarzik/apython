import dis
import sys

# 1. match/case source positions on STORE_NAME / UNPACK_SEQUENCE
code = compile("match x:\n    case C(a, b):\n        pass\n", "<test>", "exec")
positions = [(ins.opname, ins.positions.lineno, ins.positions.col_offset, ins.positions.end_col_offset)
             for ins in dis.get_instructions(code)
             if ins.opname in ("MATCH_CLASS", "STORE_NAME")]
print("match class positions:", positions)

# 2. augmented assignment illegal expression message (dictcomp, genexp, listcomp)
for src in (
    "{x: y for y, x in ((1, 2), (3, 4))} += 5",
    "(y for y in (1, 2)) += 10",
    "[x for x in (1, 2)] += 1",
):
    try:
        compile(src, "<test>", "exec")
    except SyntaxError as e:
        print("augassign err:", e.msg)

# 3. plain assignment to generator expression message
try:
    compile("(y for y in (1, 2)) = 10", "<test>", "exec")
except SyntaxError as e:
    print("genexp assign err:", e.msg)

# 4. Py2 print >> stream migration hint (including long RHS type names)
_LongStream = type("L" * 300, (), {})
for label, fn in [
    ("print >> stderr", lambda: print >> sys.stderr),
    ("print >> 42", lambda: print >> 42),
    ("print >> long", lambda: print >> _LongStream()),
    ("max >> stderr", lambda: max >> sys.stderr),
    ("print << stderr", lambda: print << sys.stderr),
]:
    try:
        fn()
    except TypeError as e:
        print(label, "hint:", 'Did you mean "print(<message>, file=<output_stream>)"?' in str(e))

# 5. source encoding decode error message (with coding cookie vs without)
try:
    compile("# coding: ascii\n\N{SNOWMAN}".encode("utf-8"), "<string>", "exec")
except SyntaxError as e:
    print("coding cookie err:", e.msg.startswith("'ascii' codec can't decode byte 0xe2"))

# 6. str.strip/lstrip/rstrip and bytes.strip/lstrip/rstrip return self when unchanged
s = "abcdef" * 10
print("str strip identity:", s.lstrip() is s, s.rstrip() is s, s.strip() is s, s.lstrip("z") is s, s.rstrip("z") is s)
b = b"abcdef" * 10
print("bytes strip identity:", b.lstrip() is b, b.rstrip() is b, b.strip() is b, b.lstrip(b"z") is b, b.rstrip(b"z") is b)
class SubStr(str): pass
class SubBytes(bytes): pass
ss = SubStr("abcdef")
sb = SubBytes(b"abcdef")
print("subclass returns exact:", type(ss.lstrip()) is str, type(sb.lstrip()) is bytes)
