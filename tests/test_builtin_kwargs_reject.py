"""Differential tests for builtin keyword argument rejection and messages."""

import sys

# 1. Bound builtin method rejecting keyword arguments (short <= 16 args path)
for label, fn in [
    ("str.upper bound", "".upper),
    ("list.append bound", [].append),
    ("dict.keys bound", {}.keys),
]:
    try:
        fn(x=1)
        print(label, "ACCEPTED")
    except TypeError as e:
        print(label, str(e))

# 2. Bound builtin method rejecting keyword arguments (> 16 args heap path)
f = "".upper
try:
    f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, x=1)
    print("bound >16 ACCEPTED")
except TypeError as e:
    print("bound >16:", str(e))

# 3. Ensure kw_names_pending is cleared after rejection (subsequent normal call works)
print("after bound reject:", "abc".upper())

# 4. Unbound method descriptors with receiver + keyword arguments
for label, fn, arg in [
    ("str.upper unbound", str.upper, "a"),
    ("list.append unbound", list.append, []),
]:
    try:
        fn(arg, x=1)
        print(label, "ACCEPTED")
    except TypeError as e:
        print(label, str(e))

# 5. Unbound method descriptor with ONLY keyword arguments (missing receiver)
for label, fn in [
    ("str.upper kw-only", str.upper),
    ("list.append kw-only", list.append),
]:
    try:
        fn(foo=1)
        print(label, "ACCEPTED")
    except TypeError as e:
        print(label, str(e))

# 6. Subsequent normal call after unbound rejection
print("after unbound reject:", str.upper("xyz"))

# 7. Slot wrappers rejecting keyword arguments (unbound and bound)
try:
    int.__add__(1, x=2)
    print("int.__add__ unbound ACCEPTED")
except TypeError as e:
    print("int.__add__ unbound:", str(e))

try:
    (1).__add__(x=2)
    print("int.__add__ bound ACCEPTED")
except TypeError as e:
    print("int.__add__ bound:", str(e))

# 8. Plain builtin function with fixed max_args rejecting keyword arguments
import _functools

try:
    _functools.reduce(x=1)
    print("reduce ACCEPTED")
except TypeError as e:
    print("reduce:", str(e))
