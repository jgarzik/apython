# Regression test: BaseException/subclass __str__ & __repr__ descriptors,
# builtins.__doc__, builtin iterator docstrings, and code.__repr__.
import builtins
import re

print("builtins_doc:", isinstance(builtins.__doc__, str) and builtins.__doc__.startswith("Built-in functions,"))

# Direct unbound dunder calls on BaseException and subclasses
print("BaseException.__str__:", repr(BaseException.__str__(ValueError("hi"))))
print("BaseException.__repr__:", repr(BaseException.__repr__(ValueError("hi"))))
print("KeyError.__str__:", repr(KeyError.__str__(KeyError("k"))))
print("OSError.__str__:", repr(OSError.__str__(OSError(2, "no file"))))
print("SyntaxError.__str__:", repr(SyntaxError.__str__(SyntaxError("bad"))))
print("UnicodeDecodeError.__str__:", repr(UnicodeDecodeError.__str__(UnicodeDecodeError("utf-8", b"\xff", 0, 1, "bad"))))
print("UnicodeEncodeError.__str__:", repr(UnicodeEncodeError.__str__(UnicodeEncodeError("ascii", "\u00ff", 0, 1, "bad"))))
print("UnicodeTranslateError.__str__:", repr(UnicodeTranslateError.__str__(UnicodeTranslateError("\u00ff", 0, 1, "bad"))))
print("BaseExceptionGroup.__str__:", repr(BaseExceptionGroup.__str__(BaseExceptionGroup("g", [ValueError("x")]))))

# Wrong receiver type raises TypeError
for fn in (BaseException.__str__, BaseException.__repr__, KeyError.__str__):
    try:
        fn(42)
        print("wrong_recv: NO_ERROR")
    except TypeError:
        print("wrong_recv: TypeError")

# Builtin iterator docstrings
for tp in (reversed, enumerate, zip, filter, map):
    print(f"{tp.__name__}.__iter__.__doc__:", isinstance(tp.__iter__.__doc__, str) and len(tp.__iter__.__doc__) > 0)

# code.__repr__
def sample_func():
    pass

r = repr(sample_func.__code__)
print("code_repr_match:", bool(re.match(r'^<code object sample_func at 0x[0-9a-f]+, file ".*", line \d+>$', r)))
r0 = repr(sample_func.__code__.replace(co_firstlineno=0))
print("code_repr_line0:", r0.endswith(", line -1>"))
r_empty = repr(sample_func.__code__.replace(co_name="", co_filename=""))
print("code_repr_empty:", bool(re.match(r'^<code object  at 0x[0-9a-f]+, file "", line \d+>$', r_empty)))
