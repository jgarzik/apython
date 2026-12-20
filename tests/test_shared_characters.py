"""Strings of one latin-1 character, and bytes of one byte, are one object
however they are made."""


def pieces(c):
    t = "\u1234"
    yield "index", ("-" + c)[1]
    yield "slice", ("-" + c)[1:]
    yield "step", ("-" + c + "-")[1::2]
    yield "split", (c + " b").split()[0]
    yield "split at", (c + ",b").split(",")[0]
    yield "split at two", ("a--" + c).split("--")[1]
    yield "rsplit", ("b " + c).rsplit()[1]
    yield "rsplit at", ("b--" + c).rsplit("--", 1)[1]
    yield "partition", (c + " b").partition(" ")[0]
    yield "rpartition", ("b " + c).rpartition(" ")[2]
    yield "strip", (" " + c + " ").strip()
    yield "strip of", (t + c).strip(t)
    yield "splitlines", (c + "\nb").splitlines()[0]
    yield "removeprefix", ("xy" + c).removeprefix("xy")
    yield "removesuffix", (c + "xy").removesuffix("xy")
    yield "chr", chr(ord(c))
    yield "iteration", list("-" + c)[1]


for c in "a", "0", "\x7f", "\x80", "\xbf", "\xc0", "\xe9", "\xff":
    one = chr(ord(c))
    for name, piece in pieces(c):
        print(ascii(c), name, ascii(piece), piece is one, len(piece))


def byte_pieces():
    x = b"za"
    yield "slice", x[1:]
    yield "split", b"a b".split()[0]
    yield "split at", b"a,b".split(b",")[0]
    yield "strip", b" a ".strip()
    yield "rsplit", b"b a".rsplit(None, 1)[1]
    yield "splitlines", b"a\nb".splitlines()[0]


one = b"ya"[1:]
for name, piece in byte_pieces():
    print(name, piece, piece is one)

# Nor is there more than one empty one.
none = "a"[1:]
for name, piece in (("slice", "bc"[2:]), ("split", ",a".split(",")[0]),
                    ("strip", "  ".strip()), ("partition", "a".partition("b")[1]),
                    ("replace", "a".replace("a", "")), ("decode", b"".decode())):
    print(name, repr(piece), piece is none)
none = b"a"[1:]
for name, piece in (("slice", b"bc"[2:]), ("split", b",a".split(b",")[0]),
                    ("strip", b"  ".strip())):
    print(name, piece, piece is none)
