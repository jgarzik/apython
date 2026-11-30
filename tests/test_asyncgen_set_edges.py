import asyncio
import pickle


# 1. anext_awaitable exposes __await__, __iter__, __next__, send, close, throw
async def ag():
    yield 10
    yield 20


async def run_anext_checks():
    g = ag()
    aw = anext(g, 99)
    assert aw.__await__() is aw
    assert aw.__iter__() is aw
    assert hasattr(aw, "__next__")
    assert hasattr(aw, "send")
    assert hasattr(aw, "close")
    assert hasattr(aw, "throw")
    assert await aw == 10
    assert await anext(g, 99) == 20
    assert await anext(g, 99) == 99

    # Custom Python async iterator
    class PyAIter:
        def __init__(self, items):
            self.it = iter(items)

        def __aiter__(self):
            return self

        async def __anext__(self):
            try:
                return next(self.it)
            except StopIteration:
                raise StopAsyncIteration

    p = PyAIter([1, 2])
    assert await anext(p, "done") == 1
    assert await anext(p, "done") == 2
    assert await anext(p, "done") == "done"


asyncio.run(run_anext_checks())


# 2. set_iterator and dict iterators are picklable without consuming original
s = {10, 20, 30}
it = iter(s)
first = next(it)
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    it2 = pickle.loads(pickle.dumps(it, proto))
    assert sorted(list(it2)) == sorted(s - {first})
assert sorted(list(it)) == sorted(s - {first})

d = {"a": 1, "b": 2, "c": 3}
dit = iter(d)
assert next(dit) == "a"
dit2 = pickle.loads(pickle.dumps(dit, 4))
assert list(dit2) == ["b", "c"]
assert list(dit) == ["b", "c"]

vit = iter(d.values())
assert next(vit) == 1
assert list(pickle.loads(pickle.dumps(vit, 4))) == [2, 3]

iit = iter(d.items())
assert next(iit) == ("a", 1)
assert list(pickle.loads(pickle.dumps(iit, 4))) == [("b", 2), ("c", 3)]

rit = reversed(d)
assert next(rit) == "c"
assert list(pickle.loads(pickle.dumps(rit, 4))) == ["b", "a"]


# 3. set.remove / set.discard retry with temporary frozenset for unhashable set/subclass
class SetSub(set):
    pass


s2 = {frozenset({1, 2}), frozenset({3, 4})}
s2.discard(set({9}))
assert len(s2) == 2
s2.discard(set({1, 2}))
assert s2 == {frozenset({3, 4})}
s2.remove(SetSub({3, 4}))
assert s2 == set()

try:
    s2.remove(set({1}))
except KeyError:
    pass
else:
    raise AssertionError("set.remove(set({1})) did not raise KeyError")

print("OK")
