# An exception class with an ordinary Python class among its bases inherits
# that class's __dict__ and __weakref__ getset descriptors, and they are data
# descriptors: the attribute lookup finds them before the exception's own
# answer.  exc_getattr returned the descriptor object itself, uncalled, so
# `self.__dict__` was a getset_descriptor -- and urllib.error.HTTPError
# (URLError plus urllib.response.addinfourl, a tempfile wrapper whose
# __getattr__ reads self.__dict__['file']) failed every attribute miss with
# "'getset_descriptor' object is not subscriptable".
import weakref


class Mixin:
    def __getattr__(self, name):
        return self.__dict__["fallback"]


class AfterException(Exception, Mixin):
    def __init__(self):
        self.fallback = "from the dict"


class BeforeException(Mixin, ValueError):
    def __init__(self):
        self.fallback = "before"


class OSErrorMixin(OSError, Mixin):
    def __init__(self):
        self.fallback = "os"


for cls in (AfterException, BeforeException, OSErrorMixin):
    e = cls()
    print(cls.__name__, type(e.__dict__).__name__, sorted(e.__dict__),
          getattr(e, "__notes__", ()), e.anything)
    e.extra = 1
    print("  after a store:", sorted(e.__dict__))
    r = weakref.ref(e)
    print("  weakref alive:", r() is e)

import urllib.error

x = urllib.error.HTTPError("url", 405, "METHOD NOT ALLOWED", None, None)
print("HTTPError", type(x.__dict__).__name__, getattr(x, "__notes__", ()))
x.add_note("note")
print("HTTPError notes", x.__notes__)
