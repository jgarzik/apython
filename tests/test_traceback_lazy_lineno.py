# tb_lineno is decoded from tb_lasti on first read; every reader must see the
# same line CPython reports: the attribute, extract_tb, print_exception, the
# native excepthook, a materialised tb_frame, and a long recursive chain.
import io, os, sys, traceback


def show(text):
    # File names differ by how the test was started; the lines must not.
    for line in text.splitlines():
        if line.lstrip().startswith('File "'):
            pre, _, rest = line.partition('File "')
            path, _, tail = rest.partition('"')
            line = pre + 'File "' + os.path.basename(path) + '"' + tail
        print(line)
def a():
    x = 1
    b()
def b():
    y = 2
    raise KeyError("k")
def c():
    try:
        a()
    except KeyError as e:
        return e
e = c()
tb = e.__traceback__
while tb:
    print(tb.tb_lineno, tb.tb_lasti >= 0, tb.tb_frame.f_code.co_name, tb.tb_lineno)
    tb = tb.tb_next
print([f.lineno for f in traceback.extract_tb(e.__traceback__)])
show("".join(traceback.format_exception(e)))
err, sys.stderr = sys.stderr, io.StringIO()
sys.excepthook(type(e), e, e.__traceback__)
err, sys.stderr = sys.stderr, err
show(err.getvalue())
for i in range(3):
    try:
        {}[i]
    except KeyError as k:
        last = k
print(last.__traceback__.tb_lineno)
def rec(n):
    return rec(n + 1)
try:
    rec(0)
except RecursionError as r:
    print(len(traceback.extract_tb(r.__traceback__)) > 10, r.__traceback__.tb_next.tb_lineno)
