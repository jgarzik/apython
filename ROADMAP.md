# Roadmap

What stands between this tree and its mission, in the order to close it.

**Mission.** A complete Python 3.12 for Linux x86-64, written in assembly,
judged against CPython itself: **95% or more of the tests CPython 3.12 passes**,
no crashes on CPython's corpora, and performance at or above CPython's.

This file owns "what is left and in what order".  When an item or defect is
completed, delete it rather than adding historical "done" notes — git history
is the record of completed work.  `DIVERGENCES.md` records where the tree
answers differently from CPython and why; nothing in it is a ruling, and the
entries that cost tests are scheduled here like any other gap.

Every number below was measured on 2026-11-28 at `59ccad98` (with
`array` full parity and `test_functools` fixes), against a CPython 3.12.9
built from `~/tmp/repo/cpython`.  They are a snapshot for ranking, not a
ledger: re-measure at each phase gate.

## Where we are

The latest matched CPython 3.12.9 run (`make conformance`) reports
**31,679 of 42,073** passing test IDs in mission scope (**75.30%**; files
22,287/30,693, packages 9,392/11,380) and **31,728 of 43,096** against the
full measured denominator (**73.62%**; files 22,336/31,015, packages
9,392/12,081).  In that sweep, apython hit SIGSEGV in `test_bz2` and
`test_code` and timed out in `test_builtin`, `test_io` and `test_pdb`; the
CPython control timed out in `test_runpy` and crashed in `test_tracemalloc`.

The unit, CPython, source, curated CPython-source and stdlib gates pass
(`make check`, `make check-cpython`, `make check-source`,
`make check-cpython-source`, `make check-stdlib`, `make EXC_STRICT=1`).
The aggregate macro benchmark measured 1.41x CPython and the core suite 1.52x.

### How to re-measure

```bash
RC_OUTDIR=<dir> bash tests/rc_sweep.sh ap      # then: cp
bash tests/pkg_probe.sh                        # apython side of the packages
```

Run `make conformance` for a matched file and package report by test ID.
The control binary and its source checkout must match the vendored CPython
release. For focused runs, pass module names to `python3 tests/conformance.py`.
Use `--output` to keep logs and per-test outcomes. A crash, timeout, or
incomplete control is visible on its module row; the published score covers
completed control runs.

The older scripts still provide the aggregate snapshot above and the package
floor. Their aggregate counting is different from the matched-ID report.

The control is itself imperfect: under it `test_runpy` hangs,
`test_tracemalloc` aborts and `test_monitoring` reports no tests, so those
modules contribute nothing to the denominator.

## Decisions that set the target

About 2,400 of the failing tests exercise CPython's *implementation* rather
than Python.  Whether they count decides how far 95% is.

| Group | Tests | What they need |
|---|---|---|
| `@cpython_only`, skipped because `sys.implementation.name` is `apython` | ~510 | Mixed.  `test_traceback` (122), `test_sys_settrace` (74), `test_call` (47), `test_sys` (21) are mostly ordinary behaviour behind the decorator; the rest assert refcounts and C layout |
| The C API: `test_capi`, `_testcapi` users (`test_call`, `test_dict_version`, `test_embed`, `test_fileutils`), `_testclinic`, `_testbuffer`'s `ndarray`, `test_cext`, `test_cppext` | ~1,400 | A C extension ABI.  Out of scope for the chosen endpoint |
| Subinterpreters: `test_interpreters`, `test__xxsubinterpreters`, `test__xxinterpchannels` | ~210 | A second interpreter state in one process |
| `test_gdb`, `test_perf_profiler`, `test_asdl_parser` | ~70 | A CPython source build |

The mission score excludes named C API, subinterpreter, source-build and
implementation-layout tests. The full-denominator score is reported alongside
it. `tests/conformance_scope.txt` records the current audit and opts individual
behavioural definitions guarded by `cpython_only` into the matched run.

Measured, by running those tests with the implementation name patched to
`cpython`: of about 490, **116 already pass**, 311 fail and the rest do not
run.  114 of the failures are `test_traceback` wanting one function,
`_testcapi.exception_print`; and un-skipping `test_call` exposes a segfault
in `test_super_deep` (deep recursion overruns the C stack).
With that denominator the strict figure today is about 80%, and 95% is about
6,400 tests away.

## The sequence

Ordered by tests unlocked per unit of work.  Counts are strict (failures plus
excess skips) and overlap a little between rows.  Each phase ends with the
full gate set, both sweeps and the benchmarks.

### Phase 1 -- Whole modules behind one missing piece

Each item is a single absent name or module with tests behind it.

| Item | Tests | Work |
|---|---|---|
| `_tracemalloc` | (control aborts) | Hook `ap_malloc`; also what `-X tracemalloc` and `ResourceWarning`'s hint want |

### Phase 2 -- The platform surface

`posix` and `_socket` are subsets, and the test suite skips rather than fails
on what is missing, so none of this shows in the headline.

- **Sockets (niche Linux families), ~15.** `AF_CAN` (ISO-TP / J1939),
  `AF_ALG` (kernel crypto API / `sendmsg_afalg`), and `AF_QIPCRTR` sockaddr
  packing.
- **`posix` remaining edge calls.** `getpriority`/`setpriority`, `unshare`,
  `tcsetpgrp`, and `execve(fd)` support.
- **`select`, `time`, `mmap`.** A handful of constants each; `clock_settime`.
- **`faulthandler`, 33.** Reports nothing for a real fault.  Needs a handler
  that walks the frame chain from signal context with raw `write(2)`.

### Phase 3 -- Remaining introspection & Argument Clinic

- Remaining `test_inspect`, `test_pydoc`, `test_clinic`, and `test_funcattrs`
  edge cases beyond builtin callable types, `__text_signature__`/`__doc__`,
  structseq descriptors, and slot-only attributes.

### Phase 4 -- Code objects, the compiler's public face, tracing

- **`co_lnotab`, `_varname_from_oparg`, `code.replace()`** for the three name
  tuples.
- **The optimiser.** No constant folding (`2 * 3` stays two constants),
  `compile(..., optimize=)` override, and comprehensions are not inlined
  (PEP 709; `super()` inside one is a NameError).  `test_peepholer` asserts
  constant folding and comprehension inlining.
- **`ast`.** `feature_version` and type comments are accepted and ignored
  (`test_type_comments` 10); `compile()` of source with a NUL byte has the
  wrong message.
- **Tracing.** `frame.f_lineno` cannot be assigned, so `pdb`'s `jump` and
  `JumpTestCase` fail (61 errors, two of which loop until memory runs out);
  trace events differ on 176 `test_sys_settrace` assertions; `test_pdb` 41,
  `test_bdb` 5, `test_cprofile` 10.  Assigning `f_lineno` is
  CPython's `frame_setlineno`: `marklines`, then `mark_stacks`, an abstract
  interpretation of the block stack to a fixpoint.
- **`sys.monitoring`** (PEP 669) is absent; `sys.audit` hooks never fire
  (`test_audit` 20).
- **`tokenize`**: 26 failures, mostly errors that should be `TokenError`.

### Phase 5 -- Remaining typing edge cases

- Remaining `test_typing` edge cases (~50 failing/erroring out of 633) and
  `test_types` (~15), plus shares of `test_dataclasses` and `test_functools`.

### Phase 6 -- The command line and start-up

- **Interactive mode.** Incomplete-input compilation and continuation,
  `PYTHONSTARTUP`, and `readline`.
  See `test_repl`, `test_code_module`, and `test_readline`.
- **Remaining flags/env vars:** `-b`/`-bb` (`BytesWarning` emission),
  `-X faulthandler`, `-X tracemalloc`, `PYTHONVERBOSE`, `PYTHONBREAKPOINT`,
  `PYTHONFAULTHANDLER`, `PYTHONTRACEMALLOC`.
- **`sys`.** `stdlib_module_names`, `monitoring`, `getdlopenflags`,
  `_current_exceptions`; `sys.hash_info.algorithm` and the hash values for
  str and tuple differ (`test_hash`, `test_tuple`).
- Remaining yield: `test_cmd_line`, `test_cmd_line_script`, `test_runpy`,
  `test_source_encoding` 15, `test_site`.

### Phase 7 -- Language semantics and diagnostics

- **Finalisation warnings.** No `ResourceWarning` for an unclosed file or
  socket (`test_io`, `test_fileio`, `test_socket`, `test_logging`).
- **Errors the compiler does not raise.** `test_except_star` 33,
  `test_named_expressions` 20, `test_exceptions` 40, `test_syntax` 22,
  `test_grammar` 13, `test_positional_only_arg` 13, `test_scope`,
  `test_global`, `test_string_literals`, `test_eof`, `test_future_stmt` 9.
  f-string field errors have two messages where CPython has a dozen, reported
  at the token rather than in the field (`test_fstring`).
- **Object model.** `obj.__class__ = int` is accepted; a dict subclass used as
  `exec()` locals does not have `__getitem__` consulted; exceptions and
  `__notes__`; `RecursionError` in `isinstance` chains; `test_descr` 53,
  `test_builtin` 62, `test_class`, `test_super` 13, `test_property` 12,
  `test_weakref` 29, `test_gc` 25, `test_finalization` 10.
- **Tracebacks.** `test_traceback` 50 failing, 122 more behind `cpython_only`.
- **Buffer protocol.** No shaped / multi-dimensional `cast` (`ndim > 1`) or
  `'e'` half-float; `bytes`, `bytearray`, `memoryview`, `array` lack
  `__buffer__` / `__release_buffer__`; `PickleBuffer` is not accepted by
  `memoryview`.
  `test_memoryview` 11, `test_buffer` 13, `test_picklebuffer`, out-of-band
  pickle (~90 failing subtests).
- **Arithmetic.** `2**(2**70)` answers 1; `bytearray.extend(5)` is accepted.

### Phase 8 -- The long tail

Everything left is a module a handful of tests short.  266 file modules have a
gap; 156 of them are within ten tests and sum to about 580.  The larger ones:

`test_re` 52, `test_pickle` 58 and `test_pickletools` 16 (classes found by
qualified name, `map`/`zip` pickling), `test_codecs` 34 and
`test_codeccallbacks` 17 (error-handler edge cases), `test_bytes` 36,
`test_datetime` 30 (`_datetime` reprs), `test_csv` 26 (`Reader`/`Writer`
types), `test_unicode` 24, `test_marshal` 29, `test_sys` 46, `test_zlib` 21,
`test_memoryio` 24, `test_time` 24, `test_file` 16,
`test_binascii` 16, `test_deque` 15, `test_exception_group` 14,
`test_threading` 22, `test_math` 16 (`gamma`, `lgamma`, n-ary `hypot` round
differently), `test_iter` 13, `test_dict` 26, `test_range` 13, `test_set` 12,
`test_enum` 12, `test_httpservers` 12, `test_struct` 15 (`e`, the half
float), `test_float` 11, `test_complex` 9.

And in the packages: `test_importlib` 138 (`__import__` with a relative name
"is not supported"; specs that are `None`), `test_email` 61, `test_zipfile` 39
(`resolve_dir`), `test_import` 36, `test_unittest` 29, `test_warnings` 25,
`test_dataclasses` 15, `test_zoneinfo` 13, `test_module` 13, `test_ctypes` 20.

Work these by clustering failure messages across modules rather than module
by module: "TypeError not raised" alone is 124 tests in 31 modules, and most
of them are missing argument validation of one kind.

### Phase 9 -- Debt that blocks nothing and costs something

- **Errors return, finished.** Helpers that return errors without a `Fails:`
  line, so lint does not bind their callers (`obj_richcompare`,
  `obj_richcompare_bool`, `obj_binary_op`, `obj_repr`, `obj_str`,
  `obj_getattr*`, `obj_setattr`, `call_iternext`); fifteen leaking failure
  paths in the raise probe; the handler audit (`op_build_map`,
  `op_dict_merge`, `op_match_keys`, `op_check_exc_match`, `op_import_name`,
  LOAD_ATTR under a raising `__getattribute__`); unwinder repairs that are now
  dead.
- **`V_PACK` / `TAG_*` scaffolding** left from the NaN-box migration.
- **Stack alignment outside static lint and GMP paths** (see defects).
- **STW detach coverage:** `fsync`, FIFO `open` and compression of a large
  buffer do not detach for STW safepoints; helgrind/tsan has never been run.

## Performance

At or above CPython in aggregate; the mission says "at or above", so these
rows are owed.  Ratios are apython speed over CPython's.

- **Text:** `m_text` 0.79x.  Non-ASCII indexing is O(n) per access
  (`s_getitem_w` 0.33x) because nothing remembers the last code-point
  position; `split` 0.65-0.75x, `join` with a separator 0.60x, decode 0.71x.
- **Big integers:** `i_big` 0.40x, `i_huge` 0.33x, parse 0.79x.
- **Allocation:** `m_binary_trees` 0.95x, `c_new_plain` 0.78x, `c_new_slots`
  0.79x.
- **Lists:** `l_append` 0.54x and `c_append` 0.44x, `l_pop_front` 0.42x,
  `l_from_str` 0.40x, `l_insert_front` 0.56x.
- **Dicts and sets:** `d_setdefault` 0.54x, `d_comp_str` 0.55x,
  `st_from_str` 0.56x, construction from another container 0.65-0.75x.
- **Float parse** 0.56x; `rfind`/`rindex` are still O(n*m).

## Open defects

- **Dynamic stack-alignment audit outside the GMP paths.**
  `src/compiler/lint.py` enforces handler and function ABI/alignment checks
  statically tree-wide, and `tests/gmp_align_probe.sh` samples `rsp` at
  runtime for GMP calls, but no disassembly-level CFG walk tracks `rsp` across
  expanded NASM macros and indirect call chains for non-GMP paths.
- **Attribute lookup is instance-dict-first unless the MRO holds a data
  descriptor.**  Observable only when user code mutates the class during the
  lookup.
- **A dunder's result is type-checked for `__str__`, `__repr__` and
  `__format__` only**; `__hash__`, `__int__`, `__index__` and `__float__`
  results differ from CPython in wording.
- **A relative import with no `__name__` in globals** raises ImportError where
  CPython raises KeyError.
- **Source that is not valid UTF-8** is refused with our own wording, one
  column off for a bad four-byte lead.
- **`co_varnames` of a module code object lists its globals.**
- **Seven syntax errors differ in position**, held in
  `tests/syntax_floor.txt`: `nonlocal` with no binding reports line 0; a
  mapping pattern's non-literal key; five column differences.
- **`super(...).attr` at module level compiles to LOAD_SUPER_ATTR**, which
  CPython emits only inside a function.
- **`marshal.load()` reads the whole stream**, so a file of two objects fails
  on the second.
- **`cmath`** fails two of CPython's `test_specific_values` checks (a signed
  zero and a nan); it is libm's, not CPython's own.

## Divergences to revisit

`DIVERGENCES.md` entries that this audit found costing tests are scheduled
above: `faulthandler` (Phase 2), the narrow buffer slot (Phase 7), the REPL
(Phase 6), and `sys.monitoring` and the un-inlined comprehension (Phase 4).
Their entries stay in that file for the
reasoning until the work lands.  What remains is layout and wording that no
test in scope asks about; treat each as a description, not a decision, and
re-open any that a sweep shows costing tests.
