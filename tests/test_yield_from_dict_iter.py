"""yield from over iterators whose struct size >= 64 bytes (e.g. dict iterators)."""


def gen_from(it):
    res = yield from it
    return res


d = {"a": 1, "b": 2}
for make_it in (
    lambda: iter(d),
    lambda: iter(d.keys()),
    lambda: iter(d.values()),
    lambda: iter(d.items()),
    lambda: reversed(d),
):
    g = gen_from(make_it())
    items = []
    try:
        while True:
            items.append(next(g))
    except StopIteration as e:
        print(items, e.value)


class WideIter:
    def __init__(self, vals):
        self.vals = vals
        self.i = 0
        self.a = 1
        self.b = 2
        self.c = 3

    def __iter__(self):
        return self

    def __next__(self):
        if self.i >= len(self.vals):
            raise StopIteration
        v = self.vals[self.i]
        self.i += 1
        return v


g = gen_from(WideIter([10, 20]))
out = []
try:
    while True:
        out.append(next(g))
except StopIteration as e:
    print("WideIter:", out, e.value)
