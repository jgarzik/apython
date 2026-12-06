"""Merging a set reuses each entry's hash. A list supplies fresh keys."""

calls = []


class Key:
    def __hash__(self):
        calls.append("hash")
        return 1


key = Key()
source = {key}
calls.clear()
assert len({*source, *{2}}) == 2
assert len({2} | source) == 2
dst = {2}
dst |= source
assert len(dst) == 2
dst = {2}
dst.update(source)
assert len(dst) == 2
assert calls == []

assert len({2}.union([key])) == 2
assert calls == ["hash"]

calls.clear()
assert {key, 2} >= source
assert len({key, 2} & source) == 1
assert calls == ["hash", "hash"]  # Each literal hashes its own key once.
