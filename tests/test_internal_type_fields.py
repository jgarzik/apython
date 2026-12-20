# The fields and methods of types a module makes and a program only meets as
# the type of something.
import _thread
import collections
import contextvars
import os
import pickle
import pyexpat
import sys
import threading
import unicodedata
import zlib


def show(*exprs):
    for expr in exprs:
        try:
            print(expr, "->", ascii(eval(expr)).split(" at 0x")[0])
        except Exception as e:
            print(expr, "!!", type(e).__name__, ascii(str(e)))


print("-- ExceptHookArgs")
T = threading.ExceptHookArgs
show("T", "T.n_fields, T.n_sequence_fields, T.n_unnamed_fields", "T.__doc__",
     "T.__match_args__", "T((1, 2, 3, 4))", "T(iter('abcd')).thread", "T(1)",
     "T([1, 2])", "pickle.loads(pickle.dumps(T((1, 2, 3, 4)))).exc_value",
     "T((1, 2, 3, 4)).__reduce__()")

print("-- the 3.2 database")
old = unicodedata.ucd_3_2_0
show("unicodedata.UCD", "type(old) is unicodedata.UCD", "old",
     "isinstance(old, type(sys))", "old.unidata_version", "old.name",
     "unicodedata.UCD.lookup(old, 'SPACE')", "unicodedata.UCD.name(3, 'a')",
     "old.x", "unicodedata.UCD()", "unicodedata.UCD.name.__doc__",
     "old.decimal('\xb2')", "old.digit('\xb2')", "old.numeric('\xbd')",
     "old.numeric('\u0bf3', None)", "old.lookup('LF')", "old.lookup(b'SPACE')")
for module in (unicodedata, old):
    for name in ("bidirectional category combining decimal decomposition digit "
                 "east_asian_width is_normalized lookup mirrored name normalize "
                 "numeric").split():
        f = getattr(module, name)
        for args in ((1,), ("ab",), ("a", 1, 2, 3), ("\u0378",), ("\xb2",),
                     ("\u0378", None), ("NFC", 3), ("NFX", "a"), (3, "a")):
            try:
                print(name, ascii(args), ascii(f(*args)))
            except Exception as e:
                print(name, ascii(args), type(e).__name__, ascii(str(e)))
for name in ("\udc80", "x" * 300, bytearray(b"SPACE"), memoryview(b"SPACE")):
    show("old.lookup(name)", "unicodedata.lookup(name)")

print("-- DirEntry")
entry = next(os.scandir("/"))
show("os.DirEntry.name", "os.DirEntry.path", "entry.path == '/' + entry.name",
     "pickle.dumps(entry)", "os.DirEntry.name.__doc__", "setattr(entry, 'path', 1)",
     "os.DirEntry.is_dir.__doc__")

print("-- zlib")
packed = zlib.compress(b"abc" * 99)
for t in (type(zlib.compressobj()), type(zlib.decompressobj()),
          zlib._ZlibDecompressor):
    print(t, [n for n in dir(t) if not n.startswith("_")])
d = zlib._ZlibDecompressor()
show("d.eof, d.needs_input, d.unused_data", "d.decompress(packed, 5)",
     "d.eof, d.needs_input, d.unused_data", "len(d.decompress(b'', -1))",
     "d.eof, d.needs_input, d.unused_data", "d.x", "d | 3",
     "d.decompress(b'', max_length='a')")
for field in ("eof", "needs_input", "unused_data"):
    try:
        setattr(d, field, 1)
    except AttributeError:
        print(field, "is read-only")

print("-- xmlparser")
parser = pyexpat.ParserCreate()
# Later releases of 3.12 have limits for attacks, if their expat has them.
print([n for n in dir(type(parser)) if not n.startswith("_")
       and "Protection" not in n and "AllocTracker" not in n])
parser.buffer_text = True
parser.ordered_attributes = 1
parser.StartElementHandler = print
show("parser.buffer_text, parser.ordered_attributes, parser.buffer_size",
     "parser.StartElementHandler is print", "parser.EndElementHandler",
     "parser.ErrorCode", "parser.nothing")

parser.StartElementHandler = lambda *a: print(a, parser.GetInputContext())
print(parser.GetInputContext())
parser.Parse(b"<r a='1'><b/>text</r>", True)

print("-- locks")
lock = _thread.allocate_lock()
show("type(lock).__repr__(lock)", "type(lock).__doc__ == _thread.LockType.__doc__",
     "_thread.RLock.__repr__(_thread.RLock())", "type(lock).acquire.__doc__")

print("-- iterators")
context = contextvars.Context()
var = contextvars.ContextVar("var")
context.run(var.set, 5)
for it in (reversed({1: 2}), reversed({1: 2}.values()), reversed({1: 2}.items()),
           show.__code__.co_lines(), show.__code__.co_positions(),
           iter(context), context.values(), context.items()):
    print(type(it), iter(it) is it, hasattr(type(it), "__reduce_ex__"))
show("len(context.keys())", "list(context.values())", "type(context.keys())",
     "list(reversed({1: 2, 3: 4}.items()))", "list(reversed({1: 2}.values()))")

print("-- defaultdict")
D = collections.defaultdict
show("D.__doc__", "D.default_factory", "D(int) | 3", "3 | D(int)", "D(int) | {1: 2}",
     "{1: 2} | D(int)", "D.nothing", "D.__name__", "D.__qualname__")
d = D(int)
d |= {1: 2}
print(d, type(d))

print("-- names in messages")
show("sys.stdout.nothing", "type(sys.stdout).__name__", "type(sys.stdout)",
     "sys.stdout | 1", "sys.stdout.buffer[0]", "pickle.dumps(sys.stdout)")
