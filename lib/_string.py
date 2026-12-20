"""_string - the two parsers behind str.format and string.Formatter.

CPython puts them in C because str.format uses them on every call; here
str.format is assembly and does not, so these exist for `string`, which
imports them at module level and is what four stdlib modules come in behind.

Both are pure parsers over the format-spec mini-language: no evaluation, no
lookups, just the split.
"""


def formatter_parser(format_string):
    """Split a format string into (literal, field_name, format_spec, conversion).

    One tuple per replacement field or doubled brace, and one for the text
    after the last.  Where there is no field the other three are None.  It is
    an iterator, so what comes before a mistake is seen before the mistake is.
    """
    if not isinstance(format_string, str):
        raise TypeError("expected str, got %s" % (type(format_string).__name__,))
    return _pieces(format_string)


def _pieces(s):
    i = 0
    n = len(s)
    while i < n:
        start = i
        while i < n and s[i] not in '{}':
            i += 1
        if i == n:
            yield s[start:], None, None, None
            return
        c = s[i]
        i += 1
        if i < n and s[i] == c:         # a doubled brace ends the literal
            yield s[start:i], None, None, None
            i += 1
            continue
        if c == '}' or i == n:
            raise ValueError("Single '%s' encountered in format string" % c)
        literal = s[start:i - 1]
        name, spec, conversion, i = _field(s, i)
        yield literal, name, spec, conversion


def _field(s, i):
    """The field that starts at s[i]: name, spec, conversion, where it ends."""
    start = i
    n = len(s)
    while i < n and s[i] not in '}:!':
        if s[i] == '{':
            raise ValueError("unexpected '{' in field name")
        if s[i] == '[':                 # anything goes up to the first ']'
            i = s.find(']', i)
            if i < 0:
                break
        i += 1
    if not 0 <= i < n:
        raise ValueError("expected '}' before end of string")
    name = s[start:i]
    c = s[i]
    i += 1
    conversion = None
    if c == '!':
        if i == n:
            raise ValueError("end of string while looking for conversion specifier")
        conversion = s[i]
        c = s[i + 1:i + 2]
        i += 2
        if c not in '}:':               # '' is the end, which is told below
            raise ValueError("expected ':' after conversion specifier")
    if c == '}':
        return name, '', conversion, i
    start = i
    depth = 1
    while i < n:
        if s[i] == '{':
            depth += 1
        elif s[i] == '}':
            depth -= 1
            if not depth:
                return name, s[start:i], conversion, i + 1
        i += 1
    raise ValueError("unmatched '{' in format spec")


def formatter_field_name_split(field_name):
    """Split "a.b[0].c" into its first part and an iterator over the rest.

    The first part is the name or the argument index; each element after it is
    (is_attribute, value), with an index left as an int when it is all digits.
    """
    if not isinstance(field_name, str):
        raise TypeError("expected str, got %s" % (type(field_name).__name__,))
    i = 0
    n = len(field_name)
    while i < n and field_name[i] not in '.[':
        i += 1
    first = field_name[:i]
    if first.isdigit():
        first = int(first)

    rest = []
    while i < n:
        c = field_name[i]
        if c == '.':
            i += 1
            start = i
            while i < n and field_name[i] not in '.[':
                i += 1
            name = field_name[start:i]
            if not name:
                raise ValueError("Empty attribute in format string")
            rest.append((True, name))
        elif c == '[':
            i += 1
            start = i
            while i < n and field_name[i] != ']':
                i += 1
            if i == n:
                raise ValueError("Missing ']' in format string")
            key = field_name[start:i]
            i += 1
            if key.isdigit():
                key = int(key)
            rest.append((False, key))
        else:
            raise ValueError("Only '.' or '[' may follow ']' in format string")
    return first, iter(rest)

import _impcore
_impcore._as_builtins(globals())
del _impcore
