# Creating and freeing many instances of a types.ModuleType subclass (as jinja2's
# ModuleLoader._TemplateModule does) must keep the subclass type's refcount
# balanced rather than underflowing and freeing the class while still alive.
import gc
import types
import weakref


class SubModule(types.ModuleType):
    pass


# Creating and dropping instances must not decrement SubModule's refcount to 0
for i in range(50):
    m = SubModule(f"mod_{i}")
    m.x = i
    p = weakref.proxy(m)
    assert p.x == i
    del m
    try:
        _ = p.x
        raise AssertionError("proxy should be dead")
    except ReferenceError:
        pass

gc.collect()
m = SubModule("still_alive")
m.answer = 42
print(type(m).__name__, m.__name__, m.answer)

# Cyclic ModuleType subclass instances collected by GC must also stay valid
for i in range(20):
    m = SubModule(f"cyc_{i}")
    m.self_ref = m
    del m
gc.collect()
m2 = SubModule("after_gc")
print(type(m2).__name__, m2.__name__)

# Cycle between a dynamically created ModuleType subclass and its instance
def make_cycle():
    class TempMod(types.ModuleType):
        pass
    inst = TempMod("temp")
    TempMod.inst = inst
    return weakref.ref(TempMod), weakref.ref(inst)


w_cls, w_inst = make_cycle()
gc.collect()
print("cycle_collected:", w_cls() is None, w_inst() is None)
