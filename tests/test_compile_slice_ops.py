# CPython 3.12 emits BINARY_SLICE and STORE_SLICE for 2-arg slice load,
# store, annotated store, and augmented store (and BUILD_SLICE for 3-arg).

import dis


def count_op(fn, opname):
    return sum(1 for ins in dis.Bytecode(fn) if ins.opname == opname)


def load_slices(x, a, b):
    return x[a:b], x[a:], x[:b], x[:]


def store_slices(x, a, b, y):
    x[a:b] = y
    x[a:] = y
    x[:b] = y
    x[:] = y


def aug_slice(x, a, b, y):
    x[a:b] += y
    return x


def long_slice(x, a, b, c):
    return x[a:b:c]


def long_store_slice(x, a, b, c, y):
    x[a:b:c] = y


def long_aug_slice(x, a, b, c, y):
    x[a:b:c] += y
    return x


def ann_slice(x, a, b, y):
    x[a:b]: list = y


print("load:", count_op(load_slices, "BINARY_SLICE"), count_op(load_slices, "BUILD_SLICE"))
print("store:", count_op(store_slices, "STORE_SLICE"), count_op(store_slices, "BUILD_SLICE"))
print("aug:", count_op(aug_slice, "BINARY_SLICE"), count_op(aug_slice, "STORE_SLICE"), count_op(aug_slice, "BUILD_SLICE"))
print("long:", count_op(long_slice, "BINARY_SLICE"), count_op(long_slice, "BUILD_SLICE"))
print("long_store:", count_op(long_store_slice, "STORE_SLICE"), count_op(long_store_slice, "BUILD_SLICE"))
print("long_aug:", count_op(long_aug_slice, "BINARY_SLICE"), count_op(long_aug_slice, "STORE_SLICE"), count_op(long_aug_slice, "BUILD_SLICE"))
print("ann:", count_op(ann_slice, "STORE_SLICE"), count_op(ann_slice, "BUILD_SLICE"))

# Runtime behavior verification
xs = [0, 1, 2, 3, 4]
print("load_val:", load_slices(xs, 1, 4))
ys = [0, 1, 2, 3, 4]
store_slices(ys, 1, 3, [9, 8])
print("store_val:", ys)
zs = [0, 1, 2, 3, 4]
print("aug_val:", aug_slice(zs, 1, 3, [99]))
ws = [0, 1, 2, 3, 4]
ann_slice(ws, 1, 3, [7])
print("ann_val:", ws)


class Recorder:
    def __init__(self):
        self.events = []

    def __getitem__(self, key):
        self.events.append(("get", key))
        return [10]

    def __setitem__(self, key, val):
        self.events.append(("set", key, val))


r = Recorder()
r[1:2] = [3]
r[:2] += [20]
r[:] = [4]
print("recorder:", r.events)
