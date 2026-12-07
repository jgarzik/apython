"""_tokenize - the tokenizer behind tokenize.py.

CPython 3.12 moved tokenize.py onto the C tokenizer, so tokenize is now a
thin wrapper over `_tokenize.TokenizerIter`.

This is that tokenizer, in Python.  It yields the same 5-tuples the C one
does: (type, string, (srow, scol), (erow, ecol), line), supporting both
`extra_tokens=True` (used by tokenize.generate_tokens / tokenize.tokenize)
and `extra_tokens=False` (used by _generate_tokens_from_c_tokenizer).
"""

ENDMARKER = 0
NAME = 1
NUMBER = 2
STRING = 3
NEWLINE = 4
INDENT = 5
DEDENT = 6
OP = 55
AWAIT = 56
ASYNC = 57
FSTRING_START = 61
FSTRING_MIDDLE = 62
FSTRING_END = 63
COMMENT = 64
NL = 65
ERRORTOKEN = 66

_EXACT_OP = {
    '(': 7, ')': 8, '[': 9, ']': 10, ':': 11, ',': 12, ';': 13,
    '+': 14, '-': 15, '*': 16, '/': 17, '|': 18, '&': 19, '<': 20,
    '>': 21, '=': 22, '.': 23, '%': 24, '{': 25, '}': 26, '==': 27,
    '!=': 28, '<=': 29, '>=': 30, '~': 31, '^': 32, '<<': 33, '>>': 34,
    '**': 35, '+=': 36, '-=': 37, '*=': 38, '/=': 39, '%=': 40, '&=': 41,
    '|=': 42, '^=': 43, '<<=': 44, '>>=': 45, '**=': 46, '//': 47,
    '//=': 48, '@': 49, '@=': 50, '->': 51, '...': 52, ':=': 53, '!': 54,
}

_OPERATORS = (
    # Longest first: the scanner takes the first that matches.
    '**=', '//=', '>>=', '<<=', '...',
    '**', '//', '>>', '<<', '<=', '>=', '==', '!=', '->',
    '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^=', '@=', ':=',
    '+', '-', '*', '/', '%', '&', '|', '^', '~', '<', '>',
    '(', ')', '[', ']', '{', '}', '@', ',', ':', '.', ';', '=', '!',
)

_EXTRA_OPERATORS = ('$', '?', '`')

_OPENERS = '([{'
_CLOSERS = ')]}'
_MATCH_OPEN = {')': '(', ']': '[', '}': '{'}

_MAX_INDENT = 100
_MAX_PARENS = 200
_MAX_FSTRING = 149
_MAX_FSTRING_FIELDS = 3

# Every prefix a 3.12 string literal may carry, in either case.
_STRING_PREFIXES = frozenset((
    '', 'b', 'r', 'u', 'f', 'br', 'rb', 'fr', 'rf',
))


def _is_id_start(c):
    return c == '_' or c.isidentifier()


def _is_id_continue(c):
    return c == '_' or ('a' + c).isidentifier()


class TokenError(Exception):
    pass


class _FString:
    def __init__(self, prefix, quote, start, line):
        self.raw = 'r' in prefix.lower()
        self.quote = quote
        self.start = start
        self.line = line
        # Each field owns the brace at its recorded parenthesis depth.
        self.fields = []
        self.in_format = False
        self.middle_start = None
        self.middle_parts = []
        self.middle_lines = []

    def unterminated(self, lnum):
        kind = 'triple-quoted f-string' if len(self.quote) == 3 else 'f-string'
        row, col = self.start
        return SyntaxError(
            "unterminated %s literal (detected at line %d)" % (kind, lnum),
            ('<string>', row, col + 1, self.line))

    def scan_middle(self, line, pos, lnum):
        """Return the end of a literal chunk and the delimiter that follows."""
        i = pos
        while i < len(line):
            c = line[i]
            if line.startswith(self.quote, i):
                return i, 'quote'
            if c in '{}':
                if not self.fields and line.startswith(c * 2, i):
                    return i + 1, 'escape'
                return i, c
            if c in '\r\n' and len(self.quote) == 1:
                if self.in_format:
                    return i, 'newline'
                raise self.unterminated(lnum)
            if c == '\\' and i + 1 < len(line):
                if not self.raw and line.startswith('\\N{', i):
                    name_end = line.find('}', i + 3)
                    if name_end != -1:
                        i = name_end + 1
                        continue
                if line[i + 1] not in '{}':
                    i += 2
                    if line.startswith('\r\n', i - 1):
                        i += 1
                    continue
            i += 1
        return i, None

    def middle(self, line, pos, end, lnum, delimiter):
        if self.middle_start is None:
            self.middle_start = (lnum, pos)
        self.middle_parts.append(line[pos:end])
        self.middle_lines.append(line)
        if delimiter is None:
            return None
        token = (FSTRING_MIDDLE, ''.join(self.middle_parts),
                 self.middle_start, (lnum, end), ''.join(self.middle_lines))
        self.middle_start = None
        self.middle_parts.clear()
        self.middle_lines.clear()
        return token


class TokenizerIter:
    """The iterator tokenize.py drives."""

    def __init__(self, source, encoding=None, extra_tokens=False):
        self._encoding = encoding
        self._extra = bool(extra_tokens)
        if callable(source):
            self._readline = source
        else:
            raise TypeError("TokenizerIter() argument must be callable")
        self._gen = None

    def __iter__(self):
        return self

    def __next__(self):
        if self._gen is None:
            self._gen = self._run()
        return next(self._gen)

    # -- the scanner -----------------------------------------------------
    def _lines(self):
        while True:
            try:
                line = self._readline()
            except StopIteration:
                return
            if self._encoding is not None:
                if not isinstance(line, bytes):
                    raise TypeError(
                        "readline() returned a non-bytes object")
                if not line:
                    return
                line = line.decode(self._encoding)
            else:
                if not isinstance(line, str):
                    raise TypeError(
                        "readline() returned a non-string object")
                if not line:
                    return
            yield line

    def _run(self):
        indents = [0]
        altindents = [0]
        paren_stack = []
        fstrings = []
        contstr = None          # (text, quote, startpos, startline, is_triple)
        pending_indent = None   # (col, altcol, raw_ws, ws_lnum, ws_len)
        lnum = 0
        line = ''
        at_line_start = True    # no NEWLINE has been seen for this logical line
        blank_logical = True    # nothing but whitespace/comments so far

        for line in self._lines():
            lnum += 1
            pos = 0
            maxpos = len(line)

            if contstr is not None:
                text, quote, start, startline, is_triple = contstr
                end = _scan_string(line, 0, quote)
                if end is None:
                    if is_triple or _ends_with_cont(line):
                        contstr = (text + line, quote, start,
                                   startline + line, is_triple)
                        continue
                    raise SyntaxError(
                        "unterminated string literal (detected at line %d)"
                        % (lnum,), ('<string>', lnum, 1, line))
                text += line[:end]
                yield (STRING, text, start, (lnum, end), startline + line)
                contstr = None
                blank_logical = False
                pos = end
            elif not paren_stack and not fstrings and at_line_start:
                # Indentation, but only for a line that has something on it.
                col = 0
                altcol = 0
                while pos < maxpos:
                    c = line[pos]
                    if c == ' ':
                        col += 1
                        altcol += 1
                    elif c == '\t':
                        col = (col // 8 + 1) * 8
                        altcol += 1
                    elif c == '\f':
                        col = 0
                        altcol = 0
                    else:
                        break
                    pos += 1
                if pos >= maxpos or line[pos] in '#\r\n':
                    # A blank or comment-only line changes no indentation.
                    pending_indent = None
                    if self._extra:
                        if pos < maxpos and line[pos] == '#':
                            comment = line[pos:].rstrip('\r\n')
                            yield (COMMENT, comment, (lnum, pos),
                                   (lnum, pos + len(comment)), line)
                            pos += len(comment)
                        nl = line[pos:]
                        end_col = pos + len(nl) if nl else pos + 1
                        yield (NL, nl, (lnum, pos), (lnum, end_col), line)
                    else:
                        line = ''
                    continue
                if (line[pos] == '\\' and pos + 1 < maxpos
                        and line[pos + 1] in '\r\n'):
                    # Explicit line continuation before any token: remember
                    # the first line's indentation in case tokens follow.
                    if pending_indent is None:
                        pending_indent = (col, altcol, line[:pos], lnum, pos)
                    continue
                if pending_indent is not None:
                    use_col, use_altcol, raw_ws, ws_lnum, ws_len = pending_indent
                    pending_indent = None
                else:
                    use_col, use_altcol, raw_ws, ws_lnum, ws_len = (
                        col, altcol, line[:pos], lnum, pos)
                if use_col == indents[-1]:
                    if use_altcol != altindents[-1]:
                        err_text = line.rstrip('\r\n')
                        raise TabError(
                            "inconsistent use of tabs and spaces in indentation",
                            ('<string>', ws_lnum, ws_len, err_text))
                elif use_col > indents[-1]:
                    if len(indents) >= _MAX_INDENT:
                        raise IndentationError(
                            "too many levels of indentation",
                            ('<string>', lnum, pos, line))
                    if use_altcol <= altindents[-1]:
                        err_text = line.rstrip('\r\n')
                        raise TabError(
                            "inconsistent use of tabs and spaces in indentation",
                            ('<string>', ws_lnum, ws_len, err_text))
                    indents.append(use_col)
                    altindents.append(use_altcol)
                    if self._extra:
                        yield (INDENT, raw_ws, (ws_lnum, 0),
                               (ws_lnum, ws_len), line)
                    else:
                        yield (INDENT, '', (lnum, -1), (lnum, -1), line)
                else:
                    while use_col < indents[-1]:
                        if use_col not in indents:
                            err_text = line.rstrip('\r\n')
                            raise IndentationError(
                                "unindent does not match any outer indentation "
                                "level", ('<string>', lnum, len(err_text) + 1, err_text))
                        indents.pop()
                        altindents.pop()
                        if self._extra:
                            yield (DEDENT, '', (lnum, pos), (lnum, pos), line)
                        else:
                            yield (DEDENT, '', (lnum, -1), (lnum, -1), line)
                    if use_altcol != altindents[-1]:
                        err_text = line.rstrip('\r\n')
                        raise TabError(
                            "inconsistent use of tabs and spaces in indentation",
                            ('<string>', ws_lnum, ws_len, err_text))
                at_line_start = False
                blank_logical = False

            while pos < maxpos:
                fstring = fstrings[-1] if fstrings else None
                if fstring is not None and (not fstring.fields or fstring.in_format):
                    end, delimiter = fstring.scan_middle(line, pos, lnum)
                    if delimiter == '}' and not fstring.fields:
                        raise SyntaxError("f-string: single '}' is not allowed",
                                          ('<string>', lnum, end + 1, line))
                    token = fstring.middle(line, pos, end, lnum, delimiter)
                    if delimiter is None:
                        break
                    if (token[1] or delimiter in ('}', 'newline')
                            or (fstring.in_format and line.startswith('{{', end))):
                        yield token
                    pos = end
                    if delimiter == 'escape':
                        pos += 1
                        continue
                    if delimiter == 'quote':
                        if fstring.fields:
                            raise SyntaxError("unexpected EOF in multi-line statement",
                                              ('<string>', lnum, 0, line))
                        pos += len(fstring.quote)
                        yield (FSTRING_END, fstring.quote, (lnum, end),
                               (lnum, pos), line)
                        fstrings.pop()
                        continue
                    if delimiter == '{':
                        if len(fstring.fields) >= _MAX_FSTRING_FIELDS:
                            raise SyntaxError("f-string: expressions nested too deeply",
                                              ('<string>', lnum, pos + 1, line))
                        fstring.fields.append((len(paren_stack) + 1, fstring.in_format))
                    fstring.in_format = False

                c = line[pos]

                if c in ' \t\f':
                    pos += 1
                    continue

                if c == '#':
                    comment = line[pos:].rstrip('\r\n')
                    if self._extra:
                        yield (COMMENT, comment, (lnum, pos),
                               (lnum, pos + len(comment)), line)
                    pos += len(comment)
                    continue

                if c == '\\' and pos + 1 < maxpos and line[pos + 1] in '\r\n':
                    # An explicit line join: the next line continues this one.
                    pos = maxpos
                    at_line_start = False
                    break

                if c in '\r\n':
                    nl = line[pos:]
                    if paren_stack or blank_logical:
                        if self._extra:
                            yield (NL, nl, (lnum, pos),
                                   (lnum, pos + len(nl)), line)
                    else:
                        if self._extra:
                            yield (NEWLINE, nl, (lnum, pos),
                                   (lnum, pos + len(nl)), line)
                        else:
                            yield (NEWLINE, '', (lnum, pos),
                                   (lnum, pos), line)
                        at_line_start = True
                        blank_logical = True
                    pos = maxpos
                    break

                # A string, possibly with a prefix, possibly triple-quoted.
                quote_start = _string_prefix_end(line, pos)
                if quote_start is not None:
                    quote = _quote_at(line, quote_start)
                    prefix = line[pos:quote_start]
                    if 'f' in prefix.lower():
                        if len(fstrings) >= _MAX_FSTRING:
                            raise SyntaxError("too many nested f-strings",
                                              ('<string>', lnum, pos + 1, line))
                        end = quote_start + len(quote)
                        fstrings.append(_FString(prefix, quote, (lnum, pos), line))
                        yield (FSTRING_START, line[pos:end], (lnum, pos),
                               (lnum, end), line)
                        pos = end
                        blank_logical = False
                        continue
                    end = _scan_string(line, quote_start + len(quote), quote)
                    if end is None:
                        if fstring is not None and quote == fstring.quote and len(quote) == 1:
                            raise SyntaxError("f-string: expecting '}'",
                                              ('<string>', lnum, pos + 1, line))
                        if len(quote) == 3:
                            contstr = (line[pos:], quote, (lnum, pos),
                                       line, True)
                            pos = maxpos
                            blank_logical = False
                            break
                        if _ends_with_cont(line):
                            contstr = (line[pos:], quote, (lnum, pos),
                                       line, False)
                            pos = maxpos
                            blank_logical = False
                            break
                        raise SyntaxError(
                            "unterminated string literal (detected at line %d)"
                            % (lnum,), ('<string>', lnum, pos + 1, line))
                    yield (STRING, line[pos:end], (lnum, pos), (lnum, end),
                           line)
                    pos = end
                    blank_logical = False
                    continue

                if c.isdigit() or (c == '.' and pos + 1 < maxpos
                                   and line[pos + 1].isdigit()):
                    end = _scan_number(line, pos, lnum, self._extra)
                    yield (NUMBER, line[pos:end], (lnum, pos), (lnum, end),
                           line)
                    pos = end
                    blank_logical = False
                    continue

                if _is_id_start(c):
                    end = pos + 1
                    while end < maxpos and _is_id_continue(line[end]):
                        end += 1
                    word = line[pos:end]
                    if not self._extra:
                        if word == 'async':
                            ttype = ASYNC
                        elif word == 'await':
                            ttype = AWAIT
                        else:
                            ttype = NAME
                    else:
                        ttype = NAME
                    yield (ttype, word, (lnum, pos), (lnum, end), line)
                    pos = end
                    blank_logical = False
                    continue

                ops = (_OPERATORS + _EXTRA_OPERATORS
                       if self._extra else _OPERATORS)
                at_field = (fstring is not None and fstring.fields
                            and len(paren_stack) == fstring.fields[-1][0])
                if at_field and c == ':':
                    ttype = OP if self._extra else _EXACT_OP[':']
                    yield (ttype, ':', (lnum, pos), (lnum, pos + 1), line)
                    pos += 1
                    fstring.in_format = True
                    continue
                for op in ops:
                    if line.startswith(op, pos):
                        if op in _OPENERS:
                            if (not self._extra
                                    and len(paren_stack) >= _MAX_PARENS):
                                raise SyntaxError(
                                    "too many nested parentheses",
                                    ('<string>', lnum, pos + 1, line))
                            paren_stack.append((op, lnum, pos))
                        elif op in _CLOSERS:
                            if not self._extra:
                                if not paren_stack:
                                    raise SyntaxError(
                                        "unmatched '%s'" % (op,),
                                        ('<string>', lnum, pos + 1, line))
                                open_ch = paren_stack[-1][0]
                                if _MATCH_OPEN[op] != open_ch:
                                    raise SyntaxError(
                                        "closing parenthesis '%s' does not "
                                        "match opening parenthesis '%s'"
                                        % (op, open_ch),
                                        ('<string>', lnum, pos + 1, line))
                                paren_stack.pop()
                            elif paren_stack:
                                paren_stack.pop()
                            if at_field and op == '}':
                                _, fstring.in_format = fstring.fields.pop()
                        ttype = OP if self._extra else _EXACT_OP.get(op, OP)
                        yield (ttype, op, (lnum, pos), (lnum, pos + len(op)),
                               line)
                        pos += len(op)
                        break
                else:
                    if not self._extra:
                        raise SyntaxError(
                            "invalid character '%s' (U+%04X)"
                            % (c, ord(c)), ('<string>', lnum, pos + 1, line))
                    yield (ERRORTOKEN, c, (lnum, pos), (lnum, pos + 1), line)
                    pos += 1
                blank_logical = False

            if pos >= maxpos and not line.endswith(('\n', '\r')):
                # A last line with no newline still ends the logical one.
                if not blank_logical and not paren_stack and not fstrings and contstr is None:
                    if self._extra:
                        yield (NEWLINE, '', (lnum, maxpos), (lnum, maxpos + 1),
                               line)
                    else:
                        yield (NEWLINE, '', (lnum, maxpos), (lnum, maxpos),
                               line)
                    at_line_start = True
                    blank_logical = True

        if fstrings:
            fstring = fstrings[-1]
            if fstring.fields:
                raise SyntaxError("unexpected EOF in multi-line statement",
                                  ('<string>', lnum, len(line.rstrip('\r\n')) + 1, line))
            raise fstring.unterminated(lnum)

        if contstr is not None:
            if contstr[4]:
                raise SyntaxError(
                    "unterminated triple-quoted string literal (detected at "
                    "line %d)" % (lnum,), ('<string>', contstr[2][0], 1, ''))
            raise SyntaxError(
                "unterminated string literal (detected at line %d)" % (lnum,),
                ('<string>', contstr[2][0], 1, ''))

        if paren_stack:
            if self._extra:
                raise SyntaxError(
                    "EOF in multi-line statement",
                    ('<string>', lnum + 1, 0, ''))
            op, olnum, ocol = paren_stack[-1]
            raise SyntaxError(
                "'%s' was never closed" % (op,),
                ('<string>', olnum, ocol + 1, ''))

        if self._extra:
            lnum += 1
            for _ in indents[1:]:
                yield (DEDENT, '', (lnum, 0), (lnum, 0), '')
            yield (ENDMARKER, '', (lnum, 0), (lnum, 0), '')
        else:
            for _ in indents[1:]:
                yield (DEDENT, '', (lnum, -1), (lnum, -1), line)
            if lnum:
                yield (ENDMARKER, '', (lnum, -1), (lnum, -1), line)


def _escaped(line, i):
    """Is the character at i preceded by an odd number of backslashes?"""
    n = 0
    j = i - 1
    while j >= 0 and line[j] == '\\':
        n += 1
        j -= 1
    return n % 2 == 1


def _ends_with_cont(line):
    """Does line end with an unescaped backslash immediately before CR/LF?"""
    body = line.rstrip('\r\n')
    return len(body) < len(line) and _escaped(body, len(body))


def _quote_at(line, i):
    if line.startswith('"""', i) or line.startswith("'''", i):
        return line[i:i + 3]
    return line[i]


def _string_prefix_end(line, pos):
    """If a string literal starts at pos, where its quote begins."""
    i = pos
    n = len(line)
    while i < n and i - pos < 2 and line[i].isalpha():
        i += 1
    if i < n and line[i] in '"\'':
        if line[pos:i].lower() in _STRING_PREFIXES:
            return i
    return None


def _scan_string(line, i, quote):
    """The index just past the closing quote, or None if it is not on this
    line."""
    n = len(line)
    while i < n:
        c = line[i]
        if c == '\\':
            i += 2
            continue
        if line.startswith(quote, i):
            return i + len(quote)
        if len(quote) == 1 and c in '\r\n':
            return None
        i += 1
    return None


def _scan_based_digits(line, i, n, digits, base_name, lnum, pos):
    count = 0
    prev_under = False
    while i < n:
        c = line[i]
        if c in digits:
            count += 1
            prev_under = False
            i += 1
        elif c == '_':
            if prev_under:
                raise SyntaxError(
                    "invalid %s literal" % base_name,
                    ('<string>', lnum, i + 1, line))
            prev_under = True
            i += 1
        elif c.isdigit():
            raise SyntaxError(
                "invalid digit '%s' in %s literal" % (c, base_name),
                ('<string>', lnum, i + 1, line))
        else:
            break
    if count == 0 or prev_under:
        raise SyntaxError(
            "invalid %s literal" % base_name,
            ('<string>', lnum, pos + 1, line))
    return i


def _scan_dec_digits(line, i, n, lnum, allow_leading_under=False):
    count = 0
    prev_under = not allow_leading_under
    while i < n:
        c = line[i]
        if c.isdigit():
            count += 1
            prev_under = False
            i += 1
        elif c == '_':
            if prev_under:
                raise SyntaxError(
                    "invalid decimal literal",
                    ('<string>', lnum, i + 1, line))
            prev_under = True
            i += 1
        else:
            break
    if prev_under and count > 0:
        raise SyntaxError(
            "invalid decimal literal",
            ('<string>', lnum, i, line))
    return i, count


def _scan_number(line, pos, lnum, extra):
    n = len(line)
    i = pos
    if line[i] == '0' and i + 1 < n and line[i + 1] in 'xXoObB':
        kind = line[i + 1].lower()
        i += 2
        if kind == 'x':
            return _scan_based_digits(
                line, i, n, '0123456789abcdefABCDEF', 'hexadecimal', lnum, pos)
        if kind == 'b':
            return _scan_based_digits(
                line, i, n, '01', 'binary', lnum, pos)
        return _scan_based_digits(
            line, i, n, '01234567', 'octal', lnum, pos)

    is_float = False
    if line[i] == '.':
        is_float = True
        i += 1
        i, fcount = _scan_dec_digits(line, i, n, lnum)
        if fcount == 0:
            raise SyntaxError(
                "invalid decimal literal", ('<string>', lnum, pos + 1, line))
    else:
        i, _ = _scan_dec_digits(line, i, n, lnum)
        if i < n and line[i] == '.':
            is_float = True
            i += 1
            if i < n and line[i] == '_':
                raise SyntaxError(
                    "invalid decimal literal", ('<string>', lnum, i + 1, line))
            i, _ = _scan_dec_digits(line, i, n, lnum)

    if i < n and line[i] in 'eE':
        is_float = True
        e_pos = i
        i += 1
        if i < n and line[i] in '+-':
            i += 1
        if i >= n or not line[i].isdigit():
            raise SyntaxError(
                "invalid decimal literal", ('<string>', lnum, e_pos + 1, line))
        i, _ = _scan_dec_digits(line, i, n, lnum)

    if i < n and line[i] in 'jJ':
        is_float = True
        i += 1

    if not is_float and not extra:
        tok = line[pos:i].replace('_', '')
        if len(tok) > 1 and tok[0] == '0' and any(ch != '0' for ch in tok):
            raise SyntaxError(
                "leading zeros in decimal integer literals are not permitted; "
                "use an 0o prefix for octal integers",
                ('<string>', lnum, pos + 1, line))

    return i
