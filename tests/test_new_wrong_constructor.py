# T.__new__(cls) is refused when cls is built by some other constructor,
# including the types that cannot be instantiated at all.
import os, sys, time
from collections import OrderedDict


def attempt(f):
    try:
        print(type(f()).__name__)
    except TypeError as e:
        print(e)


for tp in (type(sys.flags), type(sys.version_info), time.struct_time, os.stat_result):
    attempt(lambda: tuple.__new__(tp))
    attempt(lambda: tuple.__new__(tp, (1, 2)))
for tp in (type(sys.flags), type(sys.version_info)):
    attempt(lambda: tp())
    attempt(lambda: tp.__new__(tp))
attempt(lambda: int.__new__(bool))
attempt(lambda: object.__new__(OrderedDict))
attempt(lambda: dict.__new__(OrderedDict))
attempt(lambda: OrderedDict.__new__(OrderedDict))
attempt(lambda: OrderedDict.__new__(dict))
