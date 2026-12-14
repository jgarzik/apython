# `lib/`: Python stand-ins for CPython's C modules

apython runs CPython's standard library unmodified from `../stdlib/`
(vendored by `tools/vendor_stdlib.sh`; release recorded in
`../stdlib/VENDORED`). What CPython implements in C, apython implements in
assembly (`../src/modules/`) or here in Python.

`lib/` follows `stdlib/` on `sys.path`, so no file here can shadow a vendored
module. In an installed tree this directory is
`lib/python3.12/lib-dynload/`.

`lib/test/` is the exception to "stand-ins only": it holds the subset of
CPython's `Lib/test` helpers that `tests/cpython/` imports. `Lib/test` itself
is not vendored.

## Provenance

Files written for apython are under the repository's MIT license
(`../LICENSE`). Files derived from CPython are also covered by the Python
Software Foundation License (`LICENSE.python`).

| Origin | Files |
|---|---|
| Generated from CPython | `_ast.py` (by `src/compiler/gen_ast.py`), `_cjk_data/` (by `tools/gen_cjk.py`) |
| CPython, modified for apython | `test/` |
| Written for apython | Everything else |

Update this table when a file with a new origin is added.

## Split modules

Most C-library modules are split in two. A native core in `src/modules/`
(`_<name>core`) owns syscalls, C library ABIs, struct layouts, and hot loops.
A Python wrapper here owns the object model, defaults, keyword arguments, and
error wording. Examples:

- `_io.py` over `_iocore`: `open`, `open_code`, `text_encoding`,
  `BufferedRWPair`, cold codec/encoding validation, and base-class method
  pushdowns over the native stream classes (`FileIO`, `BytesIO`, `StringIO`,
  `BufferedReader`, `BufferedWriter`, `BufferedRandom`,
  `IncrementalNewlineDecoder`, `TextIOWrapper`).
- `_socket.py` and `select.py` over `_socketcore`: the socket object,
  sockaddr packing, timeouts, and `select()` over `poll()`.
- `_thread.py` over `_threadcore`: locks and thread-local storage.
- `zlib.py`, `_bz2.py`, `_lzma.py`, `_hashlib.py`, `_ssl.py`, `_sqlite3.py`,
  `_ctypes.py`, and `pyexpat.py` over the matching system library.
- `_pickle_bridge.py` behind native `_pickle` (`src/modules/pickle.asm`):
  protocol 0-5 opcode serialization/deserialization over `pickle._Pickler` and
  `pickle._Unpickler`, lazily imported to avoid circular startup imports.

Follow an existing pair when adding one.

## Alias modules

`_datetime.py` and `_decimal.py` stand in for CPython's C accelerators.
`test.support.import_fresh_module` returns `None` when a module in its `fresh`
list cannot be imported, and the test file then dies at import.

- An alias re-exports the pure-Python implementation. It is no faster, and
  nothing measured through it is native speed.
- An alias must survive both halves of `import_fresh_module`: once with the
  accelerator blocked and once with the pure module blocked. `_datetime`
  therefore loads `_pydatetime`'s source when the import is refused.
