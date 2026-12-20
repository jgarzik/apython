# When the collector runs by itself.  A full pass costs in proportion to all
# that lives, so building n objects must not set off a number of them that
# grows with n; allocations count whether or not the object is tracked yet; and
# garbage made by exec() and def is found without a gc.collect().
import gc
import itertools

passes = []
gc.collect()
gc.callbacks.append(
    lambda phase, info: passes.append(info["generation"]) if phase == "start" else None)


def counted(fn):
    passes.clear()
    kept = fn()
    seen = [passes.count(g) for g in range(3)]
    del kept
    gc.collect()
    return seen


young, middle, full = counted(lambda: [(i, []) for i in range(200000)])
print("many containers:", 400 < young < 700, 30 < middle < 70, full <= 5)

# The next list's tuples come off the free list, and are not counted.
young, middle, full = counted(
    lambda: [len(list(itertools.permutations(range(6)))) for _ in range(300)][:1])
print("tuples used again:", young < 10, full == 0)


def make_functions():
    for _ in range(20000):
        exec("def f(): return 0", {})
young, middle, full = counted(make_functions)
print("exec and def:", young > 20, middle > 1)


def nothing():
    gc.set_threshold(0)
    kept = [[] for _ in range(5000)]
    gc.set_threshold(700, 10, 10)
    return kept
print("threshold 0:", counted(nothing))

gc.disable()
print("disabled:", counted(lambda: [[] for _ in range(5000)]))
gc.enable()

# One pass for each threshold crossed, over the oldest generation due.
gc.set_threshold(100, 2, 1000)
passes.clear()
kept = [[] for _ in range(2000)]
gc.set_threshold(700, 10, 10)
print("middle passes:", [len(list(run)) for g, run in itertools.groupby(passes[1:-3])
                         if g == 0][1:4], 2 in passes)

# A full pass starts the counts over and empties the free lists.
gc.collect()
before = gc.get_count()
x = []
after = gc.get_count()
print("counts:", before[1:] == after[1:] == (0, 0), after[0] > before[0])
