"""Dict iteration key-mutation detection and dict-subclass order preservation."""

import collections


def check_iter_delete_reinsert(make_iter):
    d = {0: 0}
    try:
        for _ in make_iter(d):
            del d[0]
            d[0] = 0
        print("NO_ERROR")
    except RuntimeError as e:
        print(type(e).__name__, str(e))


check_iter_delete_reinsert(lambda d: d)
check_iter_delete_reinsert(lambda d: d.keys())
check_iter_delete_reinsert(lambda d: d.values())
check_iter_delete_reinsert(lambda d: d.items())

# Updating an existing key's value in-place must still succeed.
d_upd = {"a": 1, "b": 2}
for k in d_upd:
    d_upd[k] = d_upd[k] * 10
print("inplace:", list(d_upd.items()))


# OrderedDict and custom dict subclasses overriding keys()/__iter__()
od = collections.OrderedDict([("a", 1), ("b", 2)])
od.move_to_end("a")


def grab_kwargs(**kw):
    return list(kw.items())


print("dict(od):", list(dict(od).items()))
print("{**od}:", list({**od}.items()))
print("f(**od):", grab_kwargs(**od))
print("{} | od:", list(({} | od).items()))
d_ior = {}
d_ior |= od
print("d |= od:", list(d_ior.items()))


class CustomReversedDict(dict):
    def keys(self):
        return reversed(list(dict.keys(self)))

    __iter__ = keys

    def items(self):
        return reversed(dict.items(self))


crd = CustomReversedDict([("a", 1), ("b", 2), ("c", 3)])
print("dict(crd):", list(dict(crd).items()))
print("{**crd}:", list({**crd}.items()))
print("f(**crd):", grab_kwargs(**crd))
print("crd | {}:", list((crd | {}).items()))
print("{} | crd:", list(({} | crd).items()))
d_ior2 = {}
d_ior2 |= crd
print("d |= crd:", list(d_ior2.items()))
