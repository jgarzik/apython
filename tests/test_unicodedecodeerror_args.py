# A UnicodeDecodeError raised by a decoder carries CPython's five-tuple of
# args: (encoding, object, start, end, reason), and the attributes match.
# The built-in codecs used to raise it with the formatted message as the
# only argument, so e.args[0] was the message and e.args[1:] was empty.
cases = [
    (b"\xff", "utf-8"),
    (b"ab\xc3", "utf-8"),
    (b"\x80", "ascii"),
    (b"\xff\xfe\x00", "utf-16"),
    (b"\x00\x00", "utf-32"),
]
for data, enc in cases:
    try:
        data.decode(enc)
    except UnicodeDecodeError as e:
        print(enc, len(e.args), e.args, e.encoding, e.object, e.start, e.end,
              e.reason, str(e))
