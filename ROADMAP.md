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

Every number below was measured on 2026-11-30 at `1f1dbe35`, against a CPython
3.12.9 built from `~/tmp/repo/cpython`.  They are a snapshot for ranking, not a
ledger: re-measure at each phase gate.

## Where we are

The latest matched CPython 3.12.9 run (`make conformance`) reports
**39,482 of 42,362** passing test IDs in mission scope (**93.20%**; files
28,514/30,998 = 91.99%, packages 10,968/11,364 = 96.52%) and **39,531 of 43,385**
against the full measured denominator (**91.12%**; files 28,563/31,320, packages
10,968/12,065), with **zero crashes, hangs, or timeouts** across all suites.

The unit, CPython, source, curated CPython-source and stdlib gates pass
(`make check`, `make check-cpython`, `make check-source`,
`make check-cpython-source`, `make check-stdlib`, `make EXC_STRICT=1`).
Against pinned CPython 3.12.9, the core benchmark suite measured **1.54x**
CPython and the macro suite **1.30x**.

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
`cpython`: 114 of the `test_traceback` failures want `_testcapi.exception_print`,
and un-skipping `test_call` exposes a segfault in `test_super_deep` (deep
recursion overruns the C stack).  At 93.20% mission conformance, 95% is **762
tests away**.

## The sequence

Ordered by tests unlocked per unit of work.  Counts are strict (failures plus
excess skips) and overlap a little between rows.  Each phase ends with the
full gate set, both sweeps and the benchmarks.

### Phase 1 -- Whole modules behind one missing piece

Each item is a single absent name or module with tests behind it.

| Item | Tests | Work |
|---|---|---|
| `_tracemalloc` | 51 | Hook `ap_malloc`; also what `-X tracemalloc` and `ResourceWarning`'s hint want |
| `sys.monitoring` | 66 | PEP 669 per-code-object instrumentation and event dispatch |

### Phase 2 -- The platform surface

`posix` and `_socket` are subsets, and the test suite skips rather than fails
on what is missing, so none of this shows in the headline.

- **Sockets (niche Linux families), ~15.** `AF_CAN` (ISO-TP / J1939),
  `AF_ALG` (kernel crypto API / `sendmsg_afalg`), and `AF_QIPCRTR` sockaddr
  packing.
- **`posix` remaining edge calls.** `getpriority`/`setpriority`, `unshare`,
  `tcsetpgrp`, and `execve(fd)` support.
- **`select`, `time`, `mmap`.** A handful of constants each; `clock_settime`.
- **`faulthandler`, 34.** Reports nothing for a real fault.  Needs a handler
  that walks the frame chain from signal context with raw `write(2)`.

### Phase 3 -- Remaining introspection & Argument Clinic

- Remaining `test_inspect` (41), `test_pydoc`, `test_clinic` (56), and
  `test_funcattrs` edge cases beyond builtin callable types,
  `__text_signature__`/`__doc__`, structseq descriptors, and slot-only
  attributes.

### Phase 4 -- Code objects, the compiler's public face, tracing

- **The optimiser.** No constant folding (`2 * 3` stays two constants), and
  comprehensions are not inlined (PEP 709; `super()` inside one is a
  NameError).  `test_peepholer` (39) and `test_dis` (69) assert constant
  folding and comprehension inlining.
- **`ast`.** `feature_version` and type comments are accepted and ignored
  (`test_ast` 44, `test_type_comments` 10); `compile()` of source with a NUL
  byte has the wrong message (`test_compile` 63).
- **Tracing.** Remaining trace event edge cases in `test_sys_settrace` (77),
  `test_pdb` (10), `test_bdb` (4), and `test_cprofile`.
- **`tokenize`**: 11 failures remaining, primarily PEP 701 f-string
  `FSTRING_START`/`FSTRING_MIDDLE`/`FSTRING_END` token splitting.

### Phase 5 -- Remaining typing edge cases

- Remaining `test_typing` (35), `test_type_params` (27), and `test_types`
  edge cases, plus shares of `test_dataclasses` and `test_functools`.

### Phase 6 -- The command line and start-up

- **Interactive mode.** Incomplete-input compilation and continuation,
  `PYTHONSTARTUP`, and `readline`.
  See `test_repl`, `test_code_module`, and `test_readline`.
- **Remaining flags/env vars:** `-X faulthandler`, `-X tracemalloc`,
  `PYTHONVERBOSE`, `PYTHONFAULTHANDLER`, `PYTHONTRACEMALLOC`.
- **`sys`.** `monitoring`, `getdlopenflags`; `sys.hash_info.algorithm` and the
  hash values for str and tuple differ (`test_hash`, `test_tuple`).
- Remaining yield: `test_cmd_line` (11), `test_cmd_line_script` (6),
  `test_site`.

### Phase 7 -- Language semantics and diagnostics

- **Finalisation warnings.** No `ResourceWarning` for an unclosed file or
  socket (`test_io` 81, `test_fileio`, `test_socket` 23, `test_logging`).
- **Errors the compiler does not raise.** `test_named_expressions`,
  `test_exceptions` (38), `test_syntax`, `test_grammar`,
  `test_positional_only_arg`, `test_scope`, `test_global`,
  `test_string_literals`, `test_eof`, `test_future_stmt`.
  f-string field errors have fewer distinct messages than CPython, reported
  at the token rather than in the field (`test_fstring` 31).
- **Object model.** A dict subclass used as `exec()` locals does not have
  `__getitem__` consulted; exceptions and `__notes__`; `RecursionError` in
  `isinstance` chains; remaining gaps in `test_descr` (48), `test_builtin`
  (37), `test_class`, `test_super`, `test_property`, `test_weakref`, `test_gc`
  (22), `test_finalization`.
- **Tracebacks.** `test_traceback` 151 remaining (including 122 behind
  `cpython_only` / `_testcapi.exception_print`).
- **Buffer protocol.** No shaped / multi-dimensional `cast` (`ndim > 1`,
  `shape`/`strides`, nested `tolist()`, tuple indexing); remaining gaps in
  `test_buffer` (84), `test_array` (41), `test_picklebuffer`, and out-of-band
  pickle.
- **Arithmetic.** `2**(2**70)` answers 1; `bytearray.extend(5)` is accepted.

### Phase 8 -- The long tail

Everything left is a module a handful of tests short.  230 suites have a
mission gap; 152 of them are within ten tests and sum to 531.  The larger ones:

`test_re` 37, `test_pickle` 36, `test_bytes` 34, `test_decimal` 34,
`test_datetime` 30, `test_marshal` 28, `test_context` 28, `test_os` 26,
`test_ordered_dict` 26, `test_time` 25, `test_peg_generator` 25,
`test_unicode` 24, `test_enumerate` 23, `test_dict_version` 22, `test_codecs`
21, `test_code` 21, `test_threading` 20, `test_set` 20, `test_memoryio` 16,
`test_math` 16 (`gamma`, `lgamma`, n-ary `hypot` round differently),
`test_asyncgen` 17, `test_enum` 14.

And in the packages: `test_importlib` 84, `test_import` 33, `test_warnings` 21,
`test_zoneinfo` 13, `test_unittest` 12, `test_dataclasses` 12, `test_module` 13,
`test_ctypes` 14.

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
