# Test core object/descriptor/weakref/structseq/type.__name__ conformance gaps.
import gc
import inspect
import os
import sys
import time
import unittest.mock
import weakref
from enum import Enum

# 1. Custom __setattr__ must run before a read-only @property data descriptor.
class CustomSetAttr:
    def __init__(self):
        object.__setattr__(self, "_cls", None)

    @property
    def __class__(self):
        return self._cls if self._cls is not None else type(self)

    def __setattr__(self, name, value):
        if name == "__class__":
            object.__setattr__(self, "_cls", value)
            return
        object.__setattr__(self, name, value)

obj = CustomSetAttr()
obj.__class__ = int
print("custom_setattr_class:", obj.__class__ is int)

m = unittest.mock.Mock()
m.__class__ = int
print("mock_class:", m.__class__ is int)

# 2. del func.__annotations__ and func.__annotations__ = None reset to {}.
def annotated(x: int) -> str:
    return str(x)

print("ann_before:", annotated.__annotations__)
del annotated.__annotations__
print("ann_after_del:", annotated.__annotations__)
annotated.__annotations__ = {"a": 1}
annotated.__annotations__ = None
print("ann_after_none:", annotated.__annotations__)
try:
    annotated.__annotations__ = 123
except TypeError as e:
    print("ann_bad:", type(e).__name__)

# 3. Weakref callback exceptions must invoke sys.unraisablehook.
seen = []
orig_hook = sys.unraisablehook
def hook(args):
    seen.append((args.exc_type.__name__, args.object is bad_cb))

def bad_cb(ref):
    raise ValueError("boom from weakref")

class Target:
    pass

sys.unraisablehook = hook
try:
    t = Target()
    w = weakref.ref(t, bad_cb)
    del t
    gc.collect()
finally:
    sys.unraisablehook = orig_hook
print("weakref_unraisable:", seen, w() is None)

# 4. Type __name__ returns a stable object identity so inspect.classify_class_attrs finds it.
class Color(Enum):
    RED = 1

print("enum_name_identity:", Color.__name__ is Color.__name__)
print("int_name_identity:", int.__name__ is int.__name__)
attrs = [a.name for a in inspect.classify_class_attrs(Color)]
print("enum_classify_has_name:", "__name__" in attrs)

# 5. Heap-allocated structseq types (time.struct_time, os.stat_result, os.terminal_size)
# allow setting/deleting attributes on the type, while sys.version_info stays immutable.
st = time.gmtime()
type(st)._apy_test_attr = st
print("struct_time_attr:", type(st)._apy_test_attr is st)
del type(st)._apy_test_attr
os.stat_result._apy_test_attr = 42
print("stat_result_attr:", os.stat_result._apy_test_attr)
del os.stat_result._apy_test_attr
os.terminal_size._apy_test_attr = 99
print("terminal_size_attr:", os.terminal_size._apy_test_attr)
del os.terminal_size._apy_test_attr
try:
    type(sys.version_info)._apy_test_attr = 1
    print("version_info_mut: unexpected")
except TypeError:
    print("version_info_mut: TypeError")
