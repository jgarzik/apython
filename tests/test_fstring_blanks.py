# What may stand between the parts of an f-string's field: every blank the
# language has, form feeds and continued lines with the rest, and comments.
a, w = "x", 4
BLANKS = (" ", "\t", "\f", "\\\n", " \f ", "\\\n\\\n", "\f\\\n\t", "\n", "\r\n", "#c\n", "\\\n #c\n\f")
PLACES = ("{%sa}", "{a%s}", "{a%s!r}", "{a!r%s}", "{a!r%s:>5}", "{a%s:>5}", "{a%s=}", "{a=%s}",
          "{a=%s!s}", "{a=%s:>5}", "{a=!r%s:>5}", "{a=!r%s}", "{a!%sr}", "{%s}", "{%s!r}", "{%s:3}",
          "{%s=}", "{a!%s}", "{a!%s:3}", "{a:{w%s}}", "{a:{w!r%s}}")
for quote in "'", '"""':
    for place in PLACES:
        for blank in BLANKS:
            if quote == "'" and "#" in blank:
                continue
            if "=" in place.split("!")[0] and "\\" in blank:
                continue                # 3.12.3 leaves continued lines out
            source = "f" + quote + place % blank + quote
            try:
                print(repr(source), repr(eval(source)))
            except SyntaxError as e:
                print(repr(source), e.msg)

# A backslash continues a line or nothing.
for source in ("f'{a!r\\x}'", "f'{a=\\x}'", "f'{a!r\\ \n}'", "f'{a\\x}'", "f'{a!r\\", "f'{a!r \v}'"):
    try:
        print(repr(source), repr(eval(source)))
    except SyntaxError as e:
        print(repr(source), e.msg)
