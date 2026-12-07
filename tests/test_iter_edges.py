"""Iterator pickle/reduce, reentrant callable_iterator exhaustion, and for-loop locations."""

import builtins
import contextlib
import pickle
import traceback


class CallableCounter:
    def __init__(self):
        self.i = 0

    def __call__(self):
        i = self.i
        self.i += 1
        return i


# 1. callable_iterator pickling via __reduce__
it = iter(CallableCounter(), 5)
assert next(it) == 0
assert next(it) == 1
restored = pickle.loads(pickle.dumps(it))
print("callable_pickle:", list(restored))
# Exhausted callable_iterator reduce
list(it)
print("callable_exhausted_reduce:", it.__reduce__())


# 2. callable_iterator reentrant exhaustion (gh-101892)
def test_reentrant_exhaustion():
    HAS_MORE = 1
    NO_MORE = 2

    def spam():
        if spam.is_recursive:
            return NO_MORE
        spam.is_recursive = True
        list(spam.iterator)
        return HAS_MORE

    spam.is_recursive = False
    spam.iterator = iter(spam, NO_MORE)
    try:
        v = next(spam.iterator)
        print("reentrant:", "GOT", v)
    except StopIteration:
        print("reentrant:", "StopIteration")


test_reentrant_exhaustion()


# 3. __reduce__ mutating builtins["iter"] / builtins["reversed"] during lookup
def test_reduce_mutating_builtins():
    builtins_dict = builtins.__dict__
    orig = {"iter": iter, "reversed": reversed}

    class CustomStr(str):
        def __new__(cls, name, iterator):
            self = super().__new__(cls, name)
            self.name = name
            self.iterator = iterator
            return self

        def __eq__(self, other):
            list(self.iterator)
            return other == self.name

        def __hash__(self):
            return hash(self.name)

    def run(builtin_name, *args):
        it = orig[builtin_name](*args) if builtin_name == "iter" else args[0]
        del builtins_dict[builtin_name]
        builtins_dict[CustomStr(builtin_name, it)] = orig[builtin_name]
        return it.__reduce__()

    try:
        print("mut_str:", run("iter", "xyz") == (orig["iter"], ("",)))
        print("mut_list:", run("iter", [1, 2, 3]) == (orig["iter"], ([],)))
        print("mut_rev_list:", run("reversed", orig["reversed"]([1, 2, 3])) == (orig["reversed"], ([],)))
        for label, case in (
            ("bytes", (bytes(4),)),
            ("bytearray", (bytearray(4),)),
            ("tuple", ((1, 2, 3),)),
            ("callable", (lambda: 0, 0)),
            ("ga", (tuple[int],)),
        ):
            print(f"mut_{label}:", run("iter", *case) == (orig["iter"], ((),)))
    finally:
        for k, v in orig.items():
            with contextlib.suppress(KeyError):
                del builtins_dict[k]
            builtins_dict[k] = v


test_reduce_mutating_builtins()


# 3b. Custom __builtins__ returning fresh object, immediate int, or missing key
class FreshMapping(dict):
    def __getitem__(self, key):
        if key == "iter":
            return object()
        raise KeyError(key)


res_fresh = eval("it.__reduce__()", {"__builtins__": FreshMapping(), "it": iter([1])})
print("fresh_builtins_iter:", type(res_fresh[0]) is object, res_fresh[1])

res_imm = eval("it.__reduce__()", {"__builtins__": {"iter": 42}, "it": iter(list[int])})
print("imm_builtins_iter:", res_imm[0], len(res_imm[1]))

for expr, obj in (("it.__reduce__()", iter([1])), ("it.__reduce__()", reversed([1]))):
    try:
        eval(expr, {"__builtins__": {}, "it": obj})
        print("missing_builtins: NO_ERROR")
    except Exception as e:
        print("missing_builtins:", type(e).__name__)


# 4. for-loop GET_ITER and FOR_ITER exception source locations
class BrokenIter:
    def __init__(self, iter_raises=False, next_raises=False):
        self.iter_raises = iter_raises
        self.next_raises = next_raises

    def __iter__(self):
        if self.iter_raises:
            raise RuntimeError("iter")
        return self

    def __next__(self):
        if self.next_raises:
            raise RuntimeError("next")
        raise StopIteration


def iter_raises_fn():
    try:
        for x in BrokenIter(iter_raises=True):
            pass
    except RuntimeError as e:
        return e


def next_raises_fn():
    try:
        for x in BrokenIter(next_raises=True):
            pass
    except RuntimeError as e:
        return e


for fn, expected in (
    (iter_raises_fn, "BrokenIter(iter_raises=True)"),
    (next_raises_fn, "BrokenIter(next_raises=True)"),
):
    e = fn()
    f = traceback.extract_tb(e.__traceback__)[0]
    co = fn.__code__
    print(fn.__name__, f.lineno == co.co_firstlineno + 2, expected in f.line)
