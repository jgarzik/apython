"""What the types of the re module's objects hold, and how their methods and
attributes answer when reached through the type, an instance or a bad call."""

import copy
import re


pattern = re.compile("(?P<a>x)(y)?")
match = pattern.match("xyz")
scanner = pattern.scanner("xyx")
found = pattern.finditer("xx")


def attempt(f, *args, **kwargs):
    try:
        r = f(*args, **kwargs)
    except Exception as e:
        return type(e).__name__, str(e)
    if isinstance(r, re.Match):
        return r.group(), r.span()
    return r


hidden = {"__eq__", "__ne__", "__lt__", "__le__", "__gt__", "__ge__",
          "__hash__", "__repr__"}
for obj in pattern, match, scanner:
    cls = type(obj)
    print(cls, cls.__module__, cls.__qualname__)
    for name, value in sorted(vars(cls).items()):
        if name in hidden:
            continue
        print("  ", name, type(value).__name__, repr(value)[:90],
              getattr(value, "__text_signature__", "-"))
        if name not in ("__doc__", "__module__"):
            print("     ", repr(getattr(value, "__doc__", None)))
        if callable(value) and not name.startswith("__"):
            bound = getattr(obj, name)
            print("     ", bound.__name__,
                  bound.__qualname__, bound.__self__ is obj,
                  getattr(cls, name) is value)
    print([n for n in dir(obj) if not n.startswith("__")])
    print(attempt(setattr, obj, "pattern", 1), attempt(setattr, obj, "new", 1))
    print(attempt(delattr, obj, "pattern"), attempt(getattr, obj, "missing"))
    print(attempt(cls), attempt(iter, obj))
print(type(found), iter(found) is found, [m.span() for m in found],
      list(found))

# Attributes.
print(pattern.pattern, pattern.flags, pattern.groups, pattern.groupindex)
print(type(pattern.groupindex), type(re.compile("a").groupindex),
      re.compile("a").groupindex, attempt(pattern.groupindex.__class__))
print(match.re is pattern, match.string, match.pos, match.endpos, match.regs,
      match.lastindex, match.lastgroup)
plain = re.compile("a(b)?").search("xxa", 1, 3)
print(plain.pos, plain.endpos, plain.regs, plain.lastindex, plain.lastgroup)
print(re.compile("(?P<n>a)").match("a").lastgroup, scanner.pattern is pattern)
for name in "pattern", "flags", "groups", "groupindex":
    d = vars(re.Pattern)[name]
    print(name, d.__get__(pattern), d.__objclass__, d.__name__,
          attempt(d.__get__, match))
for name in "re", "pos", "endpos", "string", "lastindex", "lastgroup", "regs":
    d = vars(re.Match)[name]
    print(name, d.__get__(match), d.__objclass__, d.__name__,
          attempt(d.__get__, pattern))

# Methods, with every spelling of their arguments.
for name in "match", "fullmatch", "search", "findall":
    m = getattr(pattern, name)
    print(name, attempt(m, "axy"), attempt(m, "axy", 1), attempt(m, "axy", 1, 2),
          attempt(m, string="axy", pos=1, endpos=3), attempt(m, "axy", endpos=2))
    print(attempt(m), attempt(m, 1), attempt(m, "a", "b"),
          attempt(m, "a", 1, 2, 3), attempt(m, "a", other=1),
          attempt(m, "a", string="b"), attempt(m, b"xy"))
    print(attempt(getattr(re.Pattern, name)),
          attempt(getattr(re.Pattern, name), "x", "x"),
          attempt(getattr(re.Pattern, name), pattern, "xy"))
for name in "finditer", "scanner":
    m = getattr(pattern, name)
    print(name, attempt(m), attempt(m, 1), attempt(m, "a", other=1),
          attempt(m, b"x"), type(m("x")).__name__,
          type(m(string="x", pos=0, endpos=1)).__name__)
print([m.span() for m in pattern.finditer("xyxxy", 1, 4)])
for name in "sub", "subn":
    m = getattr(pattern, name)
    print(name, attempt(m, "-", "axyx"), attempt(m, "-", "axyx", 1),
          attempt(m, repl=lambda m: "<" + m[0] + ">", string="axyx", count=2),
          attempt(m), attempt(m, "-"), attempt(m, "-", "a", "b"),
          attempt(m, "-", "a", 1, 2), attempt(m, "-", 5))
print(attempt(pattern.split, "axybxc"), attempt(pattern.split, "axybxc", 1),
      attempt(pattern.split, string="axybxc", maxsplit=1), attempt(pattern.split),
      attempt(pattern.split, "a", 1, 2))
print(attempt(match.group), attempt(match.group, 0), attempt(match.group, "a", 2),
      attempt(match.group, "b"), attempt(match.group, 9), attempt(match.group, k=1))
print(attempt(match.groups), attempt(plain.groups), attempt(plain.groups, "-"),
      attempt(plain.groups, default="-"), attempt(plain.groups, 1, 2),
      attempt(plain.groups, other=1))
optional = re.match("(?P<a>a)(?P<b>b)?", "a")
print(attempt(optional.groupdict), attempt(optional.groupdict, "-"),
      attempt(optional.groupdict, default="-"), attempt(optional.groupdict, 1, 2))
for name in "start", "end", "span":
    m = getattr(optional, name)
    print(name, attempt(m), attempt(m, 1), attempt(m, "b"), attempt(m, 5),
          attempt(m, 1, 2), attempt(m, group=1))
print(attempt(match.expand, r"\1-\g<a>"), attempt(match.expand, template=r"\2"),
      attempt(match.expand), attempt(match.expand, 1, 2))
for obj in pattern, match:
    print(copy.copy(obj) is obj, copy.deepcopy(obj) is obj,
          obj.__copy__() is obj, obj.__deepcopy__({}) is obj,
          attempt(obj.__copy__, 1), attempt(obj.__deepcopy__))

# A scanner walks on from match to match, and stops for good at a failure.
scanner = pattern.scanner("xyxzx")
print(attempt(scanner.match), attempt(scanner.search), attempt(scanner.match),
      attempt(scanner.search), attempt(scanner.match, 1),
      attempt(scanner.search, 1))
scanner = pattern.scanner("zxxy", 1, 3)
print(attempt(scanner.match), attempt(scanner.match), attempt(scanner.match))


# The same site with objects of several types.
class Other:
    string = "other's"

    def search(self, s):
        return "other's " + s


def use(o):
    return o.search("xy")


def text(o):
    return o.string


for o in [pattern, Other(), re.compile("y"), Other()] * 30:
    r = use(o)
for o in pattern, Other(), re.compile("y"):
    print(attempt(use, o), end=" ")
print()
for o in [match, Other(), plain] * 30:
    text(o)
print(text(match), text(Other()), text(plain))
