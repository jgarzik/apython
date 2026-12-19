#!/bin/bash
# vendor_libmpdec.sh - copy CPython's libmpdec into vendor/libmpdec/.
#
#   bash tools/vendor_libmpdec.sh [CPYTHON_SRC]   # default ~/tmp/repo/cpython
#
# The arithmetic under decimal is libmpdec, the library CPython carries for
# the same purpose; src/modules/decimal*.asm is what stands between it and
# Python.  It is unmodified, under its own license (at the head of each file),
# and built by the Makefile.  vendor/include/pyconfig.h, which is ours, stands
# in for the one CPython's configure would write.  The tag and commit copied
# are recorded in vendor/libmpdec/VENDORED.

set -eu

SRC=${1:-$HOME/tmp/repo/cpython}
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FROM="$SRC/Modules/_decimal/libmpdec"
DEST="$ROOT/vendor/libmpdec"

if [ ! -f "$FROM/mpdecimal.c" ]; then
    echo "no CPython source tree at $SRC" >&2
    exit 1
fi
ver=$(git -C "$SRC" describe --tags --exact-match 2>/dev/null || true)
case "$ver" in
    v3.12.*) ;;
    *) echo "$SRC is not at a v3.12.x tag (got '${ver:-untagged}')" >&2
       exit 1 ;;
esac

rm -rf "$DEST"
mkdir -p "$DEST"
cp "$FROM"/*.c "$FROM"/*.h "$DEST/"
rm "$DEST"/bench.c "$DEST"/bench_full.c         # programs of their own
{
    echo "CPython $ver"
    echo "commit $(git -C "$SRC" rev-parse HEAD)"
    echo "Copied from Modules/_decimal/libmpdec/ by tools/vendor_libmpdec.sh,"
    echo "minus its benchmark programs."
} > "$DEST/VENDORED"
echo "vendored $ver: libmpdec into vendor/libmpdec/"
