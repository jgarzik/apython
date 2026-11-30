import copy
import csv
import io
import pickle

# 1. NUL bytes are allowed in Python 3.12 CSV reading/delimiters/escapes/quotes
assert list(csv.reader(["\0"])) == [["\0"]]
assert list(csv.reader(["a\0b\0c"], delimiter="\0")) == [["a", "b", "c"]]
assert list(csv.reader(["a,\0b,c"], escapechar="\0")) == [["a", "b", "c"]]
assert list(csv.reader(["1,\0,3,\0,5"], quotechar="\0")) == [["1", ",3,", "5"]]

# 2. Dialect validation, immutability, non-copyability, non-picklability
for fn in (lambda: csv.reader([], bad_attr=0),
           lambda: csv.writer(io.StringIO(), bad_attr=0),
           lambda: csv.register_dialect("bad", bad_attr=0),
           lambda: csv.field_size_limit(None),
           lambda: csv.field_size_limit(1, None)):
    try:
        fn()
    except TypeError:
        pass
    else:
        raise AssertionError("expected TypeError")

d = csv.get_dialect("excel")
for op in (lambda: copy.copy(d), lambda: pickle.dumps(d)):
    try:
        op()
    except TypeError:
        pass
    else:
        raise AssertionError("expected TypeError on dialect copy/pickle")

r = csv.reader([])
for op in (lambda: delattr(r.dialect, "delimiter"),
           lambda: setattr(r.dialect, "delimiter", ":")):
    try:
        op()
    except AttributeError:
        pass
    else:
        raise AssertionError("expected AttributeError on readonly dialect")

# 3. Exact dialect error messages
class BadDelim(csv.Dialect):
    delimiter = None
    quotechar = '"'
    doublequote = True
    skipinitialspace = False
    lineterminator = "\r\n"
    quoting = csv.QUOTE_MINIMAL

try:
    BadDelim()
except csv.Error as e:
    assert str(e) == '"delimiter" must be string, not NoneType', str(e)
else:
    raise AssertionError("expected csv.Error")

class BadEsc(csv.Dialect):
    delimiter = ","
    escapechar = b"\\"
    quotechar = '"'
    doublequote = True
    skipinitialspace = False
    lineterminator = "\r\n"
    quoting = csv.QUOTE_MINIMAL

try:
    BadEsc()
except csv.Error as e:
    assert str(e) == '"escapechar" must be string or None, not bytes', str(e)
else:
    raise AssertionError("expected csv.Error")

class BadQuote(csv.Dialect):
    delimiter = ","
    quotechar = '"'
    doublequote = True
    skipinitialspace = False
    lineterminator = "\r\n"
    quoting = 42

try:
    BadQuote()
except csv.Error as e:
    assert str(e) == 'bad "quoting" value', str(e)
else:
    raise AssertionError("expected csv.Error")

# 4. Reader EOL, EOF, QUOTE_NONNUMERIC, space delimiter + skipinitialspace
for bad_line in ("a,b\rc,d", "a,b\nc,d", "a,b\r\nc,d"):
    try:
        next(csv.reader([bad_line]))
    except csv.Error as e:
        assert "with newline=''" in str(e), str(e)
    else:
        raise AssertionError("expected csv.Error for unquoted newline")

assert list(csv.reader(['a,"'])) == [["a", ""]]
assert list(csv.reader(['"a'])) == [["a"]]
assert list(csv.reader(["^"], escapechar="^")) == [["\n"]]
try:
    list(csv.reader(['a,"'], strict=True))
except csv.Error:
    pass
else:
    raise AssertionError("expected csv.Error on strict EOF")

assert list(csv.reader([',3,"5",7.3, 9'], quoting=csv.QUOTE_NONNUMERIC)) == [
    ["", 3.0, "5", 7.3, 9.0]
]
try:
    list(csv.reader(["abc,3"], quoting=csv.QUOTE_NONNUMERIC))
except ValueError:
    pass
else:
    raise AssertionError("expected ValueError for non-numeric field")

assert list(csv.reader(["a   b", "  a  ", "  ", ""],
                       delimiter=" ", skipinitialspace=True)) == [
    ["a", "b"], ["a", ""], [""], []
]

# 5. Writer quoting, lineterminator, empty fields, space delimiter
sio = io.StringIO()
csv.writer(sio, quoting=csv.QUOTE_NOTNULL).writerow(["a", "", None, 1])
assert sio.getvalue() == '"a","",,"1"\r\n', repr(sio.getvalue())

sio = io.StringIO()
csv.writer(sio, lineterminator="\n").writerow(["\r", "\n"])
assert sio.getvalue() == '"\r","\n"\n', repr(sio.getvalue())

for row, kw in (([""], dict(quoting=csv.QUOTE_NONE)),
                ([None], dict(quoting=csv.QUOTE_NONE)),
                ([None], dict(quoting=csv.QUOTE_STRINGS)),
                ([None], dict(quoting=csv.QUOTE_NOTNULL)),
                (["", ""], dict(delimiter=" ", skipinitialspace=True, quoting=csv.QUOTE_NONE)),
                ([None, None], dict(delimiter=" ", skipinitialspace=True, quoting=csv.QUOTE_NOTNULL))):
    try:
        csv.writer(io.StringIO(), **kw).writerow(row)
    except csv.Error:
        pass
    else:
        raise AssertionError(f"expected csv.Error for {row!r} {kw!r}")

sio = io.StringIO()
csv.writer(sio, delimiter=" ", skipinitialspace=True).writerow(["", ""])
assert sio.getvalue() == '"" ""\r\n', repr(sio.getvalue())

# 6. Roundtrip quoted & escaped unquoted newlines
rows = [["\na", "b\nc", "d\n"], ["\re", "f\rg", "h\r"], ["\r\ni", "j\r\nk", "l\r\n"]]
for lt in ("\r\n", "\n", "\r"):
    sio = io.StringIO(newline="")
    csv.writer(sio, lineterminator=lt).writerows(rows)
    sio.seek(0)
    assert list(csv.reader(sio)) == rows, (lt, list(csv.reader(io.StringIO(sio.getvalue(), newline=""))))

    sio = io.StringIO(newline="")
    csv.writer(sio, lineterminator=lt, quoting=csv.QUOTE_NONE, escapechar="\\").writerows(rows)
    sio.seek(0)
    assert list(csv.reader(sio, quoting=csv.QUOTE_NONE, escapechar="\\")) == rows

print("OK")
