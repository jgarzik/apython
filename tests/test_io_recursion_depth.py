# Regression test: TextIOWrapper.write() (including print() on sys.stdout) must
# not exhaust a tight recursion limit near sys.getrecursionlimit() - 1.
import sys

orig_limit = sys.getrecursionlimit()
try:
    # Measure current depth
    def cur_depth():
        d = 0
        f = sys._getframe(1)
        while f is not None:
            d += 1
            f = f.f_back
        return d

    base = cur_depth()
    sys.setrecursionlimit(base + 25)
    limit = sys.getrecursionlimit()

    def recurse(depth, lim):
        if depth >= lim:
            return depth
        print(f"depth={depth}")
        return recurse(depth + 1, lim)

    reached = recurse(base + 1, limit)
    print("reached:", reached == limit)
finally:
    sys.setrecursionlimit(orig_limit)
