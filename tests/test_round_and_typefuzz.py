"""Regression tests for int.__round__(None), object.__doc__, and builtin error parity."""

def check_err(fn):
    try:
        r = fn()
    except Exception as e:
        print(f"{type(e).__name__}: {e}")
    else:
        print(f"OK: {r!r}")

check_err(lambda: (1).__round__(None))
check_err(lambda: (1.5).__round__(None))
check_err(lambda: round(1, None))
check_err(lambda: round(1.5, None))
check_err(lambda: (1).__round__("s"))
check_err(lambda: (1).__round__(1.5))
check_err(lambda: round("s"))
check_err(lambda: round("s", 1))
check_err(lambda: round("s", "bad"))

class Idx:
    def __index__(self):
        return 1

print("round idx:", round(1.23, Idx()), (12).__round__(Idx()))

check_err(lambda: pow(2, "s", 7))
check_err(lambda: pow(2, None, 7))
check_err(lambda: pow(2, 1.5, 7))
check_err(lambda: pow(2.0, 3, 7))

check_err(lambda: int.from_bytes("s"))
check_err(lambda: int.from_bytes(True))
check_err(lambda: int.from_bytes(1))

check_err(lambda: compile("1", 1, "exec"))
check_err(lambda: compile("1", None, "exec"))
check_err(lambda: compile("1", "a", 1))
check_err(lambda: compile("1", "a", None))

check_err(lambda: type(1, (), {}))
check_err(lambda: type(None, (), {}))

check_err(lambda: "abc".replace(None, "x"))
check_err(lambda: "abc".translate(object))

print("object.__doc__:", repr(object.__doc__))
print("None.__doc__:", repr(None.__doc__))
print("object dict keys:", list(vars(object).keys()))
