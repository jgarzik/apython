# Divergences from CPython 3.12

Where apython answers differently from CPython 3.12: what differs, why, and
what it costs. Each entry describes the tree as it is.

## Scope boundaries

These CPython-specific areas are outside the mission (a standalone Python 3.12
runtime for Linux x86-64). `tests/conformance_scope.txt` lists the excluded
tests.

- **The C API and native extension ABI.** No `Python.h`, no loading of `.so`
  extension modules, no embedding API. `_testcapi` and `_testinternalcapi`
  exist as Python modules in which every name states a true fact about this
  interpreter or raises `NotImplementedError`. CPython's C buffer test
  extension (`_testbuffer`) is likewise absent.
- **CPython's build and debugger tooling.** GDB helpers, perf trampolines,
  the ASDL parser, and other source-tree tools.
- **CPython internals.** Type-cache internals, exact bytecode offsets and
  exception-table layout (`test_dis`, `test_peepholer`), exact object sizes,
  and bespoke CPython PEG `SyntaxError` diagnostic phrasing (`test_syntax`
  doctest).
- **Subinterpreters.** No multiple isolated interpreter states or
  cross-interpreter channels within one process (`test_interpreters`,
  `test__xxsubinterpreters`, `test__xxinterpchannels`).

## Object layout and introspection

Python code reads these attributes only to measure layout. The values are
accurate for apython's layout.

- **No managed dicts.** An instance `__dict__` is a word inside the instance.
  A class with an instance dict reports a positive `__dictoffset__` and a
  header one word wider, where CPython reports `-1`. A `__slots__` class
  matches CPython. `gc.get_referrers` also reports an instance's `__dict__`
  as a referrer.
- **Weak references live in a side table.** `__weakrefoffset__` is `-1` for a
  weak-referenceable type and `0` otherwise, never a byte offset. An inline
  head would add a field and a zeroing store to every weak-referenceable
  static type, and the offset still would not match CPython's.
- **`type.__flags__` reports a subset of `Py_TPFLAGS_*`.** Internal bit
  positions differ, so `__flags__` translates. Every reported bit is
  faithful. `MANAGED_DICT`, `MANAGED_WEAKREF`, `HAVE_VECTORCALL`, and
  `ITEMS_AT_END` have no counterpart and read as zero.
- **`sys.getsizeof()` reports apython's allocation.** `sys.getsizeof(1)` and
  `sys.getsizeof('abc')` differ from CPython because the header carries
  biased-refcount fields, integers use 64-bit limbs, and strings are UTF-8.
  Tests that assert exact sizes (`test.support.check_sizeof`) fail.
- **Negative NaNs lose their sign and payload.** NaN-boxing canonicalizes
  them to the positive quiet NaN (see [valuebox.md](valuebox.md)). Every NaN
  still prints as `nan`.
- **NaN-boxed immediates have value-derived identity.** Small integers and
  floats are unboxed machine words rather than heap allocations, so two
  independently unmarshaled copies of the same value have the same `id()`
  (`test_marshal.InstancingTestCase`).

## Threads

Threads are pthreads running bytecode in parallel with no GIL
(`sys._is_gil_enabled()` is `False`). CPython's `threading`, `queue`, and
`concurrent.futures` run unchanged.

- **Signals are blocked in every thread but the main one.** CPython leaves
  them deliverable anywhere and runs handlers on the main thread. A program
  sees the same behavior unless it inspects another thread's signal mask.
- **`socket.recv_into` with a timeout re-exports the buffer.** Each receive
  pins the buffer for the syscall only; if it would block, the wrapper waits
  and retries with a new export. CPython holds one export across the wait.
- **`_thread._local`, `RLock`, and the lock type are Python classes.** Their
  behavior is the standard library's; their `type()` is an ordinary class.
- **A secondary thread's frame region is smaller.** Very deep recursion
  falls back to the general frame pool sooner. It is slower, not different.

## Tracing

- **`f_trace_opcodes` works.** `sys.settrace` with
  `frame.f_trace_opcodes = True` delivers an `'opcode'` event per
  instruction. CPython 3.12 accepts the assignment and never delivers one;
  3.11 and 3.13 do. The dispatch hook already runs per instruction while
  tracing, so suppressing the event would add code to reproduce a
  regression. `tests/test_settrace.py` filters `'opcode'` out of its
  comparison.

## Interpreter identity

- **`platform.python_implementation()` returns `CPython`.** `platform`
  chooses among Jython, PyPy, and CPython with hardcoded probes and no hook,
  and its PyPy branch demands PyPy's version format. `sys.version` therefore
  follows CPython's shape, `3.12.12 (apython <version>) [NASM x86-64]`.
  Read `sys.implementation.name`, which is `apython`;
  `sys.implementation.cache_tag` is `apython-312`.

## Standard-library modules

- **`pwd` and `grp` read `/etc/passwd` and `/etc/group`.** CPython goes
  through NSS, which can also answer from LDAP, SSSD, or systemd-homed. On a
  host whose users are not in the files, a lookup raises `KeyError`. Reaching
  NSS means loading the `libnss_*` modules through their ABI.
- **`syslog` writes to `/dev/log` itself.** It implements the same priority
  arithmetic, mask, ident, and option flags as libc's `syslog(3)`. It lacks
  the `SOCK_STREAM` fallback and `LOG_CONS`. An undeliverable message is
  dropped silently in both, so a program sees a difference only where the
  console fallback would have been the sole delivery.
- **The CJK codecs are Python.** The multibyte codecs use Python state
  machines and lazily loaded maps generated from CPython's tables. CPython's
  internal capsules for passing mappings between C extensions do not exist.
- **`_datetime` and `_decimal` are aliases; `_zoneinfo` is absent.** `_datetime`
  and `_decimal` re-export the pure-Python stdlib implementations so that
  `test.support.import_fresh_module` succeeds, and `zoneinfo` uses its
  pure-Python `zoneinfo._zoneinfo` fallback. C-extension-specific whitebox and
  descriptor-type tests (`test_decimal` `CWhitebox`/`CCoverage`,
  `datetime.timedelta.days` as a `member_descriptor`, and
  `test_zoneinfo.ExtensionBuiltTest.test_cache_location`) reflect that
  difference. See [lib/README.md](../lib/README.md).
- **`_hashlib` serves only `hashlib.algorithms_guaranteed`.**
  `hashlib.algorithms_available` equals `algorithms_guaranteed`, where
  CPython's is a superset drawn from the linked OpenSSL.
  `_hashlib.new('ripemd160')` raises `ValueError`. Names are normalized to
  hashlib's spellings as in CPython.
- **SHAKE digest lengths are validated.** `_hashlib.HASHXOF.digest(n)` and
  `hexdigest(n)` raise `ValueError` for a negative `n` and for
  `n >= 1 << 29`. CPython's OpenSSL wrapper raises `SystemError` for the
  first and attempts the allocation for the second. The limits and wording
  are those of CPython's built-in `_sha3`.
- **`hmac` picks its OpenSSL path by name.** `hmac.py` tests
  `isinstance(digestmod, (str, type(openssl_sha256)))`. Here
  `openssl_sha256` is a Python function, so a caller's lambda passes that
  test. `_hashlib.hmac_new` then raises `UnsupportedDigestmodError`, which
  `hmac.py` catches to fall back to its Python implementation. The result is
  CPython's; only the branch taken differs.
