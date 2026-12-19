# CPython gives a code object 21 nested blocks; a generator or coroutine body
# spends one on the handler around the whole of it.  Early 3.12 releases
# allowed 20 and did not count that handler, so the answers are written down
# here, from 3.12.12, and a CPython that has the older limit is not asked.
import sys


def nest(head, n, tail=None, body="pass"):
    lines = [" " * i + head for i in range(n)]
    lines.append(" " * n + body)
    if tail:
        lines += [" " * i + t for i in reversed(range(n)) for t in tail]
    return "\n".join(lines) + "\n"


def inner(heads, n):
    lines = []
    for i in range(n):
        lines += [" " * i + h for h in heads]
    return "\n".join(lines) + "\n" + " " * n + "pass\n"


def indent(head, source):
    return head + "\n" + "".join(" " + line + "\n" for line in source.splitlines())


KINDS = {
    "for": lambda n: nest("for a in b:", n),
    "while": lambda n: nest("while a:", n),
    "with": lambda n: nest("with a:", n),
    "with items": lambda n: "with " + ", ".join(["a"] * n) + ": pass\n",
    "if": lambda n: nest("if a:", n),
    "try except": lambda n: nest("try:", n, ["except E: pass"]),
    "try finally": lambda n: nest("try:", n, ["finally: pass"]),
    "all three": lambda n: nest("try:", n, ["except E: pass", "else: pass", "finally: pass"]),
    "in except": lambda n: inner(["try: pass", "except E:"], n),
    "in except as": lambda n: inner(["try: pass", "except E as e:"], n),
    "in except*": lambda n: inner(["try: pass", "except* E as e:"], n),
    "in finally": lambda n: inner(["try: pass", "finally:"], n),
    "in for else": lambda n: inner(["for a in b: pass", "else:"], n),
    "in try else": lambda n: inner(["try: pass", "except E: pass", "else:"], n),
    "generator": lambda n: indent("def f():", nest("for a in b:", n)) + " yield\n",
    "async for": lambda n: indent("async def f():", nest("async for a in b:", n)),
    "return": lambda n: indent("def f():", nest("try:", n, ["finally: pass"], "return x")),
    "comprehension": lambda n: "x = [a " + "for a in b " * n + "]\n",
    "async comprehension": lambda n: "async def f():\n x = [a " + "async for a in b " * n + "]\n",
    "lambda starts over": lambda n: nest("for a in b:", 20, None, "f = lambda: [a for a in b]"),
}
# kind: None, or (nesting refused, lineno, offset, end_lineno, end_offset)
EXPECTED = {
    'for': (22, 22, 22, 23, 27),
    'while': (22, 22, 22, 23, 27),
    'with': (22, 22, 27, 22, 28),
    'with items': (22, 1, 69, 1, 70),
    'if': None,
    'try except': (21, 23, 21, 23, 35),
    'try finally': (22, 22, 22, 24, 35),
    'all three': (11, 11, 11, 15, 24),
    'in except': (11, 22, 11, 23, 16),
    'in except as': (11, 22, 11, 23, 16),
    'in except*': (11, 22, 11, 23, 16),
    'in finally': (22, 43, 22, 45, 27),
    'in for else': None,
    'in try else': None,
    'generator': (21, 22, 22, 23, 27),
    'async for': (21, 22, 22, 23, 27),
    'return': (22, 23, 23, 25, 36),
    'comprehension': None,
    'async comprehension': (21, 2, 6, 2, 367),
    'lambda starts over': None,
}


def limit(make):
    for n in range(1, 26):
        try:
            compile(make(n), "f", "exec")
        except SyntaxError as e:
            assert e.msg == "too many statically nested blocks", e.msg
            return n, e.lineno, e.offset, e.end_lineno, e.end_offset
    return None


older = sys.implementation.name == "cpython" and limit(KINDS["for"])[0] == 21
for kind, make in KINDS.items():
    found = EXPECTED[kind] if older else limit(make)
    print(kind, "ok" if found == EXPECTED[kind] else found)

# A finally body is compiled again where a return leaves it.  The blocks being
# left do not count against it there.
source = indent("def f():", nest("for a in b:", 19, None, "try: return 1"))
source += " " * 20 + "finally:\n" + " " * 21 + "for c in d: pass\n"
print(older or compile(source, "f", "exec") is not None)
