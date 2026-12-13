# Extended call (*args / **kwargs) error wording and duplicate keys from
# custom mappings whose keys() yields duplicates.

from collections.abc import Mapping


class MultiDict(Mapping):
    def __init__(self, items):
        self._items = items

    def __iter__(self):
        return (k for k, _ in self._items)

    def __getitem__(self, key):
        for k, v in self._items:
            if k == key:
                return v
        raise KeyError(key)

    def __len__(self):
        return len(self._items)

    def keys(self):
        return [k for k, _ in self._items]


def g(x, *args, **kwargs):
    return x, args, kwargs


# Unique keys from a custom mapping succeed.
assert g(**MultiDict([("x", 1), ("y", 2)])) == (1, (), {"y": 2})

# Duplicate keys yielded by a single custom mapping must raise TypeError.
for call in (
    lambda: g(**MultiDict([("x", 1), ("x", 2)])),
    lambda: g(a=3, **MultiDict([("x", 1), ("x", 2)])),
    lambda: g(**MultiDict([("a", 3)]), **MultiDict([("x", 1), ("x", 2)])),
):
    try:
        call()
    except TypeError as exc:
        assert "got multiple values for keyword argument 'x'" in str(exc), str(exc)
    else:
        raise AssertionError("expected TypeError for duplicate mapping key")


# Non-function objects without __qualname__ use str(obj) without "()".
class Plain:
    def __str__(self):
        return "<plain>"


for obj, expected in ((None, "None"), (42, "42"), (Plain(), "<plain>")):
    for op, phrase in (
        (lambda o: o(*1), "argument after * must be an iterable, not int"),
        (lambda o: o(**1), "argument after ** must be a mapping, not int"),
    ):
        try:
            op(obj)
        except TypeError as exc:
            assert str(exc) == f"{expected} {phrase}", str(exc)
        else:
            raise AssertionError(f"expected TypeError for {obj!r}")

print("OK")
