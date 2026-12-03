# LOAD_FROM_DICT_OR_GLOBALS pushed a BORROWED reference.  dict_get answers
# with a Value and the guard was swept to `test rax, rax`, but the INCREF and
# the push below it still read rdx as a tag -- and rdx held dict_get's probe
# slot.  So the INCREF was skipped whenever that number did not look like
# TAG_PTR, and which names it happened to was a function of where they hashed.
# `class Inner[T](B)` with B a class attribute freed the base out from under
# the class being built: "TypeError: bases must be types", or an invalid free
# inside tuple_clear under valgrind.
#
# The opcode is only reached from a PEP 695 generic class whose bases name
# something in the enclosing CLASS scope.  Until our compiler learned to build
# the __classdict__ cell that needs, this file could only be run from
# CPython's .pyc; test_pep695_classdict covers the compiler half.


def a_class_body_reads_an_enclosing_name():
    """LOAD_FROM_DICT_OR_GLOBALS: the base came back BORROWED, so the class
    being built freed it.  Which names it happened to was a function of the
    probe slot the stale register held."""
    class Outer:
        B = list

        class Inner[T](B):
            pass

        class Second[T](B):
            pass

    return (Outer.Inner.__mro__[1].__name__, Outer.Second.__mro__[1].__name__,
            len(Outer.Inner([1, 2])))



print(a_class_body_reads_an_enclosing_name())


# The MISS: a name in neither the class dict, the globals nor the builtins.
# The handler released the class dict it had popped and then raised with the
# value stack still published from before the pop, so the unwinder released
# the dict a second time.  The namespace a metaclass's __prepare__ returned
# came out of every such NameError one reference short; clearing the frames
# of the traceback (as unittest's assertRaises does) then freed it while it
# was still referenced -- test_type_params' test_broken_class_namespace, a
# segfault under valgrind.
import gc
import sys
import traceback

NS = []


class Keep(type):
    def __prepare__(name, bases):
        d = {}
        NS.append(d)
        return d


def miss_in_generic_bases():
    class Bad(metaclass=Keep):
        class Inner[U](undefined_base):
            pass


def miss_in_generic_annotation():
    class Bad(metaclass=Keep):
        def f[T](x: undefined_annotation):
            pass


for fn in (miss_in_generic_bases, miss_in_generic_annotation):
    for _ in range(20):
        try:
            fn()
        except NameError as e:
            print_once = str(e)
            traceback.clear_frames(e.__traceback__)
        gc.collect()
    ns = NS[-1]
    NS.clear()
    print(fn.__name__, print_once, "| namespace alive:",
          sys.getrefcount(ns) >= 2, sorted(k for k in ns if not k.startswith("__")))
