# A bad escape in a format spec lets the bare UnicodeDecodeError out,
# as in CPython; elsewhere in a literal it is a SyntaxError.
try:
    eval('f"{1:\\x}"')
except Exception as e:
    print(type(e).__name__)
try:
    eval('"\\x"')
except Exception as e:
    print(type(e).__name__)
