"""A code object's bytecode after its sites were specialized and went back."""


class Thing:
    value = "class"


def read(m):
    return m.value


# A site that was specialized and is general again shows no trace of it.


class Slotted:
    __slots__ = ("value",)


class Computed:
    value = property(lambda self: 4)


def leftover(f, *args):
    clean = f.__code__.co_code
    for a in args * 2:
        for _ in range(50):
            try:
                f(a)
            except (AttributeError, NameError, TypeError, IndexError):
                pass
    return f.__code__.co_code == clean


slotted = Slotted()
slotted.value = 1
print(leftover(read, slotted, Thing()), leftover(read, slotted, Computed()),
      leftover(read, slotted, 1j), leftover(read, Thing, 1j, slotted))


def set_value(o):
    o.value = 1


def call_it(f):
    f(1)


def arithmetic(x):
    return x + x, x == x, x[0], [*x]


def loop(x):
    a, b = x
    for i in x:
        x[0] = i


print(leftover(set_value, slotted, Thing, Computed(), 1),
      leftover(call_it, int, len, Thing, abs, read),
      leftover(arithmetic, 1, 1.5, "ab", [1, 2], (1, 2)),
      leftover(loop, [1, 2], (1, 2), {0: 1, 1: 2}, range(2)))


def read_global():
    return leaving


leaving = 1
clean = read_global.__code__.co_code
for _ in range(50):
    read_global()
del leaving
try:
    read_global()
except NameError:
    print(read_global.__code__.co_code == clean)
