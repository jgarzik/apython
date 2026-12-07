# 1. marshal.dumps(code) must write despecialized bytecode (identical before
#    and after hot execution that populates inline caches).
# 2. _imp.create_builtin / BuiltinImporter on an uncached builtin module must
#    return a module ready for the caller's spec.loader without clobbering the
#    previously imported module's __loader__.

import _imp
import errno
import importlib.machinery
import marshal
import sys


class Box:
    def __init__(self, x):
        self.x = x


def hot(box, n):
    total = 0
    for _ in range(n):
        total += box.x
    return total


before = marshal.dumps(hot.__code__)
assert hot(Box(3), 50) == 150
after = marshal.dumps(hot.__code__)
print("marshal_stable:", before == after)
print("co_code_stable:", marshal.loads(after).co_code == hot.__code__.co_code)

orig_errno = sys.modules["errno"]
orig_loader = orig_errno.__loader__
sys.modules.pop("errno")
try:
    sentinel_loader = object()
    spec = importlib.machinery.ModuleSpec("errno", sentinel_loader)
    fresh = _imp.create_builtin(spec)
    print("fresh_is_orig:", fresh is orig_errno)
    print("fresh_loader:", getattr(fresh, "__loader__", None))
    print("orig_loader_preserved:", orig_errno.__loader__ is orig_loader)
finally:
    sys.modules["errno"] = orig_errno
