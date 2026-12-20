# A generator expression whose element is a lambda with more than one parameter:
# the commas between those do not make the parentheses a tuple's.
y = range(3)
print([f(10) for f in (lambda o, p=p: o + p for p in y)])
print([f(1, 2) for f in (lambda o, p: (o, p) for _ in y)])
print([f(1, 2, 3) for f in (lambda o, *a: a for _ in y)])
print([f(1, a=2) for f in (lambda o, *, a: a for _ in y)])
print([f(1) for f in (lambda o, /, q=2: q for _ in y)])
print([f()(5) for f in (lambda g=lambda a, b=1: a + b, h=2: g for _ in y)])
print([f(4) for f in (*(lambda o, p=p: o * p for p in y), str)])
print(list((lambda o, p: p, [x for x in y])[1:]))
print((lambda o, p: p, 1)[1], (lambda o, p: p)(1, 2))


def check(src):
    try:
        compile(src, "f", "exec")
        print("ok", src)
    except SyntaxError as e:
        print(e.msg, e.offset, src)


check("(lambda o, p: p async for p in y)")
check("(lambda o, p: p, q for p in y)")
check("(lambda o, p for p in y)")
check("(lambda o, p: p for p in y, 1)")
