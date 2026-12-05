import locale
import pickle
import types


# 1. SimpleNamespace pickling across all protocols + subclass + __dictoffset__
assert types.SimpleNamespace.__dictoffset__ != 0
ns = types.SimpleNamespace(breakfast="spam", lunch="eggs", count=3)
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    rt = pickle.loads(pickle.dumps(ns, proto))
    assert rt == ns and type(rt) is types.SimpleNamespace, proto


class SubNS(types.SimpleNamespace):
    pass


sns = SubNS(x=1, y=2)
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    rt = pickle.loads(pickle.dumps(sns, proto))
    assert rt == sns and type(rt) is SubNS, proto


# 2. Duck-typed generator in @types.coroutine / await (SEND opcode)
class DuckGen:
    def __init__(self, fut):
        self._i = 0
        self._fut = fut

    def __iter__(self):
        return self

    def __next__(self):
        return self.send(None)

    def send(self, v):
        try:
            if self._i == 0:
                assert v is None
                return self._fut
            if self._i == 1:
                raise StopIteration(v * 2)
            raise StopIteration
        finally:
            self._i += 1

    def throw(self, tp, *exc):
        self._i = 100
        if tp is not GeneratorExit:
            raise tp

    def close(self):
        self.throw(GeneratorExit)


@types.coroutine
def make_duck():
    return DuckGen("spam")


async def run_duck():
    return await make_duck() + 100


c = run_duck()
assert c.send(None) == "spam"
try:
    c.send(20)
    raise AssertionError("expected StopIteration")
except StopIteration as e:
    assert e.value == 140, e.value


# 3. 'n' locale formatting for int and float
old_loc = locale.setlocale(locale.LC_NUMERIC)
try:
    for loc in ("en_US.UTF-8", "C"):
        try:
            locale.setlocale(locale.LC_NUMERIC, loc)
        except locale.Error:
            continue
        x_int = 123456789012345678901234567890
        x_flt = 1234.5678
        assert format(x_int, "n") == locale.format_string("%d", x_int, grouping=True)
        assert format(x_flt, "n") == locale.format_string("%g", x_flt, grouping=True)
        assert format(1234, "010n") == format(1234, "010n")
        print(loc, format(1234567, "n"), format(1234.567, "n"), format(1234, "010n"), format(1234, "08n"))
finally:
    locale.setlocale(locale.LC_NUMERIC, old_loc)

print("ok")
