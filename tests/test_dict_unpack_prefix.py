"""A bulk unpack can hand an overlapping suffix back to the general merge."""

left = {"existing": 10, "last": None}
right = {"first_new": 1, "existing": 20, "second_new": 3}
merged = {**left, **right}
assert list(merged.items()) == [
    ("existing", 20), ("last", None), ("first_new", 1), ("second_new", 3)
]
assert left == {"existing": 10, "last": None}
assert right == {"first_new": 1, "existing": 20, "second_new": 3}

# Sources with holes must preserve order and omit the deleted key.
del right["existing"]
right["boxed"] = 1 << 80
assert list({**left, **right}.items()) == [
    ("existing", 10), ("last", None), ("first_new", 1),
    ("second_new", 3), ("boxed", 1 << 80),
]
