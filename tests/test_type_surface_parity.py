"""Verify core type descriptors/methods and clean module namespaces vs CPython 3.12."""

import fcntl
import mmap
import re
import resource
import socket
import _socket
import sqlite3
import tempfile
import termios
import types


# 1. re.Match.__getitem__
m = re.match(r"(?P<k>\w+)", "hello")
print("match_getitem:", hasattr(re.Match, "__getitem__"), m.__getitem__(0), m.__getitem__("k"))

# 2. memoryview.__delitem__
mv = memoryview(bytearray(b"abc"))
print("mv_has_delitem:", hasattr(memoryview, "__delitem__"), hasattr(mv, "__delitem__"))
try:
    mv.__delitem__(0)
except TypeError:
    print("mv_delitem: TypeError")
mv.release()

# 3. mmap.__release_buffer__
with tempfile.TemporaryFile() as f:
    f.write(b"abcd")
    f.flush()
    mm = mmap.mmap(f.fileno(), 4)
    buf = memoryview(mm)
    print("mmap_has_rb:", hasattr(mmap.mmap, "__release_buffer__"))
    mm.__release_buffer__(buf)
    try:
        _ = buf[0]
    except ValueError:
        print("mmap_rb_released: ValueError")
    mm.close()

# 4. Class-level methods/descriptors
def f():
    return 1

print("CodeType.replace:", hasattr(types.CodeType, "replace"),
      types.CodeType.replace(f.__code__, co_name="g").co_name)
print("CodeType.co_lnotab:", hasattr(types.CodeType, "co_lnotab"))

async def ag():
    yield 1

print("AsyncGen_attrs:", [hasattr(types.AsyncGeneratorType, k) for k in ("aclose", "asend", "athrow")])
print("Exc_attrs:", hasattr(BaseException, "__dict__"),
      hasattr(SyntaxError, "print_file_and_line"),
      hasattr(BaseExceptionGroup, "exceptions"),
      hasattr(BaseExceptionGroup, "message"))
print("Pattern.scanner:", hasattr(re.Pattern, "scanner"))
print("GA.unpacked_args:", hasattr(types.GenericAlias, "__typing_unpacked_tuple_args__"))

# 5. Clean module namespaces (no leaked helpers/imports)
print("socket_no_leaks:", [hasattr(socket, k) for k in ("EPOLLIN", "POLLIN", "EAGAIN")])
print("_socket_no_leaks:", [hasattr(_socket, k) for k in ("EPOLLIN", "POLLIN", "EAGAIN")])
print("sqlite3_no_leaks:", [hasattr(sqlite3, k) for k in ("functools", "os", "sys", "warnings", "weakref")])
print("fcntl_no_leaks:", [hasattr(fcntl, k) for k in ("posix", "struct")])
print("termios_no_leaks:", hasattr(termios, "posix"))
print("resource_no_leaks:", hasattr(resource, "posix"))
