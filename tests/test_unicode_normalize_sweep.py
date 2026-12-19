# normalize() and is_normalized() over every code point and over random
# sequences of the characters that interact: marks of several classes, halves
# of pairs, jamo, and their composites.  One checksum for each form and
# database, so a difference anywhere shows.
import random
import unicodedata
import zlib

FORMS = ("NFC", "NFD", "NFKC", "NFKD")
rnd = random.Random(20261219)

marks = [chr(c) for c in range(0x300, 0x370)]
pool = marks + list("aeiouAEIOUnqs") + [
    "\u00e9", "\u1e17", "\u0113", "\u212b", "\u2126", "\ufb01", "\u00a0",
    "\u1100", "\u1161", "\u11a8", "\uac00", "\uac01", "\u09c7", "\u09be",
    "\u0bc6", "\u0bbe", "\u0344", "\u0f73", "\u0f71", "\u0f72", "\u0f75",
    "\u2adc", "\u3099", "\u304b", "\U0001d15e", "\U00011131", "\U00011127",
    "\U0002f868", "\ufe8d", "\u0958", "\u1e9b", "\u0323", "\U000e0100",
]
words = ["".join(rnd.choices(pool, k=rnd.randrange(1, 9)))
         for _ in range(6000)]
singles = [chr(c) for c in range(0x30000) if not 0xD800 <= c < 0xE000]
blocks = ["".join(singles[i:i + 64]) for i in range(0, len(singles), 64)]

for db in (unicodedata, unicodedata.ucd_3_2_0):
    for form in FORMS:
        crc = 0
        same = 0
        for group in (singles, blocks, words):
            for s in group:
                out = db.normalize(form, s)
                crc = zlib.crc32(out.encode("utf-8"), crc)
                same += out == s
        normal = sum(db.is_normalized(form, s) for s in blocks + words)
        print(db.unidata_version, form, crc, same, normal)

s = "caf\u00e9 \u4e2d\u6587"
print(unicodedata.normalize("NFC", s) is s)
