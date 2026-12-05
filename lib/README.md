# `lib/` — Python Stand-Ins for CPython's C Modules

apython runs CPython's unmodified standard library (`../stdlib/`, vendored via
`tools/vendor_stdlib.sh`; version tag in `../stdlib/VENDORED`). What CPython
implements in C, apython implements either in assembly (`../src/modules/`) or
here in Python.

`lib/` sits **after** `stdlib/` on `sys.path`, so no file here can shadow a
vendored CPython module. In an installed tree (`make install`), this directory
is `lib/python3.12/lib-dynload/`.

`lib/test/` is the exception: it holds the small subset of CPython `Lib/test`
helpers imported by `tests/cpython/` (CPython's `Lib/test` is not vendored in
`stdlib/`).

## Provenance

Files written for apython are covered by the repository's MIT license
(`../LICENSE`). Files derived from CPython are also covered by the Python
Software Foundation License (`LICENSE.python`).

| Origin | Files |
|---|---|
| Generated from CPython | `_ast.py` (by `src/compiler/gen_ast.py`), `_cjk.py` / `_codecs_*.py` / `_multibytecodec.py` tables |
| CPython, modified for apython | `test/` |
| Written for apython | `_ast_build.py`, `_ast_load.py`, `_asyncio.py`, `atexit.py`, `audioop.py`, `binascii.py`, `_blake2.py`, `_bz2.py`, `_cjk.py`, `_codecs.py`, `_codecs_cn.py`, `_codecs_hk.py`, `_codecs_iso2022.py`, `_codecs_jp.py`, `_codecs_kr.py`, `_codecs_tw.py`, `_collections.py`, `_contextvars.py`, `_csv.py`, `_ctypes.py`, `_ctypes_test.py`, `_datetime.py`, `_decimal.py`, `faulthandler.py`, `fcntl.py`, `_frozen_importlib.py`, `_frozen_importlib_external.py`, `grp.py`, `_hashlib.py`, `_imp.py`, `_importlib_bootstrap.py`, `_io.py`, `itertools.py`, `_lzma.py`, `_md5.py`, `mmap.py`, `_multibytecodec.py`, `_operator.py`, `_pickle.py`, `_posixsubprocess.py`, `pwd.py`, `pyexpat.py`, `_random.py`, `_reduce.py`, `_repl.py`, `resource.py`, `_runmodule.py`, `select.py`, `_sha1.py`, `_sha2.py`, `_sha3.py`, `_signal.py`, `_socket.py`, `_sqlite3.py`, `_ssl.py`, `_string.py`, `_struct.py`, `_sysconfigdata__linux_.py`, `syslog.py`, `termios.py`, `_testcapi.py`, `_testinternalcapi.py`, `_thread.py`, `_tokenize.py`, `_typing.py`, `_warnings.py`, `zlib.py` |

Keep this table up to date whenever files are added to or removed from `lib/`.

## Two-Halves Modules

Several C modules split between a native assembly core (`_<x>core` in
`src/modules/`) for syscalls, C library ABIs, struct layouts, and hot loops, and
a Python wrapper here implementing the Python-facing object model, defaults,
keyword arguments, and error wordings:

- `_io.py` over `_iocore`: buffering and text layers over `FileIO`, `BytesIO`,
  and `_IOBase`.
- `_socket.py` and `select.py` over `_socketcore`: socket object, `AF_INET` /
  `AF_INET6` / `AF_UNIX` / `AF_CAN` / `AF_ALG` / `AF_QIPCRTR` sockaddr packing,
  real libc DNS/resolver and interface helpers, timeouts, `sendmsg`/`recvmsg`,
  and `select()` over `poll()`.
- `_signal.py` over `_signalcore`: `ItimerError` and `valid_signals()` over
  signal handlers and trampolines.
- `itertools.py` over `_itertoolscore`: native `islice` with zero Python frame
  depth alongside the Python itertools types.
- `zlib.py`, `_bz2.py`, `_lzma.py`, `_hashlib.py`, `_ssl.py`, `_sqlite3.py`,
  `_ctypes.py`, `pyexpat.py`, `mmap.py`, `_thread.py`, and `_asyncio.py` over
  their respective `src/modules/` native cores.

## Alias Modules

`_datetime.py`, `_pickle.py`, and `_decimal.py` stand in for
CPython's C accelerators so `test.support.import_fresh_module` does not return
`None`. See `DIVERGENCES.md` ("The alias modules in `lib/`").
