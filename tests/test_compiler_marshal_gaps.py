import dis
import marshal

# 1. Bare starred annotation is a parse-time invalid syntax error
for src, want in (
    ("x: *b", "invalid syntax"),
    ("x: *b = 1", "invalid syntax"),
):
    try:
        compile(src, "<t>", "exec")
        assert False, f"{src!r} did not raise"
    except SyntaxError as e:
        assert want in e.msg, f"{src!r}: got {e.msg!r}"

# Valid annotations with starred inside brackets still compile
compile("x: [*b]", "<t>", "exec")

# 2. Syntax error in outer field of deeply nested f-string reports invalid syntax
#    before hitting the nesting depth limit; valid deep nesting reports depth limit.
try:
    compile('f"{1 1:' + ('{f"1:' * 199), "<t>", "exec")
    assert False
except SyntaxError as e:
    assert "invalid syntax" in e.msg, repr(e.msg)

try:
    compile('f"{1:' + ('{f"1:' * 199), "<t>", "exec")
    assert False
except SyntaxError as e:
    assert "too many nested f-strings" in e.msg, repr(e.msg)

# 3. Artificial instructions in try/except carry full spans or all-None (never 2 Nones)
co = compile("try:\n    1/0\nexcept Exception as e:\n    exc = e\n", "<t>", "exec")
artificial = []
for instr, pos in zip(dis.get_instructions(co, show_caches=True), co.co_positions()):
    assert pos.count(None) in (0, 3, 4), (instr, pos)
    if not any(pos):
        artificial.append((instr.opname, instr.argval))
assert artificial == [
    ("PUSH_EXC_INFO", None),
    ("LOAD_CONST", None),
    ("STORE_NAME", "e"),
    ("DELETE_NAME", "e"),
    ("RERAISE", 1),
    ("COPY", 3),
    ("POP_EXCEPT", None),
    ("RERAISE", 1),
], artificial

# 4. marshal v4 deduplicates repeated floats, complex, and bigints via FLAG_REF
for val in (1.2345, 1.5 + 2.5j, 1 << 200):
    sample = (val, val, val, val)
    s2 = marshal.dumps(sample, 2)
    s4 = marshal.dumps(sample, 4)
    assert len(s4) < len(s2), (val, len(s4), len(s2))
    assert marshal.loads(s4) == sample

big_int_sample = (123321, 123321)
assert marshal.loads(marshal.dumps(big_int_sample, 4)) == big_int_sample

# 5. Many sibling expressions in one f-string must not read stale Token* after Comp.tokens grows
x = "X"
for n in (250, 255, 256, 260):
    assert eval("f'" + ("{x} " * n) + "'") == (x + " ") * n

# 6. Normal except-as cleanup after an unexecuted conditional raise must not emit a trace line event
import sys

def _except_cleanup_trace():
    val = 0
    try:
        1 / val
    except ZeroDivisionError as err:
        if val:
            raise
    return "done"

_events = []
_base = _except_cleanup_trace.__code__.co_firstlineno
def _tracer(frame, event, arg):
    if frame.f_code is _except_cleanup_trace.__code__:
        _events.append((frame.f_lineno - _base, event))
    return _tracer

sys.settrace(_tracer)
try:
    assert _except_cleanup_trace() == "done"
finally:
    sys.settrace(None)

assert _events == [
    (0, "call"),
    (1, "line"),
    (2, "line"),
    (3, "line"),
    (3, "exception"),
    (4, "line"),
    (5, "line"),
    (7, "line"),
    (7, "return"),
], _events

print("OK")
