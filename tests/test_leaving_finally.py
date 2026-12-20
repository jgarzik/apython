# Leaving loops and blocks through a finally body that leaves them itself.
import itertools

log = []


def tick():
    log.append("k")
    if log.count("k") > 30:
        raise KeyError("k")
    return 1


class Manager:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        log.append("x")


blocks = {
    "for": "for c in (7, 8):",
    "while": "while tick():",
    "with": "with Manager():",
    "for for": "for c in (7, 8):\n     for e in (5, 6):",
    "for with": "for c in (7, 8):\n     with Manager():",
    "with for": "with Manager():\n     for e in (5, 6):",
    "for try": "for c in (7, 8):\n     try:\n      for e in (3, 4):\n       return 9\n"
               "     finally:\n      log.append('in')\n    if a:",
}
leaves = ["return", "return c", "return (1, c, a)", "break", "continue", "1/0"]
finals = ["return", "return 3", "return a", "break", "continue", "tick()", "z = 1",
          "for q in (1, 2): break", "for q in (1, 2):\n     return q",
          "try: return 4\n   finally: log.append(5)", "with Manager(): return 6"]
for (name, block), leave in itertools.product(blocks.items(), leaves):
    results = []
    for final, looped in itertools.product(finals, (False, True)):
        src = ("def f(a, c=0):\n"
               + (" for b in (1, 2, 3):\n" if looped else " if 1:\n")
               + f"  try:\n    {block}\n       {leave}\n    log.append('y')\n"
               + f"  finally:\n   {final}\n  log.append('w')\n return log.append('end')\n")
        log.clear()
        ns = {"log": log, "tick": tick, "Manager": Manager}
        try:
            exec(compile(src, "leave", "exec"), ns)
            result = repr(ns["f"](1))
        except SyntaxError as e:
            result = f"{e.msg} {e.lineno}:{e.offset}"
        except (KeyError, ZeroDivisionError) as e:
            result = type(e).__name__
        results.append(f"{result}/{''.join(map(str, log))[-8:]}")
    print(name, "|", leave, "|", *results)
