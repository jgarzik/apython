import gzip
import io
import os
import reprlib
import tempfile

# 1. FileIO repr: name, del name -> fd, closefd=False, recursive repr, closed
with tempfile.TemporaryDirectory() as td:
    p = os.path.join(td, "f.bin")
    with io.FileIO(p, "wb") as f:
        print("fileio repr normal:", "name=" in repr(f), "mode='wb'" in repr(f), "closefd=True>" in repr(f))
        orig_name = f.name
        f.name = f
        try:
            repr(f)
            print("fileio recursive repr: NO ERROR")
        except RuntimeError:
            print("fileio recursive repr: RuntimeError")
        f.name = orig_name
        del f.name
        print("fileio repr del name:", f"fd={f.fileno()}" in repr(f), "name=" not in repr(f))
    print("fileio repr closed:", repr(f))

    fd = os.open(p, os.O_RDONLY)
    try:
        with io.FileIO(fd, "r", closefd=False) as f2:
            print("fileio repr closefd=False:", "closefd=False>" in repr(f2))
    finally:
        os.close(fd)

    # 2. FileIO bad mode message includes full bad_mode
    try:
        io.FileIO(p, "qwerty")
    except ValueError as e:
        print("fileio bad mode has qwerty:", "qwerty" in str(e))

    # 3. FileIO(dir_fd) raises EISDIR without closing caller's fd
    dfd = os.open(td, os.O_RDONLY)
    try:
        try:
            io.FileIO(dfd, "r")
            print("fileio dir fd: NO ERROR")
        except IsADirectoryError:
            print("fileio dir fd: IsADirectoryError")
        os.close(dfd)
        print("fileio dir fd still open: True")
    except OSError as e:
        print("fileio dir fd close err:", e.errno)

    # 4. FileIO subclass __setattr__ raising on 'name' leaves caller's fd open
    class MyExc(Exception):
        pass
    class MyFileIO(io.FileIO):
        def __setattr__(self, name, value):
            if name == "name":
                raise MyExc("blocked")
            return super().__setattr__(name, value)
    fd2 = os.open(p, os.O_RDONLY)
    try:
        try:
            MyFileIO(fd2)
            print("fileio setattr exc: NO ERROR")
        except MyExc:
            print("fileio setattr exc: MyExc")
        os.close(fd2)
        print("fileio setattr fd still open: True")
    except OSError as e:
        print("fileio setattr fd close err:", e.errno)

# 5. IncrementalNewlineDecoder CRLF-only newlines
dec = io.IncrementalNewlineDecoder(None, translate=True)
out = dec.decode("a\r\nb\r\nc\r\n", final=True)
print("crlf newlines:", repr(out), repr(dec.newlines))

# 6. TextIOWrapper.readline(size) across chunks (ftplib test_line_too_long)
raw = io.BytesIO(b"x" * 20000 + b"\r\n")
tw = io.TextIOWrapper(raw, encoding="latin-1")
part1 = tw.readline(8193)
part2 = tw.readline(8193)
part3 = tw.readline(8193)
print("readline chunks:", len(part1), len(part2), len(part3), part3.endswith("\n"))

# 7. BufferedWriter / GzipFile.write rejects incompatible types (incl. empty list [])
buf = io.BytesIO()
with gzip.GzipFile(fileobj=buf, mode="wb") as gf:
    for bad in ("", []):
        try:
            gf.write(bad)
            print("gzip bad write: NO ERROR", type(bad).__name__)
        except TypeError:
            print("gzip bad write: TypeError", type(bad).__name__)
    gf.write(b"hello")
buf.seek(0)
with gzip.GzipFile(fileobj=buf, mode="rb") as gf:
    print("gzip readback:", gf.read())

# 8. cell repr and long class/function names (no 80-char truncation)
def _make_cell(v):
    x = v
    return (lambda: x).__closure__[0]

c = _make_cell(42)
rc = repr(c)
print("cell repr format:", rc.startswith("<cell at 0x"), ": int object at 0x" in rc, rc.endswith(">"))
c_empty = (lambda: y if False else None).__closure__
def _make_empty_cell():
    if False:
        y = 1
    return (lambda: y).__closure__[0]
rce = repr(_make_empty_cell())
print("empty cell repr:", rce.startswith("<cell at 0x"), rce.endswith(": empty>"))

long_name = "a" * 200
LongCls = type(long_name, (), {})
inst = LongCls()
print("long instance repr:", long_name in repr(inst))
def _f(): pass
_f.__qualname__ = long_name + ".amethod"
print("long func repr:", (long_name + ".amethod") in repr(_f))
