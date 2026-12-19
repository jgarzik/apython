"""The wording of a refused call, for builtins that word their own."""
import collections

for f in (lambda: id(), lambda: id(1, 2), lambda: hash(), lambda: hash(1, 2),
          lambda: pow(), lambda: pow(1), lambda: pow(1, 2, 3, 4), lambda: pow(1, foo=2),
          lambda: pow(1, 2, base=3), lambda: pow(exp=2), lambda: pow(exp=2, base=3),
          lambda: pow(2, 5, mod=7), lambda: pow(2, 5, None), lambda: pow(2, exp=5, mod=None),
          lambda: pow(1, 2, 3, mod=4), lambda: collections.deque().index(x=2),
          lambda: collections.deque().append(x=2), lambda: collections.deque().append()):
    try:
        print(f())
    except Exception as e:
        print(type(e).__name__, e)
