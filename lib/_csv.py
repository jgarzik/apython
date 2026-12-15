"""_csv - the CSV reader and writer, in Python.

CPython's is C, and csv.py is written against it: Dialect does the
validation, reader is a state machine over the characters of each line,
and writer joins the fields back with the quoting the dialect asks for.
Nothing here needs to be assembly -- the work is entirely string
handling, which is why this is a lib/ module rather than a src/ one.

The state machine mirrors CPython 3.12's Modules/_csv.c verbatim.
"""

__version__ = "1.0"

QUOTE_MINIMAL = 0
QUOTE_ALL = 1
QUOTE_NONNUMERIC = 2
QUOTE_NONE = 3
QUOTE_STRINGS = 4
QUOTE_NOTNULL = 5

_QUOTE_STYLES = (QUOTE_MINIMAL, QUOTE_ALL, QUOTE_NONNUMERIC, QUOTE_NONE,
                 QUOTE_STRINGS, QUOTE_NOTNULL)

_UNSET = object()
_EOL = object()

_field_limit = 131072


class Error(Exception):
    pass


def field_size_limit(new_limit=_UNSET):
    """The longest field a reader will accept, and the previous value."""
    global _field_limit
    old = _field_limit
    if new_limit is not _UNSET:
        if not isinstance(new_limit, int):
            raise TypeError("limit must be an integer")
        _field_limit = new_limit
    return old


def _set_char(name, value, default):
    if value is _UNSET:
        return default
    if not isinstance(value, str):
        raise TypeError('"%s" must be string, not %s'
                        % (name, type(value).__name__))
    if len(value) != 1:
        raise TypeError('"%s" must be a 1-character string' % name)
    return value


def _set_char_or_none(name, value, default):
    if value is _UNSET:
        return default
    if value is None:
        return None
    if not isinstance(value, str):
        raise TypeError('"%s" must be string or None, not %s'
                        % (name, type(value).__name__))
    if len(value) != 1:
        raise TypeError('"%s" must be a 1-character string' % name)
    return value


def _set_str(name, value, default):
    if value is _UNSET:
        return default
    if not isinstance(value, str):
        raise TypeError('"%s" must be a string' % name)
    return value


def _set_int(name, value, default):
    if value is _UNSET:
        return default
    if not isinstance(value, int):
        raise TypeError('"%s" must be an integer' % name)
    return value


def _set_bool(value, default):
    if value is _UNSET:
        return default
    return bool(value)


class Dialect:
    """Validated, immutable CSV dialect matching CPython's _csv.Dialect."""

    def __new__(cls, dialect=_UNSET, delimiter=_UNSET, doublequote=_UNSET,
                escapechar=_UNSET, lineterminator=_UNSET, quotechar=_UNSET,
                quoting=_UNSET, skipinitialspace=_UNSET, strict=_UNSET):
        if dialect is not _UNSET:
            if isinstance(dialect, str):
                dialect = get_dialect(dialect)
            if (isinstance(dialect, Dialect)
                    and delimiter is _UNSET
                    and doublequote is _UNSET
                    and escapechar is _UNSET
                    and lineterminator is _UNSET
                    and quotechar is _UNSET
                    and quoting is _UNSET
                    and skipinitialspace is _UNSET
                    and strict is _UNSET):
                return dialect

        if dialect is not _UNSET:
            if delimiter is _UNSET:
                delimiter = getattr(dialect, "delimiter", _UNSET)
            if doublequote is _UNSET:
                doublequote = getattr(dialect, "doublequote", _UNSET)
            if escapechar is _UNSET:
                escapechar = getattr(dialect, "escapechar", _UNSET)
            if lineterminator is _UNSET:
                lineterminator = getattr(dialect, "lineterminator", _UNSET)
            if quotechar is _UNSET:
                quotechar = getattr(dialect, "quotechar", _UNSET)
            if quoting is _UNSET:
                quoting = getattr(dialect, "quoting", _UNSET)
            if skipinitialspace is _UNSET:
                skipinitialspace = getattr(dialect, "skipinitialspace", _UNSET)
            if strict is _UNSET:
                strict = getattr(dialect, "strict", _UNSET)

        d_delimiter = _set_char("delimiter", delimiter, ",")
        d_doublequote = _set_bool(doublequote, True)
        d_escapechar = _set_char_or_none("escapechar", escapechar, None)
        d_lineterminator = _set_str("lineterminator", lineterminator, "\r\n")
        d_quotechar = _set_char_or_none("quotechar", quotechar, '"')
        d_quoting = _set_int("quoting", quoting, QUOTE_MINIMAL)
        d_skipinitialspace = _set_bool(skipinitialspace, False)
        d_strict = _set_bool(strict, False)

        if d_quoting not in _QUOTE_STYLES:
            raise TypeError('bad "quoting" value')
        if quotechar is None and quoting is _UNSET:
            d_quoting = QUOTE_NONE
        if d_quoting != QUOTE_NONE and d_quotechar is None:
            raise TypeError("quotechar must be set if quoting enabled")

        self = object.__new__(cls)
        _oset = object.__setattr__
        _oset(self, "delimiter", d_delimiter)
        _oset(self, "doublequote", d_doublequote)
        _oset(self, "escapechar", d_escapechar)
        _oset(self, "lineterminator", d_lineterminator)
        _oset(self, "quotechar", d_quotechar)
        _oset(self, "quoting", d_quoting)
        _oset(self, "skipinitialspace", d_skipinitialspace)
        _oset(self, "strict", d_strict)
        return self

    def __setattr__(self, name, value):
        raise AttributeError(
            "attribute '%s' of '_csv.Dialect' objects is not writable" % name
        )

    def __delattr__(self, name):
        raise AttributeError(
            "attribute '%s' of '_csv.Dialect' objects is not writable" % name
        )

    def __copy__(self):
        raise TypeError("cannot copy '_csv.Dialect' object")

    def __deepcopy__(self, memo):
        raise TypeError("cannot copy '_csv.Dialect' object")

    def __reduce_ex__(self, protocol):
        raise TypeError("cannot pickle '_csv.Dialect' object")

    def __reduce__(self):
        raise TypeError("cannot pickle '_csv.Dialect' object")


_dialects = {}


def register_dialect(name, dialect=_UNSET, **kwargs):
    if not isinstance(name, str):
        raise TypeError("dialect name must be a string")
    if dialect is _UNSET:
        _dialects[name] = Dialect(**kwargs)
    else:
        _dialects[name] = Dialect(dialect, **kwargs)


def unregister_dialect(name):
    if name not in _dialects:
        raise Error("unknown dialect")
    del _dialects[name]


def get_dialect(name):
    try:
        return _dialects[name]
    except KeyError:
        raise Error("unknown dialect") from None


def list_dialects():
    return list(_dialects)


# Reader state machine constants (Modules/_csv.c)
_START_RECORD = 0
_START_FIELD = 1
_ESCAPED_CHAR = 2
_IN_FIELD = 3
_IN_QUOTED_FIELD = 4
_ESCAPE_IN_QUOTED_FIELD = 5
_QUOTE_IN_QUOTED_FIELD = 6
_EAT_CRNL = 7
_AFTER_ESCAPED_CRNL = 8


class Reader:
    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_csv.reader' instances")

    @classmethod
    def _create(cls, source, dialect):
        self = object.__new__(cls)
        self._source = iter(source)
        self._dialect = dialect
        self._line_num = 0
        return self

    @property
    def dialect(self):
        return self._dialect

    @property
    def line_num(self):
        return self._line_num

    def __iter__(self):
        return self

    def __next__(self):
        d = self._dialect
        delimiter = d.delimiter
        quotechar = d.quotechar
        escapechar = d.escapechar
        quoting = d.quoting
        doublequote = d.doublequote
        skipinitialspace = d.skipinitialspace
        strict = d.strict
        limit = _field_limit

        fields = []
        field = []
        state = _START_RECORD
        numeric_field = False

        def save_field():
            nonlocal field, numeric_field
            s = "".join(field)
            field = []
            if numeric_field:
                numeric_field = False
                s = float(s)
            fields.append(s)

        def add_char(ch):
            if len(field) >= limit:
                raise Error("field larger than field limit (%d)" % limit)
            field.append(ch)

        def process(c):
            nonlocal state, numeric_field
            if state == _START_RECORD:
                if c is _EOL:
                    return
                if c == "\n" or c == "\r":
                    state = _EAT_CRNL
                    return
                state = _START_FIELD
                # fallthrough into _START_FIELD

            if state == _START_FIELD:
                if c is _EOL or c == "\n" or c == "\r":
                    save_field()
                    state = _START_RECORD if c is _EOL else _EAT_CRNL
                elif c == quotechar and quoting != QUOTE_NONE:
                    state = _IN_QUOTED_FIELD
                elif c == escapechar:
                    if quoting == QUOTE_NONNUMERIC:
                        numeric_field = True
                    state = _ESCAPED_CHAR
                elif c == " " and skipinitialspace:
                    pass
                elif c == delimiter:
                    save_field()
                else:
                    if quoting == QUOTE_NONNUMERIC:
                        numeric_field = True
                    add_char(c)
                    state = _IN_FIELD
                return

            if state == _ESCAPED_CHAR:
                if c == "\n" or c == "\r":
                    add_char(c)
                    state = _AFTER_ESCAPED_CRNL
                    return
                if c is _EOL:
                    c = "\n"
                add_char(c)
                state = _IN_FIELD
                return

            if state == _AFTER_ESCAPED_CRNL:
                if c is _EOL:
                    return
                state = _IN_FIELD
                # fallthrough into _IN_FIELD

            if state == _IN_FIELD:
                if c is _EOL or c == "\n" or c == "\r":
                    save_field()
                    state = _START_RECORD if c is _EOL else _EAT_CRNL
                elif c == escapechar:
                    state = _ESCAPED_CHAR
                elif c == delimiter:
                    save_field()
                    state = _START_FIELD
                else:
                    add_char(c)
                return

            if state == _IN_QUOTED_FIELD:
                if c is _EOL:
                    pass
                elif c == escapechar:
                    state = _ESCAPE_IN_QUOTED_FIELD
                elif c == quotechar and quoting != QUOTE_NONE:
                    if doublequote:
                        state = _QUOTE_IN_QUOTED_FIELD
                    else:
                        state = _IN_FIELD
                else:
                    add_char(c)
                return

            if state == _ESCAPE_IN_QUOTED_FIELD:
                if c is _EOL:
                    c = "\n"
                add_char(c)
                state = _IN_QUOTED_FIELD
                return

            if state == _QUOTE_IN_QUOTED_FIELD:
                if quoting != QUOTE_NONE and c == quotechar:
                    add_char(c)
                    state = _IN_QUOTED_FIELD
                elif c == delimiter:
                    save_field()
                    state = _START_FIELD
                elif c is _EOL or c == "\n" or c == "\r":
                    save_field()
                    state = _START_RECORD if c is _EOL else _EAT_CRNL
                elif not strict:
                    add_char(c)
                    state = _IN_FIELD
                else:
                    raise Error("'%s' expected after '%s'"
                                % (delimiter, quotechar))
                return

            if state == _EAT_CRNL:
                if c == "\n" or c == "\r":
                    pass
                elif c is _EOL:
                    state = _START_RECORD
                else:
                    raise Error(
                        "new-line character seen in unquoted field - "
                        "do you need to open the file with newline=''?"
                    )
                return

        while True:
            try:
                line = next(self._source)
            except StopIteration:
                if field or state == _IN_QUOTED_FIELD:
                    if strict:
                        raise Error("unexpected end of data") from None
                    save_field()
                    return fields
                raise
            if not isinstance(line, str):
                raise Error("iterator should return strings, not %s "
                            "(the file should be opened in text mode)"
                            % type(line).__name__)
            self._line_num += 1
            for ch in line:
                process(ch)
            process(_EOL)
            if state == _START_RECORD:
                return fields


def reader(csvfile, dialect=_UNSET, **kwargs):
    if dialect is _UNSET:
        d = Dialect(**kwargs)
    else:
        d = Dialect(dialect, **kwargs)
    return Reader._create(csvfile, d)


def _is_number(x):
    if isinstance(x, (int, float, complex)):
        return True
    tp = type(x)
    return (hasattr(tp, "__index__") or hasattr(tp, "__int__")
            or hasattr(tp, "__float__"))


class Writer:
    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_csv.writer' instances")

    @classmethod
    def _create(cls, target, dialect):
        self = object.__new__(cls)
        self._write = target.write
        self._dialect = dialect
        return self

    @property
    def dialect(self):
        return self._dialect

    def writerow(self, row):
        d = self._dialect
        try:
            it = iter(row)
        except TypeError:
            raise Error("iterable expected, not %s"
                        % type(row).__name__) from None

        parts = []
        num_fields = 0
        rec_len = 0
        null_field = False
        quoting = d.quoting
        delimiter = d.delimiter
        quotechar = d.quotechar
        escapechar = d.escapechar
        doublequote = d.doublequote
        lineterminator = d.lineterminator
        skipinitialspace = d.skipinitialspace

        for field in it:
            if quoting == QUOTE_NONNUMERIC:
                quoted = not _is_number(field)
            elif quoting == QUOTE_ALL:
                quoted = True
            elif quoting == QUOTE_STRINGS:
                quoted = isinstance(field, str)
            elif quoting == QUOTE_NOTNULL:
                quoted = field is not None
            else:
                quoted = False

            null_field = field is None
            if null_field:
                text = ""
            elif isinstance(field, str):
                text = field
            else:
                text = str(field)

            if not text and delimiter == " " and skipinitialspace:
                if quoting == QUOTE_NONE or (
                        null_field and quoting in (QUOTE_STRINGS,
                                                   QUOTE_NOTNULL)):
                    raise Error(
                        "empty field must be quoted if delimiter is a space "
                        "and skipinitialspace is true"
                    )
                quoted = True

            out = []
            for ch in text:
                want_escape = False
                if (ch == delimiter or ch == escapechar
                        or (quotechar is not None and ch == quotechar)
                        or ch == "\n" or ch == "\r"
                        or ch in lineterminator):
                    if quoting == QUOTE_NONE:
                        want_escape = True
                    else:
                        if quotechar is not None and ch == quotechar:
                            if doublequote:
                                out.append(quotechar)
                            else:
                                want_escape = True
                        elif ch == escapechar:
                            want_escape = True
                        if not want_escape:
                            quoted = True
                    if want_escape:
                        if escapechar is None:
                            raise Error("need to escape, but no escapechar set")
                        out.append(escapechar)
                out.append(ch)

            body = "".join(out)
            if quoted:
                body = quotechar + body + quotechar
            if num_fields > 0:
                parts.append(delimiter)
                rec_len += 1
            parts.append(body)
            rec_len += len(body)
            num_fields += 1

        if num_fields > 0 and rec_len == 0:
            if quoting == QUOTE_NONE or (
                    null_field and quoting in (QUOTE_STRINGS, QUOTE_NOTNULL)):
                raise Error("single empty field record must be quoted")
            parts = [quotechar + quotechar]

        parts.append(lineterminator)
        return self._write("".join(parts))

    def writerows(self, rows):
        for row in rows:
            self.writerow(row)


def writer(csvfile, dialect=_UNSET, **kwargs):
    if not hasattr(csvfile, "write"):
        raise TypeError('argument 1 must have a "write" method')
    if dialect is _UNSET:
        d = Dialect(**kwargs)
    else:
        d = Dialect(dialect, **kwargs)
    return Writer._create(csvfile, d)


Reader.__name__ = Reader.__qualname__ = "reader"
Writer.__name__ = Writer.__qualname__ = "writer"
