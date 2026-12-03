# Regression tests for kw_names_pending isolation in sorted() and list.sort()

def tag(x):
    return (x, x * 2)

# sorted() iterating a lazy map() with key= and reverse= must not leak
# kw_names_pending into the map callable or iterator __iter__/__next__.
res = sorted(map(tag, [3, 1, 2]), key=lambda t: t[0])
assert res == [(1, 2), (2, 4), (3, 6)], res

res_rev = sorted(map(tag, [3, 1, 2]), key=lambda t: t[0], reverse=True)
assert res_rev == [(3, 6), (2, 4), (1, 2)], res_rev


class CustomIter:
    def __init__(self, items):
        self.items = items

    def __iter__(self):
        # Calling a Python helper inside __iter__ must not see sorted()'s kwargs.
        tag(0)
        return iter(self.items)


assert sorted(CustomIter([3, 1, 2]), key=lambda x: -x) == [3, 2, 1]


class BoolFlag:
    def __init__(self, val):
        self.val = val

    def __bool__(self):
        # Calling a Python helper inside __bool__ must not see sort()'s kwargs.
        tag(1)
        return self.val


lst = [2, 3, 1]
lst.sort(reverse=BoolFlag(True))
assert lst == [3, 2, 1], lst

assert sorted([2, 3, 1], reverse=BoolFlag(True)) == [3, 2, 1]

# Many unexpected kwargs to sorted() must raise TypeError cleanly, not overflow stack.
try:
    sorted([1, 2], a=1, b=2, c=3, d=4, e=5, f=6, g=7, h=8)
    assert False, "expected TypeError"
except TypeError:
    pass

print("OK")
