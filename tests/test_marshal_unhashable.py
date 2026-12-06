# marshal.loads of a set, frozenset or dict whose element or key is
# unhashable raises TypeError, as CPython does.  The add/set result went
# unchecked: reading carried on past the failure, the stream then ran dry and
# EOFError was what surfaced -- and the half-built container leaked.
import marshal

cases = [
    ("set", b'<\x02\x00\x00\x00[\x00\x00\x00\x00'),
    ("frozenset", b'>\x02\x00\x00\x00[\x00\x00\x00\x00'),
    ("dict key", b'{[\x00\x00\x00\x000'),
    ("set, complete", b'<\x02\x00\x00\x00[\x00\x00\x00\x00N'),
    ("dict, complete", b'{[\x00\x00\x00\x00NN0'),
    ("list", b'[\x02\x00\x00\x00NN'),
]
for name, data in cases:
    try:
        print(name, "->", marshal.loads(data))
    except Exception as e:
        print(name, type(e).__name__, e)

# A hashable set round-trips.
print(marshal.loads(marshal.dumps({1, 2, (3, 4)})) == {1, 2, (3, 4)})
print(marshal.loads(marshal.dumps({"k": [1]})))
