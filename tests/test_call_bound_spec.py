# Specialized CALL_BOUND_METHOD (PyMethodObject -> inline frame) and deopt paths.
import sys
import types


class Counter:
    def __init__(self, base):
        self.base = base

    def zero(self):
        return self.base

    def add(self, x):
        return self.base + x

    def add3(self, a, b, c):
        return self.base + a + b + c

    def boom(self, x):
        if x < 0:
            raise ValueError("neg")
        return self.base + x

    def gen(self, x):
        yield self.base + x


def call0(fn):
    return fn()


def call1(fn, x):
    return fn(x)


def call3(fn, a, b, c):
    return fn(a, b, c)


c = Counter(10)
f0 = c.zero
f1 = c.add
f3 = c.add3
fb = c.boom

# Warm and exercise 0, 1, and 3-arg bound method sites.
print("zero:", [call0(f0) for _ in range(5)])
print("add:", [call1(f1, i) for i in range(5)])
print("add3:", [call3(f3, i, i + 1, i + 2) for i in range(4)])

# Immediate im_self via types.MethodType.
def add_self(s, x):
    return s + x

imm_m = types.MethodType(add_self, 40)
print("imm_self:", [call1(imm_m, i) for i in range(4)])

# Exception propagation through inline bound-method call.
for v in (1, -1, 2):
    try:
        print("boom:", call1(fb, v))
    except ValueError as e:
        print("boom err:", e)

# Deopt: bound method -> plain function -> generator bound method -> builtin -> wrong arity.
print("deopt plain:", call1(lambda x: x * 2, 7))
print("deopt gen:", list(call1(c.gen, 5)))
print("deopt builtin:", call1(abs, -9))
try:
    call1(f0, 1)
except TypeError:
    print("deopt arity: TypeError")

# Kwargs bypass specialization.
def call_kw(fn, x):
    return fn(x=x)

print("kw:", [call_kw(f1, i) for i in range(3)])

# Tracing sees call/return events through bound method specialization.
seen = []
def tracer(frame, event, arg):
    if frame.f_code.co_name == "add":
        seen.append(event)
    return tracer

sys.settrace(tracer)
r = call1(f1, 99)
sys.settrace(None)
print("traced:", r, seen)
