# A bad escape in a format spec lets the bare UnicodeDecodeError out,
# with its five arguments, as in CPython; elsewhere in a literal it is
# a SyntaxError.
try:
    eval('f"{1:\\x}"')
except Exception as e:
    print(type(e).__name__)
    print(str(e))
    print(e.args)
    print(e.object[e.start:e.end])
try:
    eval('"\\x"')
except Exception as e:
    print(type(e).__name__)
