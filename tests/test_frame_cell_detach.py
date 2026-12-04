# A detached frame snapshot for an inner closure must hold the cell object
# rather than eagerly dereferencing it into f_locals at detach time: deleting
# the cell variable in the enclosing function must release its value even while
# the inner frame stays alive on an exception traceback, and subsequent reads
# of f.f_locals must observe the cell's live state.

import gc
import weakref


def run_cell_test():
    class Box:
        pass

    box = Box()
    wr = weakref.ref(box)
    holder = [box]
    exc = None

    def inner():
        if holder:
            raise ValueError("boom")

    try:
        inner()
    except ValueError as e:
        exc = e

    # inner's frame is now detached and kept alive by exc.__traceback__.
    tb_frame = exc.__traceback__.tb_next.tb_frame
    del box
    # Deleting the cell variable in the enclosing scope must empty the cell
    # and drop the only reference to holder (and Box), without needing GC.
    gc.disable()
    try:
        del holder
        box_dead = wr() is None
    finally:
        gc.enable()

    print("box_dead_after_cell_del", box_dead)
    print("holder_in_f_locals", "holder" in tb_frame.f_locals)
    print("exc_referrers", len(gc.get_referrers(exc)))


def run_live_cell_update_test():
    x = 1

    def inner():
        _ = x
        raise ValueError("boom")

    try:
        inner()
    except ValueError as e:
        tb_frame = e.__traceback__.tb_next.tb_frame

    x = 2
    after_update = tb_frame.f_locals.get("x")
    del x
    after_del = "x" in tb_frame.f_locals
    print("after_update", after_update, "after_del", after_del)


run_cell_test()
run_live_cell_update_test()
