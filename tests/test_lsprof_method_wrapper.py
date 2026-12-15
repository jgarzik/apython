# cProfile/_lsprof must ignore bound method-wrappers (PyMethodObject) and
# wrapper-descriptors rather than reading PyBuiltinObject fields out of bounds.
import cProfile

pr = cProfile.Profile()
pr.enable()
for i in range(200):
    f = (i).__add__
    assert f(1) == i + 1
    g = str(i).__hash__
    g()
    assert int.__add__(i, 2) == i + 2
    assert len([i]) == 1
    xs = []
    xs.append(i)
    list.append(xs, i)
pr.disable()

names = sorted((e.code, e.callcount) for e in pr.getstats() if isinstance(e.code, str))
print(names)
