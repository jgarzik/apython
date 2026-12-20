# Divergences from CPython 3.12

Where apython answers differently from CPython 3.12: what differs, why, and
what it costs. Each entry describes the tree as it is.

## Scope boundaries

The C API and subinterpreters are outside the mission (a standalone Python 3.12
runtime for Linux x86-64), and the rest of this list is what cannot hold of
another implementation. `tests/conformance_scope.txt` lists the excluded tests,
each with its reason.

- **The C API and native extension ABI.** No `Python.h`, no loading of `.so`
  extension modules, no embedding API. `_testcapi` and `_testinternalcapi`
  exist as Python modules in which every name states a true fact about this
  interpreter or raises `NotImplementedError`. CPython's C buffer test
  extension (`_testbuffer`) is likewise absent.
- **CPython's own source tree.** GDB helpers, the ASDL parser, and other tools
  that build or examine CPython.
- **Exact layout.** Tests that state the size in bytes of a CPython struct, the
  offset of an instruction (`test_dis`, `test_peepholer`), or which inline
  cache an instruction has taken.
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
- **A bound `builtin_method` has its docstring.** `re.compile("").match.__doc__`
  is `None` in CPython, whose type hides the one the method has.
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
- **NaN-boxed immediates have value-derived identity.** Small integers and
  floats other than NaNs are unboxed machine words rather than heap
  allocations, so two independently unmarshaled copies of the same value have
  the same `id()`
  (`test_marshal.InstancingTestCase`).
- **The pickler's memo proxies cannot be made by hand.**
  `type(pickler.memo)()` is a `TypeError`. In CPython it makes an object that
  crashes the process when it is used.
- **`decimal.Context.flags` and `.traps` are seen on the class.** They are
  descriptors, where CPython's are attributes of the instance alone.

## Threads

Threads are pthreads running bytecode in parallel with no GIL
(`sys._is_gil_enabled()` is `False`). CPython's `threading`, `queue`, and
`concurrent.futures` run unchanged.

- **A secondary thread's frame region is smaller.** Very deep recursion
  falls back to the general frame pool sooner. It is slower, not different.
- **An executor may start a worker it did not need.** A future's result is
  readable before its worker is marked idle, and with no GIL a second `submit`
  can fall in between. CPython's own `test_idle_thread_reuse` and
  `test_idle_process_reuse_one` assert that it does not.
- **`unittest.mock` counts calls without a lock.** `call_count += 1` in
  several threads at once can lose one, as on any build without a GIL.
  `test_to_thread_concurrent` in CPython's `test_asyncio` can fail of it.

## Interpreter identity

- **`platform.python_implementation()` returns `CPython`.** `platform`
  chooses among Jython, PyPy, and CPython with hardcoded probes and no hook,
  and its PyPy branch demands PyPy's version format. `sys.version` therefore
  follows CPython's shape, `3.12.12 (apython <version>) [NASM x86-64]`.
  Read `sys.implementation.name`, which is `apython`;
  `sys.implementation.cache_tag` is `apython-312`.

## Standard-library modules

- **A class written in Python words a wrong call its own way.** The classes
  of the stand-ins in `lib/` raise the same `TypeError` as CPython's for
  arguments that do not fit, with the message a Python `__init__` gives.
  Functions are worded as CPython's.
- **The CJK codecs are Python.** The multibyte codecs use Python state
  machines and lazily loaded maps generated from CPython's tables. CPython's
  internal capsules for passing mappings between C extensions do not exist.
- **Two malformed inputs raise another exception.** A pickle that stores memo
  entry N far past anything its length could justify raises `MemoryError`;
  CPython allocates the table. An escape that does not decode in an f-string's
  format spec (`f"{a:\x}"`) raises `SyntaxError`, as it does elsewhere in a
  literal; CPython lets the bare `UnicodeDecodeError` out.
- **`f"{a != b=:>3}"` shows the whole expression.** CPython cuts the text that
  `=` prints at the first `!` or `:` inside the expression when a format spec
  follows, and prints `a ` here. It also takes a `#` in a string for a comment
  (`f"{'#'=}"`), and in a format spec begins the text of a second field where
  the first began (`f"{a:{b}{c=}}"`). All evaluate the same expressions.
- **`{{` opens a field everywhere in a format spec.** So it does in the first
  3.12 releases; later ones read it as a literal brace once a nested field has
  come before it (`f"{a:{b}{{c}"`).
- **`raise X from C` checks what calling `C` gave.** CPython 3.12 stores whatever
  came back as `__cause__`, an `int` included; here it is the `TypeError` that
  `raise C` is, as in later CPython releases.
