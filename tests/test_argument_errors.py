# What functions and classes that are C in CPython say of arguments they do
# not take.

import io
for f in lambda **k: open('/dev/null',**k), lambda **k: io.TextIOWrapper(io.BytesIO(),**k), lambda **k: io.TextIOWrapper(io.BytesIO()).reconfigure(**k), lambda **k: io.StringIO(**k):
  for n in 'newline','encoding','errors','mode','buffering','line_buffering','write_through','initial_value','zz':
    for v in 3,b'x',None,'q',2.5:
      try: f(**{n:v}); print(n,v,'ok')
      except Exception as e: print(n,v,type(e).__name__,ascii(str(e)))
class I:
    def __init__(s,n): s.n=n
    def __index__(s): print('idx'); return s.n
for k in (dict(mode=3),dict(mode=None,buffering='x'),dict(buffering='x',encoding=3),dict(encoding=3,errors=3),dict(buffering=I(2**40)),dict(buffering=2**40),dict(buffering=I(4096)),dict(newline=3,closefd='',mode='zz'),dict(encoding='a\0b'),dict(mode='r\0'),dict(newline='\0'),dict(errors='a\0'),dict(encoding='\ud800'),dict(mode='\ud800'),dict(mode='rb',newline=''),dict(mode='rr'),dict(file=1),dict(closefd='',opener=3)):
    try: print(open('/dev/null',**k).name)
    except Exception as e: print(type(e).__name__,ascii(e))
try: open(3.5,mode=3)
except Exception as e: print(e)
for f in lambda n: io.StringIO('',n), lambda n: io.TextIOWrapper(io.BytesIO(),newline=n), lambda n: open('/dev/null',newline=n), lambda n: io.TextIOWrapper(io.BytesIO()).reconfigure(newline=n):
  for n in 'q','a\nb','é',3,b'x':
    try: f(n)
    except Exception as e: print(type(e).__name__,ascii(str(e)))


# TextIOWrapper asks its buffer these, in this order.
class Buffer:
    def __init__(self, **kw):
        self.__dict__["kw"] = kw

    def __getattr__(self, name):
        print("get", name)
        if name in self.kw:
            return self.kw[name]
        raise AttributeError(name)


def yes():
    return True


for kw in ({}, {"readable": yes}, {"readable": yes, "writable": yes},
           {"readable": yes, "writable": yes, "seekable": yes},
           {"readable": yes, "writable": yes, "seekable": yes, "tell": lambda: 0},
           {"readable": lambda: False, "writable": yes, "seekable": yes,
            "tell": lambda: 5, "closed": False},
           {"readable": yes, "writable": yes, "seekable": lambda: 1 / 0}):
    for encoding in "utf-8", None, "utf-16":
        try:
            keep = io.TextIOWrapper(Buffer(**kw), encoding=encoding)
            print("made")
        except Exception as e:
            print(type(e).__name__, e)

# Keywords, where the function is Python here.
import atexit
import codecs
import faulthandler
import zlib

for f in (codecs.encode, codecs.decode, zlib.compress, zlib.decompressobj, open,
          faulthandler.enable, io.open_code):
    for args in (), (b"a",), (b"a", b"b"):
        for names in ("zz",), ("zz", "yy"), ("file", "zz"), ("data", "obj"):
            try:
                f(*args, **dict.fromkeys(names, b"v"))
            except Exception as e:
                print(f.__name__, len(args), names, type(e).__name__, e)

try:
    atexit.register()
except TypeError as e:
    print(e)
atexit.register(lambda *a, **k: print("exit", a, k), 1, func=2, zz=3)

# The hooks of asyncio's tasks.
import asyncio
import _asyncio


async def main():
    loop = asyncio.get_running_loop()
    task = asyncio.current_task()
    hooks = (_asyncio._leave_task, _asyncio._enter_task, _asyncio._swap_current_task)
    for f in hooks:
        for args, kw in (((), {}), ((loop,), {}), ((loop, task, 1), {}),
                         ((), {"loop": loop, "task": task}), ((loop,), {"task": task}),
                         ((), {"task": task}), ((loop,), {"zz": task}),
                         ((loop, task), {"task": task})):
            try:
                print(f.__name__, len(args), list(kw), type(f(*args, **kw)).__name__)
            except Exception as e:
                print(f.__name__, len(args), list(kw), type(e).__name__,
                      str(e).partition("<Task")[0], str(e).rpartition(">")[2])
    for f in (_asyncio._register_task, _asyncio._unregister_task,
              _asyncio._register_eager_task, _asyncio._unregister_eager_task):
        for args, kw in ((), {}), ((task, 1), {}), ((), {"task": task}), ((), {"zz": task}):
            try:
                print(f.__name__, len(args), list(kw), f(*args, **kw))
            except Exception as e:
                print(f.__name__, len(args), list(kw), type(e).__name__, e)
    _asyncio._register_task(task)
    for args, kw in ((1, 2), {}), ((), {"zz": 1}), ((None,), {"loop": None}), ((), {"loop": None}):
        try:
            print(_asyncio.current_task(*args, **kw) is task)
        except Exception as e:
            print(type(e).__name__, e)


asyncio.run(main())
