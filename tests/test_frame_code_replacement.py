"""Replacing a function's code affects the next call, including IC hits."""

import sys
from threading import Event, Thread


def invoke(func, replace):
    return func(replace)


def replacement(replace):
    return "replacement"


# The function is the only lasting owner of its original compiled code.
namespace = {"new_code": replacement.__code__, "sys": sys}
exec("""
def run(replace):
    if replace:
        run.__code__ = new_code
    return sys._getframe().f_code.co_name
""", namespace)
run = namespace["run"]
for _ in range(8):
    assert invoke(run, False) == "run"
assert invoke(run, True) == "run"
assert invoke(run, False) == "replacement"


# Keyword binding takes the same kind of code snapshot.
exec("""
def run(replace):
    if replace:
        run.__code__ = new_code
    return sys._getframe().f_code.co_name
""", namespace)
run = namespace["run"]
assert run(replace=True) == "run"
assert run(replace=False) == "replacement"


def replacement_getter(self):
    return "replacement"


namespace = {"new_code": replacement_getter.__code__, "sys": sys}
exec("""
class Example:
    replace = False

    @property
    def value(self):
        if self.replace:
            Example.value.fget.__code__ = new_code
        return sys._getframe().f_code.co_name
""", namespace)


def read_property(obj):
    return obj.value


obj = namespace["Example"]()
for _ in range(8):
    assert read_property(obj) == "value"
obj.replace = True
assert read_property(obj) == "value"
assert read_property(obj) == "replacement"


# Keep a frame active while another thread publishes a new code object.
entered = Event()
swapped = Event()


def after_swap():
    return "replacement"


namespace = {"entered": entered, "swapped": swapped, "sys": sys}
exec("""
def original():
    entered.set()
    assert swapped.wait(5)
    return sys._getframe().f_code.co_name
""", namespace)
original = namespace["original"]


def swap_code():
    if entered.wait(5):
        original.__code__ = after_swap.__code__
        swapped.set()


worker = Thread(target=swap_code)
worker.start()
try:
    assert original() == "original"
    assert original() == "replacement"
finally:
    worker.join()
