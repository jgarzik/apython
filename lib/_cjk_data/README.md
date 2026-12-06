# CJK codec mapping data

`tools/gen_cjk.py` generates these maps from the codecs built from CPython's
`Modules/cjkcodecs`, at the release recorded in `stdlib/VENDORED`. They are
covered by the Python Software Foundation license; see `stdlib/LICENSE`.

Each map is a zlib-compressed `marshal` record holding canonical encodings,
decoded byte units, paired JIS encodings, Korean make-up sequences, GB18030
ranges, and malformed-input spans. ISO-2022 maps store decoded units per
designation and the canonical designation for each encoded unit.

The interpreter loads a map on first use. Regeneration needs a CPython build;
the installed interpreter needs only the checked-in maps and its own codec
implementation.
