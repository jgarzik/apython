# The engine counts runs of a one-character item, skips ahead to a possible
# start, and backs off to a literal tail without trying every position.  Each
# of those has to answer as the plain one-step-at-a-time match would.
import re

# Categories, over every code point that could differ.
probe = [chr(i) for i in range(0x250)] + [
    "\u0661", "\u1680", "\u2000", "\u200a", "\u200b", "\u2028", "\u2029",
    "\u202f", "\u205f", "\u3000", "\u4e2d", "\U0001d7ce", "\U0001f600"]
for pat in (r"\s", r"\S", r"\d", r"\D", r"\w", r"\W", r"."):
    for flags in (0, re.ASCII):
        p = re.compile(pat, flags)
        hits = [ord(c) for c in probe if p.match(c)]
        print(pat, flags, len(hits), sum(hits), hits[:12])
    b = re.compile(pat.encode())
    hits = [i for i in range(256) if b.match(bytes([i]))]
    print(pat, "bytes", len(hits), sum(hits))

subjects = [
    "", "a", "aaa", "abc123def", "  lead and trail  ", "x=1;y=22;;z",
    "line one\nline two\n\nlast", "caf\u00e9 na\u00efve \u4e2d\u6587 12\u0663",
    "AbCdEf aBcDeF", "\x1c\x1d \x1f", '"quoted \\" text" tail "two"',
    "a" * 40 + "b" + "a" * 40, "\U0001f600\U0001f600x",
]
patterns = [
    r"a*", r"a+", r"a{2,3}", r"a{2}", r"a*a", r"a+b", r"a*?b", r"a+?",
    r"a{2,4}?", r"a++", r"a*+a", r"a{1,2}+a", r"\w+", r"\w*\d", r"\w+?\b",
    r"\W+", r"\s+", r"\S+\s", r"[^;]*;", r"[^;]+?;", r"[a-f]+", r"[^a-f]+",
    r"[a-f\d]+", r"[^a-f\d\s]+", r".*", r".*x", r".+\n", r"(?s).*e", r"(?s).+?e",
    r"[\u00e9\u4e2d]+", r"[^\u00e9\u4e2d]+", r"\d+", r"(\w+) (\w+)",
    r"(\w)+(\d)", r"(a*)(a)", r"(a)|b+", r"(?i)[a-f]+", r"(?i)a+", r"(?i)c*d",
    r"(?i)[^a-c]+", r"(?i:B)+", r'"[^"\\]*(?:\\.[^"\\]*)*"', r"line", r"two$",
    r"(?m)^\w+", r"(?m)\w+$", r"\b\w", r"\B\w", r"(?=\d)\w+", r"(?<=\d)\D*",
    r"[ab]c", r"x|y|z", r"(?:ab|cd)+", r"b", r"ab", r"aab", r"\w+=(\d*)",
]
for pat in patterns:
    p = re.compile(pat)
    out = []
    for s in subjects:
        out.append([(m.span(), m.groups()) for m in p.finditer(s)])
        m = p.fullmatch(s)
        out.append(m and m.span())
        m = p.search(s, 2, 9)
        out.append(m and m.span())
        out.append(p.sub("<>", s))
        out.append(p.split(s))
    print(ascii(pat), ascii(out))

for pat in (rb"[^\x80-\xff]+", rb"\w+", rb"[\x80-\xff]+", rb"\xff*a", rb"(?i)A+",
            rb"[^a]*a", rb".*\xfe", rb"\W+"):
    for s in (b"", b"abc\xff\xfe\x80aAa", bytes(range(256))):
        print(pat, [m.span() for m in re.finditer(pat, s)])

# A maximum beyond the subject, and one that is never reached.
print(re.match(r"a{0,4000000000}", "aaab").span(), re.match(r"a{3,}", "aa"))
print(re.match(r"(?:a{1,3}){2}", "aaaa").span())
