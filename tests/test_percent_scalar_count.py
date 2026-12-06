# A single non-tuple right operand fills exactly ONE conversion.  "%s %s" % 1
# used to format the scalar into both slots ('1 1'); CPython raises
# "not enough arguments for format string".  The same for bytes.
def t(f):
    try:
        print(repr(f()))
    except TypeError as e:
        print("TypeError", e)

t(lambda: "%s %s" % 1)
t(lambda: "%s %d" % 1)
t(lambda: "%s" % 1)
t(lambda: "%s %%" % 1)
t(lambda: "%s %s" % "ab")
t(lambda: "%s %s" % [1, 2])
t(lambda: "%s %s" % (1,))
t(lambda: "%s %s" % (1, 2))
t(lambda: "%s %*d" % 1)
t(lambda: b"%s %s" % b"x")
t(lambda: b"%d %d" % 1)
t(lambda: b"%d" % 1)
