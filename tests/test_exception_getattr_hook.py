# __getattr__ on an exception class is the same hook as on any other class:
# it runs when the ordinary lookup -- the native fields, the instance dict,
# the class -- has found nothing (slot_tp_getattr_hook).  An AttributeError
# out of it says "absent", so getattr() with a default and hasattr() answer;
# anything else it raises propagates out of every one of them.


class Hooked(Exception):
    level = "class"

    def __getattr__(self, name):
        if name == "magic":
            return 42
        if name == "boom":
            raise ValueError("no " + name)
        raise AttributeError("hook says no " + name)


def probe(obj, name):
    out = []
    for how in ("getattr3", "getattr2", "hasattr", "dot"):
        try:
            if how == "getattr3":
                r = getattr(obj, name, "default")
            elif how == "getattr2":
                r = getattr(obj, name)
            elif how == "hasattr":
                r = hasattr(obj, name)
            else:
                r = _dot(obj, name)
            out.append("%s=%r" % (how, r))
        except Exception as x:
            out.append("%s raised %s(%s)" % (how, type(x).__name__, x))
    print(name + ":", "; ".join(out))


def _dot(obj, name):
    # A real LOAD_ATTR site per name, warm after the first loop.
    if name == "magic":
        return obj.magic
    if name == "boom":
        return obj.boom
    if name == "zzz":
        return obj.zzz
    if name == "__notes__":
        return obj.__notes__
    if name == "args":
        return obj.args
    if name == "level":
        return obj.level
    raise AssertionError(name)


e = Hooked(123)
for _ in range(3):
    for name in ("magic", "boom", "zzz", "__notes__", "args", "level"):
        probe(e, name)

# What the ordinary lookup finds never reaches the hook: the native args,
# an instance attribute, a class attribute.
e.mine = "instance"
print(e.args, e.mine, e.level)


# An OSError subclass reads its own native fields first.
class OS(OSError):
    def __getattr__(self, name):
        if name == "boom":
            raise ValueError("os boom")
        return "os " + name


o = OS(2, "gone")
print(o.errno, o.strerror, o.magic, getattr(o, "zz", None))
try:
    getattr(o, "boom", None)
except ValueError as x:
    print("os raised", x)


# A method call goes through the same hook, and what it returns is not
# bound -- it is the hook's answer, used as it is.
class Calls(Exception):
    def __getattr__(self, name):
        return lambda *a: (name, a)


print(Calls().anything(1, 2))


# An AttributeError subclass from the hook is still "absent".
class Sub(AttributeError):
    pass


class SubHook(Exception):
    def __getattr__(self, name):
        raise Sub("sub " + name)


print(getattr(SubHook(), "x", "default"), hasattr(SubHook(), "x"))
try:
    SubHook().x
except AttributeError as x:
    print(type(x).__name__, x)


# __getattr__ = None is not absent: calling it fails.
class NoneHook(Exception):
    __getattr__ = None


try:
    NoneHook().x
except TypeError as x:
    print("TypeError", x)
