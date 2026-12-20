"""ossaudiodev without a sound card: its names, checks and errors."""
import os
import sys
import warnings

with warnings.catch_warnings(record=True) as caught:
    warnings.simplefilter("always")
    import ossaudiodev as o
print([(w.category.__name__, str(w.message), os.path.basename(w.filename))
       for w in caught])
for name in ("AUDIODEV", "MIXERDEV"):
    os.environ.pop(name, None)


def t(f, *args):
    try:
        r = f(*args)
    except Exception as e:
        r = type(e).__name__, str(e)
    if type(r).__module__ == "ossaudiodev":
        r = type(r)
    print(r)


print(sorted((n, v) for n, v in vars(o).items() if type(v) in (int, list)
             and not n.startswith("_")))
print(sorted(n for n in dir(o) if not n.startswith("_")))
print(o.error is o.OSSAudioError, o.OSSAudioError.__mro__, o.OSSAudioError.__doc__)
t(o.open)
t(o.open, "x")
t(o.open, "w", "x")
t(o.open, 1)
t(o.open, "/dev/null", None)
t(o.open, "a\0", "r")
t(o.open, "a", "b", "c")
t(o.open, "/dev/null", "w")
t(o.open, "/nonexistent", "r")
os.environ["AUDIODEV"] = "/dev/zero"
t(o.open, "rw")
t(o.openmixer, 1)
t(o.openmixer, 1, 2)
t(o.openmixer, "/nonexistent")
t(o.openmixer, "/dev/null")

m = o.openmixer("/dev/null")
T = type(m)
print(T, T.__doc__, isinstance(m.fileno(), int), os.get_inheritable(m.fileno()))
t(T)
t(setattr, m, "x", 1)
t(setattr, T, "x", 1)
t(type, "Q", (T,), {})
for name, argses in (
        ("get", ((), ("a",), (1.5,), (26,), (-1,), (25,), (0,), (1 << 40,), (1, 2))),
        ("set", ((0,), (0, 1), (0, None), (0, {}), (0, (1, 2, 3)), (0, (1, "a")), (0, "ab"),
                 (50, (1, 200)), (0, (1, 200)), (0, (-1, 0)), (0, (1, 2)), (0, [1, 2]))),
        ("controls", ((), (1,), (1, 2))), ("stereocontrols", ((),)),
        ("reccontrols", ((),)), ("get_recsrc", ((), (1,))),
        ("set_recsrc", ((), (1,), ("a",), (-1 << 40,)))):
    for args in argses:
        print(name, args, end=" ")
        t(getattr(m, name), *args)
with m as same:
    print(same is m)
t(m.close)
for name in ("get", "set", "controls", "set_recsrc", "fileno", "__enter__", "__exit__"):
    print(name, end=" ")
    t(getattr(m, name))
